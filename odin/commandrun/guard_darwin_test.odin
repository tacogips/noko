#+test
#+build darwin
package commandrun

import "core:c"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Faults :: struct {
	calls:   int,
	fail_at: int, // 1-based fcntl call to fail, 0 for none
	forks:   int,
	real:    bool, // fork for real
	now:     u64, // the guard's clock at the fork
}

@(private = "file")
FAULT_ERRNO :: 9

@(private = "file")
fault_fcntl :: proc(ctx: rawptr, fd, cmd, arg: c.int) -> c.int {
	f := (^Faults)(ctx)
	f.calls += 1
	if f.calls == f.fail_at {
		g_errno()^ = FAULT_ERRNO
		return -1
	}
	return g_fcntl(fd, cmd, arg)
}

@(private = "file")
fault_fork :: proc(ctx: rawptr) -> c.int {
	f := (^Faults)(ctx)
	f.forks += 1
	if f.real {return g_fork()}
	g_errno()^ = FAULT_ERRNO
	return -1
}

@(private = "file")
fault_now :: proc(ctx: rawptr) -> u64 {
	return (^Faults)(ctx).now
}

@(private = "file")
F_GETFD :: 1

@(private = "file")
open_descriptors :: proc() -> (n: int) {
	for fd in c.int(0) ..< 1024 {
		if g_fcntl(fd, F_GETFD) != -1 {n += 1}
	}
	return n
}

// One test, so the descriptor count and the fork see no sibling of this package.
@(test)
spawn_checks_every_flag_before_the_fork :: proc(t: ^testing.T) {
	argv := [3]cstring{"/bin/sleep", "60", nil}
	envp := [1]cstring{nil}
	// Seven close-on-exec settings, then get and set on each of three parent ends.
	SETUP_CALLS :: 13
	before := open_descriptors()
	// The last round fails no flag call and refuses the fork instead.
	for at in 1 ..= SETUP_CALLS + 1 {
		faults := Faults{fail_at = at if at <= SETUP_CALLS else 0}
		calls := Guard_Calls{ctx = &faults, fcntl = fault_fcntl, fork = fault_fork}
		g := Guard{child_in = -1, child_out = -1, status_rd = -1, calls = &calls}
		testing.expect(t, !spawn(&g, "/", raw_data(argv[:]), raw_data(envp[:]), true))
		testing.expect_value(t, faults.forks, 0 if at <= SETUP_CALLS else 1)
		testing.expect_value(t, g.end.kind, End_Kind.Spawn_Failed)
		testing.expect_value(t, g.end.stage, Spawn_Stage.Pipe if at <= SETUP_CALLS else Spawn_Stage.Fork)
		testing.expect_value(t, g.end.code, i32(FAULT_ERRNO))
		testing.expect_value(t, open_descriptors(), before)
	}

	// A probe past its deadline, or on a lost or reversed clock, is refused after
	// the last descriptor and before the fork. An ordinary request has none.
	// A lost receipt clock refuses too, however early the second sample looks.
	Late :: struct {deadline, received, now: u64, forks: int}
	for row in ([?]Late{{100, 50, 99, 1}, {100, 0, 99, 0}, {100, 50, 100, 0}, {100, 50, 49, 0}, {100, 50, 0, 0}, {0, 50, 1000, 1}}) {
		faults := Faults{now = row.now}
		calls := Guard_Calls{ctx = &faults, fcntl = fault_fcntl, fork = fault_fork, now = fault_now}
		g := Guard{child_in = -1, child_out = -1, status_rd = -1, calls = &calls, deadline = row.deadline, received = row.received}
		testing.expect(t, !spawn(&g, "/", raw_data(argv[:]), raw_data(envp[:]), true))
		testing.expectf(t, faults.forks == row.forks, "%v: %d forks", row, faults.forks)
		testing.expectf(t, g.end.kind == (End_Kind.Spawn_Failed if row.forks == 1 else End_Kind.Timed_Out), "%v: %v", row, g.end.kind)
		if row.forks == 0 {testing.expectf(t, g.end.stage == .None && g.end.code == 0, "%v: %v", row, g.end)}
		testing.expectf(t, open_descriptors() == before, "%v: a descriptor was left", row)
	}

	// A real start: the parent ends do not block, the child ends do, and a
	// program that reads nothing cannot hold the writer.
	faults := Faults{real = true}
	calls := Guard_Calls{ctx = &faults, fcntl = fault_fcntl, fork = fault_fork}
	g := Guard{child_in = -1, child_out = -1, status_rd = -1, calls = &calls}
	if !testing.expect(t, spawn(&g, "/", raw_data(argv[:]), raw_data(envp[:]), true)) {return}
	testing.expect_value(t, faults.calls, SETUP_CALLS)
	for fd in ([?]c.int{g.child_in, g.child_out, g.status_rd}) {
		testing.expect(t, g_fcntl(fd, F_GETFL) & O_NONBLOCK != 0)
	}
	block: [4096]u8
	written, n := 0, 0
	for written < 1 << 22 {
		n = int(g_write(g.child_in, &block[0], len(block)))
		if n <= 0 {break}
		written += n
	}
	testing.expect(t, n == -1 && g_errno()^ == EAGAIN)
	g_kill(g.pid, SIGKILL)
	status: c.int
	testing.expect_value(t, g_waitpid(g.pid, &status, 0), g.pid)
	close_fd(&g.child_in)
	close_fd(&g.child_out)
	close_fd(&g.status_rd)
	testing.expect_value(t, open_descriptors(), before)
}

