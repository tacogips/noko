#+build darwin
#+test
package runhost

import "core:fmt"
import "core:sys/posix"
import "core:testing"
import "core:time"
import fr "../flowrun"

// The reap of the finalization child. A shell stands in for git.

@(private = "file")
Reap_Probe :: struct {
	interrupts:    int, // waits to answer with EINTR before the real one
	after_kill:    int, // the same, counted from the kill
	kills, reaps:  int,
	waits:         int,
	expire:        ^Gf_Child, // lifetime: the test's, its budget ends at the next reaped or running poll
	failures:      int, // waits to answer with `failure`
	failure:       posix.Errno,
	taken:         bool, // the failing waits still collect an ended child
}

@(private = "file")
probe_wait :: proc(ctx: rawptr, pid: posix.pid_t, status: ^i32, poll: bool) -> (posix.pid_t, posix.Errno) {
	p := (^Reap_Probe)(ctx)
	p.waits += 1
	if p.interrupts > 0 {
		p.interrupts -= 1
		return -1, .EINTR
	}
	if p.failures > 0 {
		p.failures -= 1
		// As when another waiter took the child: it is collected here and only
		// the error is reported.
		if p.taken && posix.waitpid(pid, status, {}) == pid {p.reaps += 1}
		return -1, p.failure
	}
	got := posix.waitpid(pid, status, {.NOHANG} if poll else {})
	if got == pid {p.reaps += 1}
	if poll && p.expire != nil {
		// A successful exit is collected, or the child is found running, and the
		// budget ends right after.
		if got == 0 || got == pid {
			p.expire.budget_ms = 0
			p.expire = nil
		}
	}
	return got, posix.errno() if got < 0 else .NONE
}

@(private = "file")
probe_kill :: proc(ctx: rawptr, pid: posix.pid_t) {
	p := (^Reap_Probe)(ctx)
	p.kills += 1
	p.interrupts = p.after_kill
	_ = posix.kill(pid, .SIGKILL)
}

@(private = "file")
shell :: proc(t: ^testing.T, c: ^Gf_Child, script: string, p: ^Reap_Probe, budget_ms: int) -> bool {
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed && gf_spawn(c, &argv, false)) {return false}
	c.wait, c.kill, c.ctx = probe_wait, probe_kill, p
	c.budget_ms = budget_ms
	return true
}

// Every row ends with the child reaped exactly once, its pipes closed and no
// further signal to its pid.
@(private = "file")
finished :: proc(t: ^testing.T, c: ^Gf_Child, p: ^Reap_Probe, kills: int, name: string) {
	testing.expectf(t, !c.live && c.in_fd == -1 && c.out_fd == -1, "%s: still owned", name)
	testing.expectf(t, p.reaps == 1, "%s: %d reaps", name, p.reaps)
	testing.expectf(t, p.kills == kills, "%s: %d kills", name, p.kills)
	waits := p.waits
	testing.expect(t, gf_kill_wait(c))
	testing.expectf(t, p.kills == kills && p.waits == waits, "%s: a reaped pid was signalled again", name)
}

@(test)
a_finished_git_child_is_reaped_within_its_budget :: proc(t: ^testing.T) {
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	// The last resort of a failed row; a reaped child is not touched.
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}
	Row :: struct {
		name, script: string,
		probe:        Reap_Probe,
		budget_ms:    int,
		ok:           bool,
		kills:        int,
	}
	// STALL closes its output and then stays.
	STALL :: "exec >&-; exec /bin/sleep 30"
	rows := [?]Row{
		{"clean exit", "exit 0", {}, 5000, true, 0},
		{"clean exit under interrupts", "exit 0", {interrupts = 4}, 5000, true, 0},
		{"failed exit", "exit 3", {}, 5000, false, 0},
		{"late exit is still in time", "exec >&-; exec /bin/sleep 0.2", {}, 5000, true, 0},
		{"stalls after closing", STALL, {}, 300, false, 1},
		{"interrupted before the kill", STALL, {interrupts = 6}, 300, false, 1},
		{"interrupted after the kill", STALL, {after_kill = 6}, 300, false, 1},
	}
	for &row in rows {
		if !shell(t, c, row.script, &row.probe, row.budget_ms) {return}
		start := time.tick_now()
		ok := gf_child_finish(c)
		elapsed := time.tick_since(start)
		testing.expectf(t, ok == row.ok, "%s: %v", row.name, ok)
		testing.expectf(t, elapsed < 10 * time.Second, "%s: took %v", row.name, elapsed)
		finished(t, c, &row.probe, row.kills, row.name)
	}
}

