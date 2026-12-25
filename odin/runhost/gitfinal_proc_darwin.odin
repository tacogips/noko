#+build darwin
package runhost

// Bounded native Git child for the finalization operation. Fixed argv, a
// clean fixed environment, no shell, no inherited descriptors, bounded
// output and a monotonic deadline per command. The caller owns the child
// record until gf_child_release returns. Raw output is never echoed.

import libc "core:c"
import "core:mem"
import "core:sys/posix"
import "core:time"

@(private)
GF_GIT :: "/usr/bin/git"
@(private)
GF_COMMAND_MS :: 10_000
@(private)
GF_STREAM_BYTES :: 65536
@(private)
GF_ARGV_BYTES :: 4096
@(private)
GF_ARGV_MAX :: 24

@(private)
Gf_Argv :: struct {
	text: [GF_ARGV_BYTES]u8,
	n:    int,
	argv: [GF_ARGV_MAX + 1]cstring,
	argc: int,
}

@(private)
gf_argv_push :: proc(a: ^Gf_Argv, s: string) -> bool {
	if a.argc >= GF_ARGV_MAX || a.n + len(s) + 1 > GF_ARGV_BYTES {return false}
	for i in 0 ..< len(s) {
		if s[i] == 0 {return false}
	}
	start := a.n
	copy(a.text[start:], s)
	a.text[start + len(s)] = 0
	a.n += len(s) + 1
	a.argv[a.argc] = cstring(&a.text[start])
	a.argc += 1
	a.argv[a.argc] = nil
	return true
}

// The common fixed prefix: explicit git directory and work tree, hooks,
// replacement objects, maintenance, protocols and optional locks disabled.
@(private)
gf_argv_base :: proc(a: ^Gf_Argv, repo: string) -> bool {
	git_dir := [1100]u8{}
	if len(repo) + 6 > len(git_dir) {return false}
	copy(git_dir[:], "--git-dir=")
	copy(git_dir[10:], repo)
	copy(git_dir[10 + len(repo):], "/.git")
	work := [1100]u8{}
	copy(work[:], "--work-tree=")
	copy(work[12:], repo)
	return gf_argv_push(a, GF_GIT) &&
		gf_argv_push(a, string(git_dir[:10 + len(repo) + 5])) &&
		gf_argv_push(a, string(work[:12 + len(repo)])) &&
		gf_argv_push(a, "--no-pager") &&
		gf_argv_push(a, "--no-replace-objects") &&
		gf_argv_push(a, "--no-optional-locks") &&
		gf_argv_push(a, "-c") && gf_argv_push(a, "core.hooksPath=/dev/null") &&
		gf_argv_push(a, "-c") && gf_argv_push(a, "core.fsmonitor=false") &&
		gf_argv_push(a, "-c") && gf_argv_push(a, "protocol.allow=never") &&
		gf_argv_push(a, "-c") && gf_argv_push(a, "gc.auto=0") &&
		gf_argv_push(a, "-c") && gf_argv_push(a, "core.logAllRefUpdates=false")
}

@(private)
Gf_Child :: struct {
	pid:     posix.pid_t,
	in_fd:   i32,
	out_fd:  i32,
	buf:     [GF_STREAM_BYTES]u8,
	n:       int,
	started: time.Tick,
	budget_ms: int, // of one command, from the spawn to the reap
	live:    bool, // the pid is still ours to kill and reap
	using seams: Gf_Seams,
}

// Test seams; the zero value is waitpid, kill(SIGKILL) and every child setup
// call made for real. gf_spawn keeps them. ctx is the test's and outlives the
// child.
@(private)
Gf_Seams :: struct {
	wait:   Gf_Wait,
	kill:   Gf_Kill,
	ctx:    rawptr,
	refuse: Gf_Setup,
	// Runs in the forked child between the mapping and the exec, so it may only
	// make async-signal-safe calls. False ends the child without an exec.
	inspect: Gf_Inspect,
}

