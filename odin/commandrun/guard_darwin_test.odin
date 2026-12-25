#+test
#+build darwin
package commandrun

import "core:c"
import "core:testing"

@(private = "file")
Faults :: struct {
	calls:   int,
	fail_at: int, // 1-based fcntl call to fail, 0 for none
	forks:   int,
	real:    bool, // fork for real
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