// One scripted read: the bytes, or the errno of a failure. Empty bytes and no
// errno are the end of the output.
@(private = "file")
Scripted :: struct {data: string, error: c.int}

@(private = "file")
Script :: struct {
	steps:     []Scripted,
	at:        int,
	got:       [64]u8,
	n:         int,
}

@(private = "file")
script_read :: proc(ctx: rawptr, fd: c.int, buf: []u8) -> int {
	s := (^Script)(ctx)
	// The last step repeats, so a script of interruptions never ends by itself.
	step := s.steps[min(s.at, len(s.steps) - 1)]
	s.at += 1
	if step.error != 0 {
		g_errno()^ = step.error
		return -1
	}
	return copy(buf, step.data)
}

@(private = "file")
script_send :: proc(ctx: rawptr, data: []u8) -> bool {
	s := (^Script)(ctx)
	s.n += copy(s.got[s.n:], data)
	return true
}

@(private = "file")
EIO :: 5

// An interrupted read is not the end of the output, and a failed one never
// passes for it: nothing here may report a prefix as the whole.
@(test)
output_loss_is_never_an_end :: proc(t: ^testing.T) {
	Row :: struct {name: string, steps: []Scripted, whole: bool, reads: int, got: string}
	rows := [?]Row{
		{"end", {{"pre", 0}, {"fix", 0}, {}}, true, 3, "prefix"},
		{"interrupted between", {{"pre", 0}, {error = EINTR}, {"fix", 0}, {}}, true, 4, "prefix"},
		{"would block", {{"pre", 0}, {error = EAGAIN}}, true, 2, "pre"},
		{"hard failure", {{"pre", 0}, {error = EIO}, {"fix", 0}, {}}, false, 2, "pre"},
		{"failure at once", {{error = EIO}}, false, 1, ""},
		{"interrupted for ever", {{"pre", 0}, {error = EINTR}}, false, 1 + EINTR_LIMIT + 1, "pre"},
	}
	for row in rows {
		// The pipe descriptor is only a name for the script, except that it is
		// closed at the end of the output, so it is a real one.
		ends: [2]c.int
		if !testing.expect(t, g_pipe(&ends) == 0) {return}
		g_close(ends[1])
		script := Script{steps = row.steps}
		calls := Guard_Calls{ctx = &script, read = script_read, send = script_send}
		g := Guard{child_in = -1, child_out = ends[0], status_rd = -1, calls = &calls}
		// After the exit: the drain.
		testing.expectf(t, drain_output(&g) == row.whole, "%s: drain", row.name)
		testing.expectf(t, script.at == row.reads, "%s: %d reads", row.name, script.at)
		testing.expectf(t, string(script.got[:script.n]) == row.got, "%s: %q", row.name, script.got[:script.n])
		close_fd(&g.child_out)

		// Before the exit: one forward at a time, as the poll loop calls it.
		if !testing.expect(t, g_pipe(&ends) == 0) {return}
		g_close(ends[1])
		script = {steps = row.steps}
		g.child_out = ends[0]
		found: Output_Read
		for _ in 0 ..< 8 {
			_, found = forward_output(&g)
			if found != .Moved {break}
		}
		testing.expectf(t, (found != .Lost) == row.whole, "%s: before the exit %v", row.name, found)
		testing.expectf(t, string(script.got[:script.n]) == row.got, "%s: before the exit %q", row.name, script.got[:script.n])
		close_fd(&g.child_out)
	}
}