@(private)
Gf_Inspect :: #type proc(ctx: rawptr, used: Gf_Mapped) -> bool

// The descriptors one mapping held besides the three streams: both ends of the
// output and input pipes, /dev/null and the three copies. -1 is one that was
// never made.
@(private)
Gf_Mapped :: struct {
	originals: [5]posix.FD, // outp[0], outp[1], inp[0], inp[1], /dev/null
	moved:     [3]posix.FD,
}

// The calls that map the child's standard streams before exec.
@(private)
Gf_Setup :: enum u8 {
	None,
	Open_Null,
	Move_In,
	Move_Out,
	Move_Null,
	Dup_In,
	Dup_Out,
	Dup_Err,
	Close_Original,
	Close_Moved,
}

// One waitpid: the pid that was reaped, zero when `poll` found it running, or
// a negative value with its errno.
@(private)
Gf_Wait :: #type proc(ctx: rawptr, pid: posix.pid_t, status: ^i32, poll: bool) -> (posix.pid_t, posix.Errno)

@(private)
Gf_Kill :: #type proc(ctx: rawptr, pid: posix.pid_t)

@(private)
gf_remaining_ms :: proc(c: ^Gf_Child) -> int {
	spent := int(time.duration_milliseconds(time.tick_since(c.started)))
	return c.budget_ms - spent
}

// Child side of the fork, so only async-signal-safe calls. A pipe end or
// /dev/null can sit in slot 0, 1 or 2 when the parent had one closed, so all
// three sources move above 2 before any of them is mapped. Afterwards every
// descriptor this helper holds above 2 is closed, whatever its number: the
// copies can lie past the range that gf_spawn closes. A refused call, or a
// close whose outcome is unknown, ends the child without an exec.
@(private)
gf_map_streams :: proc(refuse: Gf_Setup, inp, outp: [2]posix.FD, want_stdin: bool) -> Gf_Mapped {
	null := posix.FD(-1) if refuse == .Open_Null else posix.open("/dev/null", {.RDWR})
	if null < 0 {posix._exit(126)}
	sources := [3]posix.FD{inp[0] if want_stdin else null, outp[1], null}
	moves := [3]Gf_Setup{.Move_In, .Move_Out, .Move_Null}
	used := Gf_Mapped{originals = {outp[0], outp[1], inp[0] if want_stdin else -1, inp[1] if want_stdin else -1, null}}
	for source, i in sources {
		used.moved[i] = -1 if refuse == moves[i] else posix.FD(posix.fcntl(source, .DUPFD, libc.int(3)))
		if used.moved[i] < 0 {posix._exit(126)}
	}
	dups := [3]Gf_Setup{.Dup_In, .Dup_Out, .Dup_Err}
	for source, i in used.moved {
		mapped := posix.FD(-1) if refuse == dups[i] else posix.dup2(source, posix.FD(i))
		if mapped < 0 {posix._exit(126)}
	}
	// A number up to 2 now names a stream.
	for fd in used.originals {
		if fd > 2 && (refuse == .Close_Original || posix.close(fd) != .OK) {posix._exit(126)}
	}
	for fd in used.moved {
		if refuse == .Close_Moved || posix.close(fd) != .OK {posix._exit(126)}
	}
	return used
}

