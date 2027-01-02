#+build darwin
package runhost

// Bounded native Git child for the finalization operation. Fixed argv, a
// clean fixed environment, no shell, no inherited descriptors, bounded input
// and output and a monotonic deadline per command. The launch is the pinned
// process package's spawn, which closes every descriptor but the three streams
// by default. The caller owns the child record until gf_child_release returns.
// Raw output is never echoed.

import process "../../vendor/miko/process"
import libc "core:c"
import "core:mem"
import "core:sys/posix"
import "core:time"

@(private)
GF_GIT :: "/usr/bin/git"
@(private)
GF_COMMAND_MS :: 10_000
// Cleanup only: how long an abandoned transaction may take to read end of file
// and release its ref lock before it is killed. Nothing is published in it.
@(private)
GF_ABORT_MS :: 2000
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

// Test seams; the zero value is waitpid and kill(SIGKILL) made for real.
// gf_spawn keeps them. ctx is the test's and outlives the child.
@(private)
Gf_Seams :: struct {
	wait: Gf_Wait,
	kill: Gf_Kill,
	ctx:  rawptr,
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

// Start one child in its own process group with stdin, stdout and a discarded
// stderr. Without want_stdin the input pipe is closed at once, so the child
// reads end of file. A child that is still ours is never overwritten.
@(private)
gf_spawn :: proc(c: ^Gf_Child, a: ^Gf_Argv, want_stdin: bool) -> bool {
	if c.live {return false}
	seams := c.seams
	c^ = {}
	c.seams = seams
	c.in_fd, c.out_fd = -1, -1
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
	// A failed launch holds no descriptor and no process.
	launched: process.Child
	spec := process.Launch_Spec{exe = a.argv[0], argv = raw_data(a.argv[:]), envp = raw_data(envp[:]), cwd = "/"}
	if process.launch(&launched, spec).stage != .None {return false}
	// One owner from here: the pid and both descriptors move into c.
	c.pid = posix.pid_t(launched.pid)
	c.in_fd, c.out_fd = i32(launched.in_wr), i32(launched.out_rd)
	process.child_init(&launched)
	c.live = true
	if !want_stdin {gf_close_stdin(c)}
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
	if ready < 0 {return false, posix.errno() == .EINTR}
	if ready == 0 {return false, true}
	got := posix.read(posix.FD(c.out_fd), raw_data(c.buf[c.n:]), libc.size_t(len(c.buf) - c.n))
	if got < 0 {
		// The parent end is nonblocking; the deadline bounds the retries.
		err := posix.errno()
		return false, err == .EAGAIN || err == .EINTR
	}
	if got == 0 {return true, true}
	c.n += int(got)
	return false, true
}

// Wait until stdout holds the acknowledgement. Anything buffered beyond it is
// not part of the protocol, so the match is the whole buffer.
@(private)
gf_expect :: proc(c: ^Gf_Child, want: string) -> bool {
	for c.n < len(want) {
		eof, ok := gf_read_more(c)
		if !ok || eof {return false}
	}
	return string(c.buf[:c.n]) == want
}

// Writes text to the child within the command's deadline. `sent` counts the
// bytes the pipe accepted, which the child may act on even when ok is false.
@(private)
gf_write :: proc(c: ^Gf_Child, text: string) -> (sent: int, ok: bool) {
	if c.in_fd < 0 {return 0, false}
	data := transmute([]u8)text
	for sent < len(data) {
		left := gf_remaining_ms(c)
		if left <= 0 {return sent, false}
		pfd := [1]posix.pollfd{{fd = posix.FD(c.in_fd), events = {.OUT}}}
		ready := posix.poll(raw_data(pfd[:]), 1, libc.int(min(left, 1000)))
		if ready < 0 {
			if posix.errno() != .EINTR {return sent, false}
			continue
		}
		if ready == 0 {continue}
		// The wait may have used up the budget.
		if gf_remaining_ms(c) <= 0 {return sent, false}
		n := posix.write(posix.FD(c.in_fd), raw_data(data[sent:]), libc.size_t(int(len(data)) - sent))
		if n < 0 {
			err := posix.errno()
			if err != .EAGAIN && err != .EINTR {return sent, false}
			time.sleep(time.Millisecond)
			continue
		}
		if n == 0 {return sent, false}
		sent += int(n)
	}
	return sent, true
}

@(private)
gf_send :: proc(c: ^Gf_Child, text: string) -> bool {
	_, ok := gf_write(c, text)
	return ok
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

// Ends a child that was sent no commit byte. Closing its input first lets git
// abort the transaction and remove its own lock, also when the command's budget
// is spent: a kill before that would leave the lock behind. The wait has its own
// small budget and ends in a kill; a child that could not be reaped stays owned.
@(private)
gf_abort :: proc(c: ^Gf_Child) {
	if !c.live {return}
	gf_close_stdin(c)
	c.n = 0
	c.started = time.tick_now()
	c.budget_ms = GF_ABORT_MS
	_ = gf_child_finish(c)
}

// Run one read-only Git command with no stdin and return its bounded stdout.
@(private)
gf_run :: proc(c: ^Gf_Child, a: ^Gf_Argv) -> bool {
	if !gf_spawn(c, a, false) {return false}
	return gf_child_finish(c)
}