// The budget ends between a poll and what follows it.
@(test)
a_git_exit_observed_after_the_budget_is_not_success :: proc(t: ^testing.T) {
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}

	// The first wait of this row blocks until the child ended, so its zero exit is
	// really collected, and the budget ends before the answer arrives.
	p := Reap_Probe{expire = c}
	if !shell(t, c, "exit 0", &p, 5000) {return}
	c.wait = late_reap
	testing.expect(t, !gf_child_finish(c), "a late exit counted")
	finished(t, c, &p, 0, "late clean exit")

	// Still running when the budget ends: one kill and one reap.
	p = {expire = c}
	if !shell(t, c, "exec >&-; exec /bin/sleep 30", &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c))
	finished(t, c, &p, 1, "expired while running")
}

@(private = "file")
late_reap :: proc(ctx: rawptr, pid: posix.pid_t, status: ^i32, poll: bool) -> (posix.pid_t, posix.Errno) {
	p := (^Reap_Probe)(ctx)
	p.waits += 1
	got := posix.waitpid(pid, status, {})
	if got == pid {
		p.reaps += 1
		p.expire.budget_ms = 0
	}
	return got, posix.errno() if got < 0 else .NONE
}

@(test)
an_inconclusive_git_wait_keeps_the_child :: proc(t: ^testing.T) {
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}
	STALL :: "exec >&-; exec /bin/sleep 30"

	// One unexpected error fails the command and the child is killed and reaped.
	p := Reap_Probe{failures = 1, failure = .EINVAL}
	if !shell(t, c, STALL, &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c))
	finished(t, c, &p, 1, "one failed wait")

	// A wait that keeps failing ends without spinning and keeps the child ours,
	// so a later cleanup signals and reaps it.
	p = {failures = 1 + GF_WAIT_FAILURES, failure = .EINVAL}
	if !shell(t, c, STALL, &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c))
	testing.expect(t, c.live && p.reaps == 0 && p.kills == 1 && p.failures == 0, "the child was given up")
	testing.expect(t, gf_kill_wait(c))
	finished(t, c, &p, 2, "cleanup after failed waits")

	// ECHILD is conclusive: the pid is not signalled, then or later.
	p = {failures = 1, failure = .ECHILD, taken = true}
	if !shell(t, c, "exit 0", &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c), "a lost child counted as success")
	finished(t, c, &p, 0, "no child")
}

// Waits fail until the owner has been through several bounded phases; only then
// is the child collected. Both owners that free a record are driven through
// their own exit.
@(test)
a_git_owner_never_frees_a_live_child :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	// Git fails in a repository that is not there, so both exits are early ones.
	REPO :: "/var/empty/no-repository"
	failures := [?]int{1 + GF_WAIT_FAILURES, 3 * GF_WAIT_FAILURES + 5}
	for count in failures {
		p := Reap_Probe{failures = count, failure = .EINVAL}
		a := Gf_Args{repo = REPO, child_seams = {wait = probe_wait, kill = probe_kill, ctx = &p}}
		for &b in a.req.p {b = '1'}
		for &b in a.req.c {b = '2'}
		testing.expectf(t, gf_git_lineage(&a) == .Lineage, "lineage, %d", count)
		testing.expectf(t, p.failures == 0 && p.reaps == 1, "lineage, %d: %d left, %d reaps", count, p.failures, p.reaps)
		testing.expectf(t, p.kills >= count / GF_WAIT_FAILURES, "lineage, %d: %d kills", count, p.kills)

		p = {failures = count, failure = .EINVAL}
		ref := "refs/heads/main"
		copy(a.req.ref[:], ref)
		a.req.ref_len = len(ref)
		s, serr := new(Session)
		if !testing.expect(t, serr == nil) {return}
		defer free(s)
		s.a = context.allocator
		f := Gf_Final{args = &a}
		reason, sent := gf_publish(s, &f)
		testing.expectf(t, reason == .Unknown && !sent, "publish, %d: %v %v", count, reason, sent)
		testing.expectf(t, p.failures == 0 && p.reaps == 1, "publish, %d: %d left, %d reaps", count, p.failures, p.reaps)
	}
}