// Start one child. stdin is a pipe when want_stdin, else /dev/null.
// Child stderr is /dev/null. Descriptors above 2 close in the child. A child
// that is still ours is never overwritten.
@(private)
gf_spawn :: proc(c: ^Gf_Child, a: ^Gf_Argv, want_stdin: bool) -> bool {
	if c.live {return false}
	seams := c.seams
	c^ = {}
	c.seams = seams
	c.in_fd, c.out_fd = -1, -1
	inp, outp: [2]posix.FD
	if posix.pipe(&outp) != .OK {return false}
	if want_stdin {
		if posix.pipe(&inp) != .OK {
			posix.close(outp[0])
			posix.close(outp[1])
			return false
		}
	}
	// Build the environment before fork: no allocation after it.
	envp := [?]cstring{
		"PATH=/usr/bin:/bin",
		"HOME=/var/empty",
		"LC_ALL=C",
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_TERMINAL_PROMPT=0",
		"GIT_NO_REPLACE_OBJECTS=1",
		"GIT_OPTIONAL_LOCKS=0",
		"GIT_ASKPASS=/usr/bin/false",
		"GIT_EXTERNAL_DIFF=/usr/bin/false",
		"GIT_PAGER=cat",
		"GIT_ATTR_NOSYSTEM=1",
		nil,
	}
	c.started = time.tick_now()
	c.budget_ms = GF_COMMAND_MS
	pid := posix.fork()
	if pid < 0 {
		posix.close(outp[0])
		posix.close(outp[1])
		if want_stdin {
			posix.close(inp[0])
			posix.close(inp[1])
		}
		return false
	}
	if pid == 0 {
		used := gf_map_streams(seams.refuse, inp, outp, want_stdin)
		if seams.inspect != nil && !seams.inspect(seams.ctx, used) {posix._exit(126)}
		for fd in 3 ..< 256 {
			posix.close(posix.FD(fd))
		}
		_ = posix.execve(a.argv[0], raw_data(a.argv[:]), raw_data(envp[:]))
		posix._exit(127)
	}
	posix.close(outp[1])
	c.out_fd = i32(outp[0])
	if want_stdin {
		posix.close(inp[0])
		c.in_fd = i32(inp[1])
	}
	c.pid = pid
	c.live = true
	return true
}

// Closes what is still open of the two pipes.
@(private)
gf_close_pipes :: proc(c: ^Gf_Child) {
	gf_close_stdin(c)
	if c.out_fd >= 0 {
		posix.close(posix.FD(c.out_fd))
		c.out_fd = -1
	}
}

// What one wait showed. Only Reaped and Gone end the ownership of the pid.
@(private)
Gf_Waited :: enum u8 {
	Running,
	Reaped,
	Gone, // ECHILD: there is no child of ours left to signal
	Interrupted,
	Failed, // nothing is known about the child, it stays ours
}

// One reap phase after a kill ends after this many failed waits or this long,
// so neither a broken wait nor a failed kill can block or spin it.
@(private)
GF_WAIT_FAILURES :: 16
@(private)
GF_REAP_MS :: 1000
// Between two phases of the owner that still holds a child.
@(private)
GF_REAP_PAUSE :: 100 * time.Millisecond

@(private)
gf_wait_once :: proc(c: ^Gf_Child, status: ^i32, poll: bool) -> Gf_Waited {
	got: posix.pid_t
	err: posix.Errno
	if c.wait != nil {
		got, err = c.wait(c.ctx, c.pid, status, poll)
	} else {
		got = posix.waitpid(c.pid, status, {.NOHANG} if poll else {})
		if got < 0 {err = posix.errno()}
	}
	if got == c.pid {
		c.live = false
		return .Reaped
	}
	if got >= 0 {return .Running}
	#partial switch err {
	case .EINTR:
		return .Interrupted
	case .ECHILD:
		c.live = false
		return .Gone
	}
	return .Failed
}

// One phase: kills a child that is still ours and polls for its reap, past any
// interrupt. True when this call reaped it or nothing was left to reap. False
// leaves the child ours, unless the wait showed that it was gone.
@(private)
gf_kill_wait :: proc(c: ^Gf_Child) -> bool {
	if !c.live {return true}
	if c.kill != nil {
		c.kill(c.ctx, c.pid)
	} else {
		_ = posix.kill(c.pid, .SIGKILL)
	}
	gf_close_pipes(c)
	status: i32
	start := time.tick_now()
	for failures := 0; failures < GF_WAIT_FAILURES && time.duration_milliseconds(time.tick_since(start)) < GF_REAP_MS; {
		switch gf_wait_once(c, &status, true) {
		case .Reaped:
			return true
		case .Gone:
			return false
		case .Failed:
			failures += 1
		case .Running, .Interrupted:
			time.sleep(time.Millisecond)
		}
	}
	return false
}

