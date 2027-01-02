#+test
#+build darwin
package deliverylocal

import "core:fmt"
import "core:sys/posix"
import "core:testing"
import "core:time"
import dd ".."

@(private)
CUSTODY_SHELL :: "/bin/bash"

@(private)
custody_run_shell :: proc(workspace: ^Workspace, cwd: posix.FD, script: string, args: []string, maps: []FD_Map, timeout: time.Duration, capture: ^Child_Streams) -> (dd.Error, dd.Error) {
	argv: [8]string
	argv[0], argv[1], argv[2], argv[3] = CUSTODY_SHELL, "-c", script, "custody-fixture"
	copy(argv[4:], args)
	return run_child(workspace, CUSTODY_SHELL, argv[:4+len(args)], nil, cwd, maps, timeout, capture)
}

@(private = "file")
Real_Child :: struct {
	pid: posix.pid_t,
	observed, release_on_exit: bool,
	gate: ^posix.FD,
	close_count: int,
	reaped: bool,
}

@(private = "file", thread_local)
real_child: Real_Child

@(private = "file")
track_child_exit :: proc(pid: posix.pid_t) -> (posix.pid_t, posix.Errno) {
	real_child.pid = pid
	info: posix.siginfo_t
	if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOWAIT, .NOHANG}) != 0 do return 0, posix.errno()
	if info.si_pid == pid && !real_child.observed {
		real_child.observed = true
		if real_child.release_on_exit && real_child.gate != nil do _ = close_end(real_child.gate)
	}
	return info.si_pid, .NONE
}

@(private = "file")
track_child_reap :: proc(pid: posix.pid_t) -> (posix.pid_t, i32, posix.Errno) {
	status: i32
	got := posix.waitpid(pid, &status, {})
	if got < 0 do return got, status, posix.errno()
	real_child.reaped = got == pid
	return got, status, .NONE
}

@(private = "file")
expect_child_reaped :: proc(t: ^testing.T) {
	if !testing.expect(t, real_child.pid > 1) do return
	testing.expect(t, real_child.reaped)
	info: posix.siginfo_t
	reaped := posix.waitid(.P_PID, posix.id_t(real_child.pid), &info, {.EXITED, .NOWAIT, .NOHANG})
	reap_errno := posix.errno()
	testing.expect_value(t, reaped, i32(-1))
	testing.expect_value(t, reap_errno, posix.Errno.ECHILD)
}

@(private = "file")
custody_fd_count :: proc() -> int {
	count := 0
	// Count descriptors in the range used by the fixture and production pipes.
	for fd in 0..<256 {
		if posix.fcntl(posix.FD(fd), .GETFD) >= 0 do count += 1
	}
	return count
}