// After the commit line the answer is Unknown and sent, the line went out once
// and the release still reaps.
@(test)
a_failed_commit_is_unknown_and_sent_once :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	p := Reap_Probe{}
	argv: Gf_Argv
	// Answers the commit, repeats every further line as an error and fails.
	script := "read a; printf 'commit: ok\\n'; while read b; do printf again; done; exit 3"
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed && gf_spawn(c, &argv, true)) {
		free(c)
		return
	}
	c.wait, c.kill, c.ctx = probe_wait, probe_kill, &p
	p.failures, p.failure = 1 + GF_WAIT_FAILURES, .EINVAL
	reason, sent := gf_commit(c)
	testing.expect(t, reason == .Unknown && sent)
	testing.expectf(t, string(c.buf[:c.n]) == "commit: ok\n", "output %q", string(c.buf[:c.n]))
	testing.expect(t, c.live && c.in_fd == -1 && c.out_fd == -1)
	gf_child_release(c)
	testing.expect(t, !c.live && p.reaps == 1 && p.failures == 0)
	free(c)
}

// What an isolated fixture process reports through its exit status.
@(private = "file")
SETUP_EXACT :: 40
@(private = "file")
SETUP_REFUSED :: 41

// Runs one command in a forked fixture that first closes the given standard
// slots, so the runner's own descriptors are never touched. No allocation
// happens in the fixture.
@(private = "file")
fixture :: proc(c: ^Gf_Child, argv: ^Gf_Argv, want_stdin: bool, refuse: Gf_Setup, closed: bit_set[0 ..< 3], want: string) -> int {
	pid := posix.fork()
	if pid < 0 {return -1}
	if pid == 0 {
		for slot in 0 ..< 3 {
			if slot in closed {posix.close(posix.FD(slot))}
		}
		c.refuse = refuse
		if !gf_spawn(c, argv, want_stdin) {posix._exit(1)}
		if want_stdin {
			// The child may already have refused; only the result below counts.
			_ = gf_send(c, "in\n")
		}
		ok := gf_child_finish(c)
		if !ok {posix._exit(SETUP_REFUSED)}
		posix._exit(SETUP_EXACT if string(c.buf[:c.n]) == want else 2)
	}
	status: i32
	for {
		got := posix.waitpid(pid, &status, {})
		if got == pid {break}
		if got < 0 && posix.errno() != .EINTR {return -1}
	}
	return int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
}

@(test)
a_git_child_execs_only_with_its_streams_mapped :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-gf-setup-XXXXXX")
	witness: [posix.PATH_MAX + 8]u8
	n := copy(witness[:], root)
	copy(witness[n:], "/ran")
	path := cstring(&witness[0])
	defer {
		posix.unlink(path)
		posix.rmdir(cstring(&tmpl[0]))
	}
	// The witness shows the exec. stderr must take a write and keep it away from
	// the captured stream.
	script_buf: [posix.PATH_MAX + 128]u8
	script := fmt.bprintf(script_buf[:], ": >'%s'; read x || x=eof; echo lost >&2 && printf 'out:%%s' \"$x\"", path)
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed) {return}
	for want_stdin in ([2]bool{false, true}) {
		want := "out:in" if want_stdin else "out:eof"
		closed_rows := [?]bit_set[0 ..< 3]{{}, {0}, {1}, {2}, {0, 1}, {0, 1, 2}}
		for closed in closed_rows {
			posix.unlink(path)
			code := fixture(c, &argv, want_stdin, .None, closed, want)
			testing.expectf(t, code == SETUP_EXACT, "stdin %v closed %v: %d", want_stdin, closed, code)
			testing.expectf(t, posix.access(path, {}) == .OK, "stdin %v closed %v: no exec", want_stdin, closed)
		}
		for refuse in Gf_Setup {
			if refuse == .None {continue}
			posix.unlink(path)
			code := fixture(c, &argv, want_stdin, refuse, {}, want)
			testing.expectf(t, code == SETUP_REFUSED, "stdin %v refused %v: %d", want_stdin, refuse, code)
			testing.expectf(t, posix.access(path, {}) != .OK, "stdin %v refused %v: exec ran", want_stdin, refuse)
		}
	}
}

// Where the helper's descriptors must lie in one placement row.
@(private = "file")
Placement :: struct {
	want_stdin: bool,
	first:      posix.FD, // the lowest free descriptor when gf_spawn starts
	control:    posix.FD, // open and unrelated, above what gf_spawn closes
	want_closed: bool, // the negative control: a wrong claim about `control`
}

// Above what any row uses.
@(private = "file")
PLACEMENT_LIMIT :: 1024
@(private = "file")
PLACEMENT_CONTROL :: posix.FD(900)

@(private = "file")
descriptor_closed :: proc(fd: posix.FD) -> bool {
	return posix.fcntl(fd, .GETFD) == -1 && posix.errno() == .EBADF
}

