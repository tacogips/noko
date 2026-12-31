package main

import "core:sys/posix"
import dd "../../desktopdelivery"
import di "../../desktopimage"

@(private = "file")
DARWIN_F_SETNOSIGPIPE :: posix.FCNTL_Cmd(73)
@(private = "file")
DARWIN_F_GETNOSIGPIPE :: posix.FCNTL_Cmd(74)
@(private = "file")
DARWIN_O_ACCMODE :: 3

@(private)
finish_image_output :: proc(
	command: di.Image_Command, decision: di.Image_Command_Decision, output: ^di.Image_Command_Output,
	primary, projection_error: dd.Error,
	$write: proc(posix.FD, []u8) -> (int, posix.Errno), $close: proc "c" (posix.FD) -> posix.result,
) -> di.Image_Command_Exit {
	completion: di.Image_Command_Completion
	output_error := projection_error
	if output_error == .None && decision != .Usage {
		if output == nil || output.size < 0 || output.size > len(output.bytes) {
			output_error = .Invalid
		} else if output.size != 0 {
			output_error = write_and_close_stdout(output.bytes[:output.size], write, close)
			if output_error == .None {
				completion = output.completion
				if decision == .Help && completion == .Incomplete do completion = .Help_Written
			}
		}
	}
	return di.image_command_exit_status(command, decision, completion, primary, .None, output_error)
}

@(private)
stdout_write :: proc(fd: posix.FD, bytes: []u8) -> (int, posix.Errno) {
	n := posix.write(fd, raw_data(bytes), uint(len(bytes)))
	if n < 0 do return int(n), posix.errno()
	return int(n), posix.Errno(0)
}

@(private = "file")
write_and_close_stdout :: proc(
	bytes: []u8, $write: proc(posix.FD, []u8) -> (int, posix.Errno),
	$close: proc "c" (posix.FD) -> posix.result,
) -> dd.Error {
	fd :: posix.FD(posix.STDOUT_FILENO)
	// Use only the inherited stdout slot. In particular, do not open or
	// duplicate anything that could fill a missing slot.
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 do return .IO

	err := dd.Error.IO
	access := flags & DARWIN_O_ACCMODE
	if access == posix.O_WRONLY || access == posix.O_RDWR {
		// Darwin fcntl(2) scopes suppression to this open file description.
		// Restore the inherited setting before closing our descriptor.
		saved := posix.fcntl(fd, DARWIN_F_GETNOSIGPIPE)
		if saved > 0 || (saved == 0 && posix.fcntl(fd, DARWIN_F_SETNOSIGPIPE, i32(1)) == 0) {
			err = write_stdout_bytes(fd, bytes, write)
			if saved == 0 && posix.fcntl(fd, DARWIN_F_SETNOSIGPIPE, i32(0)) != 0 do err = .IO
		}
	}
	// Check close exactly once. Retrying could close a reused descriptor.
	if close(fd) != .OK do err = .IO
	return err
}

@(private = "file")
write_stdout_bytes :: proc(
	fd: posix.FD, bytes: []u8, $write: proc(posix.FD, []u8) -> (int, posix.Errno),
) -> dd.Error {
	// Bound interruptions across the whole payload, including after short writes.
	interrupted := 0
	pending := bytes
	for len(pending) != 0 {
		n, err := write(fd, pending)
		if n < 0 && err == .EINTR {
			interrupted += 1
			if interrupted == 16 do return .IO
			continue
		}
		if err != posix.Errno(0) || n <= 0 || n > len(pending) do return .IO
		pending = pending[n:]
	}
	return .None
}