@(test)
child_custody_reaps_exits_and_signal_deaths :: proc(t: ^testing.T) {
	cwd := posix.open("/", {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, cwd >= 0) do return
	defer testing.expect_value(t, close_fd(cwd), dd.Error.None)
	child_test_hooks = {observe = track_child_exit, reap = track_child_reap}
	defer child_test_hooks = {}
	capture, allocated := new(Child_Streams)
	if !testing.expect_value(t, allocated, nil) do return
	defer free(capture)
	descriptors := custody_fd_count()
	for code in ([?]i32{0, 7, 19, -1, 0, 7, 19, -1}) {
		real_child = {}
		script := `printf 'out\000tail'; printf 'err\n' >&2; exit "$1"`
		if code < 0 do script = `printf 'out\000tail'; printf 'err\n' >&2; kill -KILL "$$"`
		args := [?]string{fmt.tprintf("%d", code)}
		primary, cleanup := custody_run_shell(nil, cwd, script, args[:], nil, 5 * time.Second, capture)
		testing.expect_value(t, primary, dd.Error.None)
		testing.expect_value(t, cleanup, dd.Error.None)
		testing.expect_value(t, capture.code, code)
		testing.expect_value(t, string(capture.out[:capture.nout]), "out\x00tail")
		testing.expect_value(t, string(capture.err[:capture.nerr]), "err\n")
		expect_child_reaped(t)
		testing.expect_value(t, custody_fd_count(), descriptors)
	}
}

@(private = "file")
close_and_release_leader :: proc(fd: ^posix.FD) -> dd.Error {
	if fd^ >= 0 {
		real_child.close_count += 1
		if real_child.close_count == 1 && real_child.gate != nil do _ = close_end(real_child.gate)
	}
	return close_end(fd)
}

@(test)
child_custody_waits_after_either_stream_eof :: proc(t: ^testing.T) {
	cwd := posix.open("/", {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, cwd >= 0) do return
	defer testing.expect_value(t, close_fd(cwd), dd.Error.None)
	for stdout_first in ([?]bool{true, false}) {
		gate := Pipe{-1, -1}
		defer testing.expect_value(t, close_pipe(&gate), dd.Error.None)
		if !testing.expect_value(t, make_pipe(&gate, false), dd.Error.None) do return
		// lifetime: teardown is synchronous and the hooks are reset before gate expires.
		real_child = {gate = &gate[1]}
		child_test_hooks = {observe = track_child_exit, reap = track_child_reap, close_reader = close_and_release_leader}
		defer {
			child_test_hooks = {}
			real_child = {}
		}
		script := `
if [ "$1" = out ]; then
    printf out; exec 1>&-
    IFS= read -r -t 8 ignored <&4
    printf err >&2
else
    printf err >&2; exec 2>&-
    IFS= read -r -t 8 ignored <&4
    printf out
fi
exit 7
`
		args := [?]string{"out" if stdout_first else "err"}
		maps := [?]FD_Map{{gate[0], 4}}
		capture, allocated := new(Child_Streams)
		if !testing.expect_value(t, allocated, nil) do return
		defer free(capture)
		primary, cleanup := custody_run_shell(nil, cwd, script, args[:], maps[:], 5 * time.Second, capture)
		testing.expect_value(t, primary, dd.Error.None)
		testing.expect_value(t, cleanup, dd.Error.None)
		testing.expect_value(t, capture.code, i32(7))
		testing.expect_value(t, real_child.close_count, 2)
		testing.expect_value(t, string(capture.out[:capture.nout]), "out")
		testing.expect_value(t, string(capture.err[:capture.nerr]), "err")
		expect_child_reaped(t)
	}
}

@(private = "file")
DESCENDANT_SCRIPT :: `
printf head-out; printf head-err >&2
exec 5>&1 6>&2
ready=$(
    (
        exec 7>&1
        if [ "$1" = closed ]; then exec 1>&- 2>&-; else exec 1>&5 2>&6; fi
        exec 5>&- 6>&-
        printf R >&3
        printf ready >&7
        exec 7>&-
        IFS= read -r -t 8 ignored <&4
        if [ "$1" = trailing ]; then printf tail-out; printf tail-err >&2; fi
        printf F >&3
    ) &
)
exec 5>&- 6>&-
[ "$ready" = ready ] || exit 99
if [ "$1" = running ]; then IFS= read -r -t 8 ignored <&4; fi
exit "$2"
`

@(private = "file")
cancel_after_exit :: proc(data: rawptr) -> bool {
	streams := (^Child_Streams)(data)
	return real_child.observed && streams != nil && streams.nout == len("head-out") && streams.nerr == len("head-err")
}

@(private = "file")
check_descendant :: proc(t: ^testing.T, mode: string, code: i32, want: dd.Error) {
	cwd := posix.open("/", {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, cwd >= 0) do return
	defer testing.expect_value(t, close_fd(cwd), dd.Error.None)
	gate, report := Pipe{-1, -1}, Pipe{-1, -1}
	defer testing.expect_value(t, close_pipe(&gate), dd.Error.None)
	defer testing.expect_value(t, close_pipe(&report), dd.Error.None)
	if !testing.expect_value(t, make_pipe(&gate, false), dd.Error.None) ||
	   !testing.expect_value(t, make_pipe(&report, true), dd.Error.None) {return}
	// lifetime: hooks borrow the gate only for this synchronous call.
	real_child = {gate = &gate[1], release_on_exit = mode == "trailing"}
	child_test_hooks = {observe = track_child_exit, reap = track_child_reap}
	defer {
		child_test_hooks = {}
		real_child = {}
	}
	workspace: Workspace
	args := [?]string{mode, fmt.tprintf("%d", code)}
	maps := [?]FD_Map{{report[1], 3}, {gate[0], 4}}
	capture, allocated := new(Child_Streams)
	if !testing.expect_value(t, allocated, nil) do return
	defer free(capture)
	// lifetime: cancellation uses the capture only while run_child is active.
	if want == .Cancelled do workspace.authority = {data = capture, cancelled = cancel_after_exit}
	timeout := 2 * time.Second if want == .Timeout else 5 * time.Second
	start := time.tick_now()
	primary, cleanup := custody_run_shell(&workspace, cwd, DESCENDANT_SCRIPT, args[:], maps[:], timeout, capture)
	testing.expect_value(t, primary, want)
	testing.expect_value(t, cleanup, dd.Error.None)
	testing.expect_value(t, capture.code, -1 if mode == "running" else code)
	testing.expect_value(t, real_child.observed, mode != "running")
	if want != .None do testing.expect(t, time.tick_since(start) < timeout + 6 * time.Second)
	expect_child_reaped(t)
	if real_child.pid > 1 {
		gone := posix.kill(-real_child.pid, .NONE)
		why := posix.errno()
		testing.expect(t, gone != .OK && why == .ESRCH)
	}
	testing.expect_value(t, string(capture.out[:capture.nout]), "head-outtail-out" if mode == "trailing" else "head-out")
	testing.expect_value(t, string(capture.err[:capture.nerr]), "head-errtail-err" if mode == "trailing" else "head-err")
	testing.expect_value(t, close_end(&report[1]), dd.Error.None)
	// R precedes the leader's handshake. F is written only by natural release.
	// EOF with R alone proves the blocked descendant's lifetime pipe closed.
	data: [3]u8
	size := 0
	for size < len(data) {
		n := posix.read(report[0], raw_data(data[size:]), uint(len(data) - size))
		if n < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, n >= 0) do break
		if n == 0 do break
		size += n
	}
	testing.expect_value(t, string(data[:size]), "RF" if mode == "trailing" else "R")
}

@(test)
child_custody_drains_trailing_bytes_after_observed_exit :: proc(t: ^testing.T) {
	check_descendant(t, "trailing", 19, .None)
}

@(test)
child_custody_terminates_descendants_even_after_both_eofs :: proc(t: ^testing.T) {
	check_descendant(t, "closed", 0, .None)
	check_descendant(t, "closed", 19, .None)
}

@(test)
child_custody_aborts_with_an_exited_leader_and_a_blocked_writer :: proc(t: ^testing.T) {
	check_descendant(t, "open", 0, .Timeout)
	check_descendant(t, "open", 7, .Cancelled)
	check_descendant(t, "running", 19, .Timeout)
}

@(private = "file")
cancel_before_spawn :: proc(_: rawptr) -> bool {return true}

@(test)
child_custody_preserves_stream_bounds_and_pre_cancel :: proc(t: ^testing.T) {
	cwd := posix.open("/", {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, cwd >= 0) do return
	defer testing.expect_value(t, close_fd(cwd), dd.Error.None)
	child_test_hooks = {observe = track_child_exit, reap = track_child_reap}
	defer child_test_hooks = {}
	capture, allocated := new(Child_Streams)
	if !testing.expect_value(t, allocated, nil) do return
	defer free(capture)
	workspace := Workspace{authority = {cancelled = cancel_before_spawn}}
	real_child = {}
	primary, cleanup := custody_run_shell(&workspace, cwd, "exit 99", nil, nil, 5 * time.Second, capture)
	testing.expect_value(t, primary, dd.Error.Cancelled)
	testing.expect_value(t, cleanup, dd.Error.None)
	testing.expect_value(t, real_child.pid, posix.pid_t(0))
	testing.expect_value(t, capture.code, i32(-1))

	for stream in ([?]string{"out", "err"}) {
		for overflow in ([?]bool{false, true}) {
			real_child = {}
			count := CHILD_OUTPUT_MAX + (1 if overflow else 0)
			gate := Pipe{-1, -1}
			defer testing.expect_value(t, close_pipe(&gate), dd.Error.None)
			if !testing.expect_value(t, make_pipe(&gate, false), dd.Error.None) do return
			args := [?]string{stream, fmt.tprintf("%d", count), "overflow" if overflow else "exact"}
			maps := [?]FD_Map{{gate[0], 4}}
			// On overflow keep the leader running until abort so the fixture
			// cannot race from unobserved running to a zombie before SIGKILL.
			script := `
if [ "$1" = err ]; then exec 1>&2; fi
if [ "$3" = exact ]; then exec /usr/bin/head -c "$2" /dev/zero; fi
/usr/bin/head -c "$2" /dev/zero
IFS= read -r -t 8 ignored <&4
`
			primary, cleanup = custody_run_shell(nil, cwd, script, args[:], maps[:], 5 * time.Second, capture)
			testing.expect_value(t, primary, dd.Error.Bounds if overflow else dd.Error.None)
			testing.expect_value(t, cleanup, dd.Error.None)
			testing.expect_value(t, capture.code, i32(-1) if overflow else i32(0))
			got := capture.out[:capture.nout] if stream == "out" else capture.err[:capture.nerr]
			other := capture.nerr if stream == "out" else capture.nout
			testing.expect_value(t, other, 0)
			if overflow {
				// read_capture rejects the whole last chunk when it cannot fit.
				testing.expect(t, len(got) > CHILD_OUTPUT_MAX - 4096 && len(got) <= CHILD_OUTPUT_MAX)
			} else {
				testing.expect_value(t, len(got), CHILD_OUTPUT_MAX)
			}
			exact := true
			for byte in got do exact = exact && byte == 0
			testing.expect(t, exact)
			expect_child_reaped(t)
		}
	}
}