// Forked child, before the exec and before the descriptors up to 255 are swept.
@(private = "file")
inspect_placement :: proc(ctx: rawptr, used: Gf_Mapped) -> bool {
	p := (^Placement)(ctx)
	next := p.first
	// outp, then inp, then /dev/null, then the three copies, without a gap.
	for fd, i in used.originals {
		if !p.want_stdin && (i == 2 || i == 3) {
			if fd != -1 {return false}
			continue
		}
		if fd != next || !descriptor_closed(fd) {return false}
		next += 1
	}
	for fd in used.moved {
		if fd != next || !descriptor_closed(fd) {return false}
		next += 1
	}
	for slot in 0 ..< 3 {
		if descriptor_closed(posix.FD(slot)) {return false}
	}
	return descriptor_closed(p.control) == p.want_closed
}

// Setup failures of the fixture have their own codes, so none reads as a result.
@(private = "file")
placement_fixture :: proc(c: ^Gf_Child, argv: ^Gf_Argv, p: ^Placement, want: string) -> int {
	pid := posix.fork()
	if pid < 0 {return -1}
	if pid == 0 {
		limit: posix.rlimit
		if posix.getrlimit(.NOFILE, &limit) != .OK {posix._exit(10)}
		if limit.rlim_cur < PLACEMENT_LIMIT {
			limit.rlim_cur = PLACEMENT_LIMIT
			if posix.setrlimit(.NOFILE, &limit) != .OK {posix._exit(11)}
		}
		// Only this fork's table changes.
		for fd in 3 ..< PLACEMENT_LIMIT {
			posix.close(posix.FD(fd))
		}
		null := posix.open("/dev/null", {.RDWR})
		for null >= 0 && null < 3 {
			null = posix.open("/dev/null", {.RDWR})
		}
		if null != 3 {posix._exit(12)}
		for fd := posix.FD(4); fd < p.first; fd += 1 {
			if posix.dup2(null, fd) != fd {posix._exit(13)}
		}
		if posix.dup2(null, p.control) != p.control {posix._exit(14)}
		c.inspect, c.ctx = inspect_placement, p
		if !gf_spawn(c, argv, p.want_stdin) {posix._exit(1)}
		if p.want_stdin {
			_ = gf_send(c, "in\n")
		}
		if !gf_child_finish(c) {posix._exit(SETUP_REFUSED)}
		posix._exit(SETUP_EXACT if string(c.buf[:c.n]) == want else 2)
	}
	status: i32
	for {
		got := posix.waitpid(pid, &status, {})
		if got == pid {break}
		if got < 0 && posix.errno() != .EINTR {return -1}
	}
	return int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
}

// The originals end at 255 while the copies start at 256, then everything lies
// above 255.
@(test)
a_git_child_closes_its_high_stream_copies :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-gf-high-XXXXXX")
	witness: [posix.PATH_MAX + 8]u8
	n := copy(witness[:], root)
	copy(witness[n:], "/ran")
	path := cstring(&witness[0])
	defer {
		posix.unlink(path)
		posix.rmdir(cstring(&tmpl[0]))
	}
	script_buf: [posix.PATH_MAX + 128]u8
	script := fmt.bprintf(script_buf[:], ": >'%s'; read x || x=eof; printf 'out:%%s' \"$x\"", path)
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed) {return}
	for want_stdin in ([2]bool{false, true}) {
		want := "out:in" if want_stdin else "out:eof"
		// Originals 251..255 or 253..255, then every number above 255.
		firsts := [2]posix.FD{251 if want_stdin else 253, 300}
		for first in firsts {
			p := Placement{want_stdin = want_stdin, first = first, control = PLACEMENT_CONTROL}
			posix.unlink(path)
			code := placement_fixture(c, &argv, &p, want)
			testing.expectf(t, code == SETUP_EXACT, "stdin %v from %d: %d", want_stdin, first, code)
			testing.expectf(t, posix.access(path, {}) == .OK, "stdin %v from %d: no exec", want_stdin, first)
			// The same look reports an open descriptor, so it can fail.
			p.want_closed = true
			posix.unlink(path)
			code = placement_fixture(c, &argv, &p, want)
			testing.expectf(t, code == SETUP_REFUSED, "control, stdin %v from %d: %d", want_stdin, first, code)
			testing.expectf(t, posix.access(path, {}) != .OK, "control, stdin %v from %d: exec ran", want_stdin, first)
		}
	}
}
