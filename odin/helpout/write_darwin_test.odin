#+test
#+build darwin
package helpout

import "core:sys/posix"
import "core:testing"

@(private = "file")
Write_Step :: struct {
	fd: posix.FD,
	suffix: string,
	count: int,
	err: posix.Errno,
}

@(private = "file")
Write_Script :: struct {
	t: ^testing.T,
	steps: []Write_Step,
	protected: bool,
	protections, writes: int,
}

@(private = "file")
script_protect :: proc(user: rawptr) -> bool {
	script := cast(^Write_Script)user
	script.protections += 1
	testing.expect_value(script.t, script.writes, 0)
	return script.protected
}

@(private = "file")
script_write :: proc(user: rawptr, fd: posix.FD, remaining: string) -> (int, posix.Errno) {
	script := cast(^Write_Script)user
	index := script.writes
	script.writes += 1
	testing.expect_value(script.t, script.protections, 1)
	testing.expect(script.t, script.protected)
	testing.expectf(script.t, index < len(script.steps), "unexpected write to fd %d of %q", fd, remaining)
	if index >= len(script.steps) {return -1, .EIO}
	step := script.steps[index]
	testing.expect_value(script.t, fd, step.fd)
	testing.expect_value(script.t, remaining, step.suffix)
	return step.count, step.err
}

@(private = "file")
check_script :: proc(t: ^testing.T, steps: []Write_Step, expected: int, protected := true) {
	script := Write_Script{t = t, steps = steps, protected = protected}
	// The callbacks borrow script and its steps only through this call.
	rc := write_help_with("help\n", "failed\n", &script, script_protect, script_write)
	testing.expect_value(t, rc, expected)
	testing.expect_value(t, script.protections, 1)
	testing.expect_value(t, script.writes, len(steps))
}

@(test)
help_split_writes_retry_only_the_interrupted_suffix :: proc(t: ^testing.T) {
	check_script(t, {
		{1, "help\n", 2, .NONE},
		{1, "lp\n", -1, .EINTR},
		{1, "lp\n", 2, .NONE},
		{1, "\n", 1, .NONE},
	}, 0)
}

@(test)
help_zero_overcount_and_nonblocking_failure_report_without_retry :: proc(t: ^testing.T) {
	check_script(t, {
		{1, "help\n", 0, .NONE},
		{2, "failed\n", 7, .NONE},
	}, 1)
	check_script(t, {
		{1, "help\n", 4, .NONE},
		{1, "\n", 2, .NONE},
		{2, "failed\n", 7, .NONE},
	}, 1)
	check_script(t, {
		{1, "help\n", -1, .EAGAIN},
		{2, "failed\n", 7, .NONE},
	}, 1)
}

@(test)
help_partial_epipe_only_writes_the_diagnostic_after_the_failure :: proc(t: ^testing.T) {
	check_script(t, {
		{1, "help\n", 2, .NONE},
		{1, "lp\n", -1, .EPIPE},
		{2, "failed\n", 3, .NONE},
		{2, "led\n", -1, .EINTR},
		{2, "led\n", 4, .NONE},
	}, 1)
}

@(test)
help_failed_protection_leaves_both_descriptors_untouched :: proc(t: ^testing.T) {
	check_script(t, nil, 1, false)
}

@(test)
help_failed_diagnostic_preserves_failure_without_restarting :: proc(t: ^testing.T) {
	check_script(t, {
		{1, "help\n", -1, .EBADF},
		{2, "failed\n", 2, .NONE},
		{2, "iled\n", -1, .EPIPE},
	}, 1)
}