// The one cleanup of an owner that is about to give up its record. The record
// holds the pid until the child is reaped or known to be gone, so this repeats
// the bounded phase, with a pause, for as long as the child is still ours.
// There is no other reaper. A child that was never spawned is left alone.
@(private)
gf_child_release :: proc(c: ^Gf_Child) {
	for c.live {
		if gf_kill_wait(c) || !c.live {return}
		time.sleep(GF_REAP_PAUSE)
	}
}

// Releases a child and then its record. The pointer is cleared.
@(private)
gf_child_free :: proc(c: ^^Gf_Child, allocator: mem.Allocator) {
	if c^ == nil {return}
	gf_child_release(c^)
	mem.zero_explicit(c^, size_of(Gf_Child))
	free(c^, allocator)
	c^ = nil
}

// Read more stdout bytes within the deadline. false on timeout, overflow or error.
@(private)
gf_read_more :: proc(c: ^Gf_Child) -> (eof: bool, ok: bool) {
	left := gf_remaining_ms(c)
	if left <= 0 || c.n >= len(c.buf) {return false, false}
	pfd := [1]posix.pollfd{{fd = posix.FD(c.out_fd), events = {.IN}}}
	ready := posix.poll(raw_data(pfd[:]), 1, libc.int(min(left, 1000)))
	if ready < 0 {return false, false}
	if ready == 0 {return false, true}
	got := posix.read(posix.FD(c.out_fd), raw_data(c.buf[c.n:]), libc.size_t(len(c.buf) - c.n))
	if got < 0 {return false, false}
	if got == 0 {return true, true}
	c.n += int(got)
	return false, true
}

// Wait until stdout holds exactly the expected prefix, line by line.
@(private)
gf_expect :: proc(c: ^Gf_Child, want: string) -> bool {
	for c.n < len(want) {
		eof, ok := gf_read_more(c)
		if !ok || eof {return false}
	}
	return string(c.buf[:len(want)]) == want
}

@(private)
gf_send :: proc(c: ^Gf_Child, text: string) -> bool {
	if c.in_fd < 0 {return false}
	return write_all_fd(c.in_fd, transmute([]u8)text)
}

@(private)
gf_close_stdin :: proc(c: ^Gf_Child) {
	if c.in_fd >= 0 {
		posix.close(posix.FD(c.in_fd))
		c.in_fd = -1
	}
}

// Drain stdout to EOF and reap, both within what is left of the command's
// budget: a child that closed its output may still not end. exit_ok is true
// only for a normal exit with status zero seen in time. Any failure kills and
// joins.
@(private)
gf_child_finish :: proc(c: ^Gf_Child) -> (exit_ok: bool) {
	gf_close_stdin(c)
	for {
		eof, ok := gf_read_more(c)
		if !ok {
			_ = gf_kill_wait(c)
			return false
		}
		if eof {break}
	}
	gf_close_pipes(c)
	status: i32
	for {
		// Before every wait: a late wake from the sleep must not collect a success.
		if gf_remaining_ms(c) <= 0 {
			_ = gf_kill_wait(c)
			return false
		}
		switch gf_wait_once(c, &status, true) {
		case .Reaped:
			// The exit counts only when it was observed in time. It stays reaped.
			return gf_remaining_ms(c) > 0 && posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0
		case .Gone:
			return false
		case .Failed:
			_ = gf_kill_wait(c)
			return false
		case .Running, .Interrupted:
			time.sleep(time.Millisecond)
		}
	}
}

// Run one read-only Git command with no stdin and return its bounded stdout.
@(private)
gf_run :: proc(c: ^Gf_Child, a: ^Gf_Argv) -> bool {
	if !gf_spawn(c, a, false) {return false}
	return gf_child_finish(c)
}
