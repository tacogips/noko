package helpout

import "core:sys/posix"

// Use only when the command exits immediately afterwards. Both strings
// include their final LF and are borrowed only for this call.
write_help :: proc(usage: string, diagnostic := "noko: error: writing the result failed\n") -> int {
	return write_help_with(usage, diagnostic, nil, ignore_sigpipe, write_once)
}

@(private)
write_help_with :: proc(
	usage, diagnostic: string,
	user: rawptr,
	protect: proc(user: rawptr) -> bool,
	write: proc(user: rawptr, fd: posix.FD, remaining: string) -> (int, posix.Errno),
) -> int {
	if !protect(user) {return 1}
	if transfer(user, 1, usage, write) {return 0}
	_ = transfer(user, 2, diagnostic, write)
	return 1
}

@(private)
transfer :: proc(
	user: rawptr,
	fd: posix.FD,
	bytes: string,
	write: proc(user: rawptr, fd: posix.FD, remaining: string) -> (int, posix.Errno),
) -> bool {
	remaining := bytes
	for len(remaining) > 0 {
		count, err := write(user, fd, remaining)
		if count == -1 && err == .EINTR {continue}
		if count <= 0 || count > len(remaining) {return false}
		remaining = remaining[count:]
	}
	return true
}

@(private)
ignore_sigpipe :: proc(_: rawptr) -> bool {
	action := posix.sigaction_t{sa_handler = cast(proc "c" (posix.Signal))posix.SIG_IGN}
	return posix.sigaction(.SIGPIPE, &action, nil) == .OK
}

@(private)
write_once :: proc(_: rawptr, fd: posix.FD, remaining: string) -> (int, posix.Errno) {
	count := int(posix.write(fd, raw_data(remaining), uint(len(remaining))))
	if count < 0 {return count, posix.get_errno()}
	return count, .NONE
}
