#+test
#+build darwin
package deliverylocal

import "core:sys/posix"
import "core:testing"
import "core:time"
import dd ".."

@(private = "file")
SCRIPT_PID :: posix.pid_t(61001)

@(private = "file")
Child_Syscall :: enum {Observe, Kill, Reap, Pause}

@(private = "file")
Child_Step :: struct {
	call: Child_Syscall,
	target: posix.pid_t,
	signal: posix.Signal,
	pid: posix.pid_t,
	status: i32,
	why: posix.Errno,
	delay: time.Duration,
}

@(private = "file", thread_local)
child_script: struct {
	t: ^testing.T,
	steps: []Child_Step,
	next: int,
	elapsed: time.Duration,
}

@(private = "file")
child_step :: proc(call: Child_Syscall, target: posix.pid_t = 0, signal: posix.Signal = .NONE) -> Child_Step {
	if !testing.expect(child_script.t, child_script.next < len(child_script.steps)) {
		return {why = .EINVAL, pid = -1}
	}
	s := child_script.steps[child_script.next]
	child_script.next += 1
	testing.expect_value(child_script.t, call, s.call)
	testing.expect_value(child_script.t, target, s.target)
	testing.expect_value(child_script.t, signal, s.signal)
	return s
}

@(private = "file")
script_observe :: proc(pid: posix.pid_t) -> (posix.pid_t, posix.Errno) {
	s := child_step(.Observe, pid)
	return s.pid, s.why
}

@(private = "file")
script_reap :: proc(pid: posix.pid_t) -> (posix.pid_t, i32, posix.Errno) {
	s := child_step(.Reap, pid)
	return s.pid, s.status, s.why
}

@(private = "file")
script_signal :: proc(pid: posix.pid_t, signal: posix.Signal) -> posix.Errno {
	s := child_step(.Kill, pid, signal)
	child_script.elapsed += s.delay
	return s.why
}

@(private = "file")
script_tick :: proc() -> time.Tick {return time.tick_add({}, child_script.elapsed)}

@(private = "file")
script_sleep :: proc(delay: time.Duration) {
	s := child_step(.Pause)
	testing.expect_value(child_script.t, delay, s.delay)
	child_script.elapsed += delay
}

@(private = "file")
check_child_order :: proc(t: ^testing.T, steps: []Child_Step, descriptors: [2]posix.FD, timeout: time.Duration,
                         primary, cleanup: dd.Error, code: i32, first: dd.Error = .None, pid: posix.pid_t = SCRIPT_PID,
                         close_hook: proc(^posix.FD) -> dd.Error = nil) {
	// lifetime: the synchronous drain consumes borrowed steps on this thread.
	child_script = {t = t, steps = steps}
	child_test_hooks = {
		observe = script_observe, signal = script_signal, reap = script_reap, tick = script_tick,
		sleep = script_sleep, close_reader = close_hook,
	}
	defer {
		child_test_hooks = {}
		child_script = {}
	}
	capture, allocated := new(Child_Streams)
	if !testing.expect_value(t, allocated, nil) do return
	defer free(capture)
	capture.code = -1
	readers := descriptors
	got_primary, got_cleanup := drain_child(nil, pid, timeout, &readers, capture, first)
	testing.expect_value(t, got_primary, primary)
	testing.expect_value(t, got_cleanup, cleanup)
	testing.expect_value(t, capture.code, code)
	testing.expect_value(t, readers, [2]posix.FD{-1, -1})
	testing.expect_value(t, child_script.next, len(steps))
}

@(private = "file")
script_eof_after_byte :: proc(t: ^testing.T) -> (posix.FD, bool) {
	pipe := Pipe{-1, -1}
	if !testing.expect_value(t, make_pipe(&pipe, true), dd.Error.None) ||
	   !testing.expect_value(t, write_all(pipe[1], {42}), dd.Error.None) ||
	   !testing.expect_value(t, close_end(&pipe[1]), dd.Error.None) {
		_ = close_pipe(&pipe)
		return -1, false
	}
	return pipe[0], true
}

