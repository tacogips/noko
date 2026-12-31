#+test

package main

import "core:sys/posix"
import "core:testing"
import di "../../desktopimage"

Output_Test_Fault :: enum {
	None, Short_And_Interrupted, Zero, Write_Error, Close_Error, Wrong_Completion, Nil_Output, Oversize,
}

// State belongs to the isolated test child, which exits after one case.
@(private = "file")
output_fault: Output_Test_Fault
@(private = "file")
write_calls, close_calls: int

@(test)
image_stdout_retries_short_writes_and_eintr :: proc(t: ^testing.T) {
	check_entry_child(t, {fault = .Short_And_Interrupted}, .Success, TEST_HELP)
}

@(test)
image_stdout_write_or_close_fault_vetoes_help :: proc(t: ^testing.T) {
	check_entry_child(t, {fault = .Zero}, .Failure, TEST_HELP[:7])
	check_entry_child(t, {fault = .Write_Error}, .Failure, TEST_HELP[:7])
	check_entry_child(t, {fault = .Close_Error}, .Failure, TEST_HELP)
}

@(test)
image_stdout_requires_matching_completion_and_bounded_output :: proc(t: ^testing.T) {
	check_entry_child(t, {fault = .Wrong_Completion}, .Failure, TEST_HELP)
	check_entry_child(t, {fault = .Nil_Output, stdout_open = true}, .Failure, "")
	check_entry_child(t, {fault = .Oversize, stdout_open = true}, .Failure, "")
}

@(private)
run_output_fault :: proc(fault: Output_Test_Fault) -> di.Image_Command_Exit {
	output_fault = fault
	command, valid := di.parse_image_command({"--help"})
	if !valid do posix._exit(91)
	decision := di.decide_image_command(command, false)
	output, err := di.project_image_command_output(command, decision)
	if err != .None do posix._exit(92)

	projected := &output
	#partial switch fault {
	case .Wrong_Completion: output.completion = .Candidate_Closed
	case .Nil_Output: projected = nil
	case .Oversize: output.size = len(output.bytes) + 1
	}
	exit := finish_image_output(command, decision, projected, .None, err, test_stdout_write, test_stdout_close)
	expected_writes, expected_closes := 1, 1
	#partial switch fault {
	case .Short_And_Interrupted: expected_writes = 3
	case .Zero, .Write_Error: expected_writes = 2
	case .Nil_Output, .Oversize: expected_writes, expected_closes = 0, 0
	}
	if write_calls != expected_writes || close_calls != expected_closes do posix._exit(93)
	return exit
}

@(private = "file")
test_stdout_write :: proc(fd: posix.FD, bytes: []u8) -> (int, posix.Errno) {
	write_calls += 1
	if fd != 1 do posix._exit(94)
	#partial switch output_fault {
	case .Short_And_Interrupted, .Zero, .Write_Error:
		switch write_calls {
		case 1:
			if string(bytes) != TEST_HELP do posix._exit(95)
			return stdout_write(fd, bytes[:7])
		case 2:
			if string(bytes) != TEST_HELP[7:] do posix._exit(96)
			#partial switch output_fault {
			case .Short_And_Interrupted: return -1, .EINTR
			case .Zero: return 0, posix.Errno(0)
			case .Write_Error: return -1, .EIO
			}
		case 3:
			if string(bytes) != TEST_HELP[7:] do posix._exit(97)
		}
	}
	return stdout_write(fd, bytes)
}

@(private = "file")
test_stdout_close :: proc "c" (fd: posix.FD) -> posix.result {
	close_calls += 1
	if fd != 1 do posix._exit(98)
	closed := posix.close(fd)
	if closed != .OK do posix._exit(99)
	return posix.result(-1) if output_fault == .Close_Error else closed
}