@(test)
tracked_guard_rejects_a_symlink_back_inside_before_fork :: proc(t: ^testing.T) {
	root_buf: [posix.PATH_MAX+1]u8
	base := posix.realpath(".raven",&root_buf[0])
	if !testing.expect(t,base != nil) {return}
	at := len(string(base))
	leaf :: "/tracked-guard-XXXXXX"
	if !testing.expect(t,at+len(leaf) < len(root_buf)) {return}
	copy(root_buf[at:],leaf)
	root := posix.mkdtemp(&root_buf[0])
	if !testing.expect(t,root != nil) {return}
	defer _ = posix.rmdir(root)
	fd := posix.open(root,{.DIRECTORY,.NOFOLLOW,.CLOEXEC})
	if !testing.expect(t,fd >= 0) {return}
	defer _ = posix.close(fd)
	if !testing.expect(t,posix.mkdirat(fd,"launch",transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	defer _ = posix.unlinkat(fd,"launch",{.REMOVEDIR})
	root_info,cwd_info: posix.stat_t
	if !testing.expect(t,posix.fstat(fd,&root_info) == .OK &&
		posix.fstatat(fd,"launch",&cwd_info,{.SYMLINK_NOFOLLOW}) == .OK) {return}
	pin := Directory_Pin{string(root),pinned_identity(root_info),pinned_identity(cwd_info)}
	cwd_buf: [posix.PATH_MAX+1]u8
	n := copy(cwd_buf[:],string(root))
	n += copy(cwd_buf[n:],"/launch")
	cwd := string(cwd_buf[:n])
	good := open_pinned_cwd(pin,cwd)
	if testing.expect(t,good >= 0) {_ = posix.close(good)}
	if !testing.expect(t,posix.renameat(fd,"launch",fd,"inside") == .OK) {return}
	defer _ = posix.unlinkat(fd,"inside",{.REMOVEDIR})
	if !testing.expect(t,posix.symlinkat("inside",fd,"launch") == .OK) {return}
	defer _ = posix.unlinkat(fd,"launch",{})
	faults: Faults
	calls := Guard_Calls{ctx = &faults,fcntl = fault_fcntl,fork = fault_fork}
	g := Guard{child_in = -1,child_out = -1,status_rd = -1,calls = &calls}
	argv := [2]cstring{"/bin/true",nil}
	envp := [1]cstring{nil}
	descriptors := open_descriptors()
	testing.expect(t,!spawn(&g,cstring(&cwd_buf[0]),raw_data(argv[:]),raw_data(envp[:]),false,pin,cwd))
	testing.expect_value(t,g.end.stage,Spawn_Stage.Chdir)
	testing.expect_value(t,faults.forks,0)
	testing.expect_value(t,open_descriptors(),descriptors)
}

@(test)
tracked_guard_rechecks_root_after_resolving_cwd :: proc(t: ^testing.T) {
	base_buf: [posix.PATH_MAX+1]u8
	base := posix.realpath(".raven",&base_buf[0])
	if !testing.expect(t,base != nil) {return}
	at := len(string(base))
	suffix :: "/tracked-root-XXXXXX"
	if !testing.expect(t,at+len(suffix) < len(base_buf)) {return}
	copy(base_buf[at:],suffix)
	fixture := posix.mkdtemp(&base_buf[0])
	if !testing.expect(t,fixture != nil) {return}
	defer _ = posix.rmdir(fixture)
	parent := posix.open(fixture,{.DIRECTORY,.NOFOLLOW,.CLOEXEC})
	if !testing.expect(t,parent >= 0) {return}
	defer _ = posix.close(parent)
	mode := transmute(posix.mode_t)u16(0o700)
	if !testing.expect(t,posix.mkdirat(parent,"root",mode) == .OK) {return}
	defer _ = posix.unlinkat(parent,"root",{.REMOVEDIR})
	root := posix.openat(parent,"root",{.DIRECTORY,.NOFOLLOW,.CLOEXEC})
	if !testing.expect(t,root >= 0) {return}
	defer _ = posix.close(root)
	defer _ = posix.unlinkat(parent,"old",{.REMOVEDIR})
	if !testing.expect(t,posix.mkdirat(root,"launch",mode) == .OK) {return}
	defer _ = posix.unlinkat(root,"launch",{.REMOVEDIR})
	cwd := posix.openat(root,"launch",{.DIRECTORY,.NOFOLLOW,.CLOEXEC})
	if !testing.expect(t,cwd >= 0) {return}
	defer _ = posix.close(cwd)

	root_buf, cwd_buf: [posix.PATH_MAX+1]u8
	n := copy(root_buf[:], string(fixture))
	n += copy(root_buf[n:],"/root")
	m := copy(cwd_buf[:],root_buf[:n])
	m += copy(cwd_buf[m:],"/launch")
	root_path, cwd_path := string(root_buf[:n]), string(cwd_buf[:m])
	if !testing.expect(t,guard_pinned_paths(root,cwd,root_path,cwd_path)) {return}
	if !testing.expect(t,posix.renameat(parent,"root",parent,"old") == .OK) {return}
	if !testing.expect(t,posix.mkdirat(parent,"root",mode) == .OK) {return}
	replacement := posix.openat(parent,"root",{.DIRECTORY,.NOFOLLOW,.CLOEXEC})
	if !testing.expect(t,replacement >= 0) {return}
	defer _ = posix.close(replacement)
	if !testing.expect(t,posix.renameat(root,"launch",replacement,"launch") == .OK) {return}
	defer _ = posix.unlinkat(replacement,"launch",{.REMOVEDIR})
	testing.expect(t,guard_exact_path(cwd,cwd_path))
	testing.expect(t,!guard_pinned_paths(root,cwd,root_path,cwd_path))
}