@(test)
child_custody_retains_only_owned_terminal_evidence :: proc(t: ^testing.T) {
	for later in ([?]posix.Errno{.NONE, .EINTR, .ECHILD}) {
		fd, ready := script_eof_after_byte(t)
		if !ready do return
		steps := [?]Child_Step{
			{call = .Observe, target = SCRIPT_PID, pid = SCRIPT_PID},
			{call = .Observe, target = SCRIPT_PID, why = later},
			{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL, why = .EPERM},
			{call = .Reap, target = SCRIPT_PID, pid = -1, why = .EINTR},
			{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID, status = 19 << 8},
			{call = .Kill, target = -SCRIPT_PID, why = .ESRCH},
		}
		if later == .ECHILD {
			lost := [?]Child_Step{steps[0], steps[1], steps[4]}
			check_child_order(t, lost[:], {fd, -1}, time.Second, .Recovery_Required, .Recovery_Required, 19)
		} else {
			check_child_order(t, steps[:], {fd, -1}, time.Second, .None, .None, 19)
		}
	}
	for observe in ([?]Child_Step{
		{call = .Observe, target = SCRIPT_PID, why = .ECHILD},
		{call = .Observe, target = SCRIPT_PID, pid = SCRIPT_PID + 1},
	}) {
		steps := [?]Child_Step{observe, {call = .Reap, target = SCRIPT_PID, pid = -1, why = .ECHILD}}
		check_child_order(t, steps[:], {-1, -1}, 0, .Recovery_Required, .Recovery_Required, -1)
	}
	steps := [?]Child_Step{
		{call = .Observe, target = SCRIPT_PID, pid = SCRIPT_PID, why = .EINTR},
		{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL, why = .EPERM},
		{call = .Kill, target = SCRIPT_PID, signal = .SIGKILL},
		{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID, status = 9},
		{call = .Kill, target = -SCRIPT_PID, why = .ESRCH},
	}
	check_child_order(t, steps[:], {-1, -1}, 0, .Timeout, .Recovery_Required, -1)
}

@(test)
child_custody_requires_exact_terminal_reap :: proc(t: ^testing.T) {
	for reap in ([?]Child_Step{
		{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID + 1},
		{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID, status = (19 << 8) | 0x7f},
		{call = .Reap, target = SCRIPT_PID, pid = -1, why = .ECHILD},
	}) {
		steps := [?]Child_Step{
			{call = .Observe, target = SCRIPT_PID, pid = SCRIPT_PID},
			{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL, why = .ESRCH},
			reap,
		}
		check_child_order(t, steps[:], {-1, -1}, 0, .None, .Recovery_Required, -1)
	}
	for pid in ([?]posix.pid_t{-1, 0}) {
		check_child_order(t, nil, {-1, -1}, 0, .Recovery_Required, .Recovery_Required, -1, pid = pid)
	}
	reserved := [?]Child_Step{
		{call = .Observe, target = 1, pid = 1},
		{call = .Reap, target = 1, pid = -1, why = .ECHILD},
	}
	check_child_order(t, reserved[:], {-1, -1}, 0, .None, .Recovery_Required, -1, pid = 1)
}

@(test)
child_custody_probes_every_permitted_kill_after_reap :: proc(t: ^testing.T) {
	for pre_reap in ([?]posix.Errno{.NONE, .ESRCH, .EPERM}) {
		prefix := [?]Child_Step{
			{call = .Observe, target = SCRIPT_PID, pid = SCRIPT_PID},
			{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL, why = pre_reap},
			{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID},
		}
		// A group can disappear, or a new group can reuse the number. Any
		// post-reap presence gets the same signal-zero-only treatment.
		transient := [?]Child_Step{
			prefix[0], prefix[1], prefix[2],
			{call = .Kill, target = -SCRIPT_PID},
			{call = .Pause, delay = 20 * time.Millisecond},
			{call = .Kill, target = -SCRIPT_PID, why = .EPERM},
			{call = .Pause, delay = 20 * time.Millisecond},
			{call = .Kill, target = -SCRIPT_PID, why = .EINTR},
			{call = .Pause, delay = 20 * time.Millisecond},
			{call = .Kill, target = -SCRIPT_PID, why = .ESRCH},
		}
		check_child_order(t, transient[:], {-1, -1}, 0, .None, .None, 0)
		late := [?]Child_Step{prefix[0], prefix[1], prefix[2],
			{call = .Kill, target = -SCRIPT_PID, why = .ESRCH, delay = 5 * time.Second}}
		check_child_order(t, late[:], {-1, -1}, 0, .None, .Recovery_Required, 0)
		for present in ([?]posix.Errno{.NONE, .EPERM, .EINTR}) {
			steps: [3 + 2 * 250]Child_Step
			copy(steps[:], prefix[:])
			for i in 0..<250 {
				steps[3+2*i] = {call = .Kill, target = -SCRIPT_PID, why = present}
				steps[4+2*i] = {call = .Pause, delay = 20 * time.Millisecond}
			}
			// Simulate time spent inside the first syscall. The final sleep
			// must use the 13 ms left in the original five-second budget.
			steps[3].delay = 7 * time.Millisecond
			steps[len(steps)-1].delay = 13 * time.Millisecond
			check_child_order(t, steps[:], {-1, -1}, 0, .None, .Recovery_Required, 0)
		}
	}
}

@(private = "file")
report_closed_reader_error :: proc(fd: ^posix.FD) -> dd.Error {
	if fd^ < 0 do return .None
	_ = close_end(fd)
	return .Recovery_Required
}

@(test)
child_custody_preserves_syscall_and_stream_failures :: proc(t: ^testing.T) {
	steps := [?]Child_Step{
		{call = .Observe, target = SCRIPT_PID, pid = SCRIPT_PID},
		{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL, why = .EINVAL},
		{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID},
		{call = .Kill, target = -SCRIPT_PID, why = .ESRCH},
	}
	check_child_order(t, steps[:], {-1, -1}, 0, .None, .Recovery_Required, 0)
	steps[1].why, steps[3].why = .NONE, .EINVAL
	check_child_order(t, steps[:], {-1, -1}, 0, .None, .Recovery_Required, 0)

	// A real read from a pipe's write end fails while waitid also loses
	// custody. The earlier IO error stays primary and no signal is allowed.
	pipe := Pipe{-1, -1}
	defer testing.expect_value(t, close_pipe(&pipe), dd.Error.None)
	if !testing.expect_value(t, make_pipe(&pipe, true), dd.Error.None) do return
	lost := [?]Child_Step{
		{call = .Observe, target = SCRIPT_PID, why = .ECHILD},
		{call = .Reap, target = SCRIPT_PID, pid = -1, why = .ECHILD},
	}
	writer := pipe[1]
	pipe[1] = -1
	check_child_order(t, lost[:], {writer, -1}, 0, .IO, .Recovery_Required, -1)
	testing.expect(t, posix.fcntl(writer, .GETFD) < 0)

	// A discard read failure is the first cleanup error even when discard
	// exhausts its budget. It cannot replace an existing primary error.
	fault := Pipe{-1, -1}
	defer testing.expect_value(t, close_pipe(&fault), dd.Error.None)
	if !testing.expect_value(t, make_pipe(&fault, true), dd.Error.None) do return
	writer = fault[1]
	fault[1] = -1
	discard := [?]Child_Step{
		{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL},
		{call = .Kill, target = SCRIPT_PID, signal = .SIGKILL},
		{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID, status = 9},
		{call = .Kill, target = -SCRIPT_PID, why = .ESRCH},
	}
	check_child_order(t, discard[:], {writer, -1}, 0, .Bounds, .IO, -1, first = .Bounds)
	testing.expect(t, posix.fcntl(writer, .GETFD) < 0)

	// A close failure at EOF must survive otherwise clean child teardown.
	eof := Pipe{-1, -1}
	defer testing.expect_value(t, close_pipe(&eof), dd.Error.None)
	if !testing.expect_value(t, make_pipe(&eof, true), dd.Error.None) ||
	   !testing.expect_value(t, close_end(&eof[1]), dd.Error.None) {return}
	steps[3].why = .ESRCH
	reader := eof[0]
	eof[0] = -1
	check_child_order(t, steps[:], {reader, -1}, 0, .Recovery_Required, .None, 0, close_hook = report_closed_reader_error)
	testing.expect(t, posix.fcntl(reader, .GETFD) < 0)

	abort := [?]Child_Step{
		{call = .Kill, target = -SCRIPT_PID, signal = .SIGKILL, why = .EPERM},
		{call = .Kill, target = SCRIPT_PID, signal = .SIGKILL, why = .EPERM},
		{call = .Reap, target = SCRIPT_PID, pid = SCRIPT_PID},
		{call = .Kill, target = -SCRIPT_PID, why = .ESRCH},
	}
	check_child_order(t, abort[:], {-1, -1}, 0, .IO, .Recovery_Required, 0, first = .IO)
}
