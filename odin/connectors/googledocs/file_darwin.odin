#+build darwin
package connector_googledocs

import "core:strings"
import "core:sys/posix"

@(private)
Target :: enum u8 {
	Other,
	Absent,
	Regular,
}

// The whole input file, owned by the caller (delete). It must be a regular file
// of at most limit bytes; a link or a pipe is refused without blocking. It is in
// memory once: the buffer has the size of the file.
@(private)
read_input :: proc(path: string, limit: u64, allocator := context.allocator) -> (data: []u8, st: Status) {
	name, nerr := strings.clone_to_cstring(path, allocator)
	if nerr != nil {return nil, .Memory}
	fd := posix.open(name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	delete(name, allocator)
	if fd < 0 {return nil, .Invalid_Argument}
	defer posix.close(fd)
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || !posix.S_ISREG(info.st_mode) || info.st_size < 0 {return nil, .Invalid_Argument}
	if u64(info.st_size) > limit {return nil, .Input_Too_Large}
	buffer, berr := make([]u8, int(info.st_size), allocator)
	if berr != nil {return nil, .Memory}
	published := false
	defer if !published {delete(buffer, allocator)}
	n := 0
	for n < len(buffer) {
		room := len(buffer) - n
		got := posix.read(fd, raw_data(buffer[n:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 {return nil, .Invalid_Argument}
		if got == 0 {break}
		n += int(got)
	}
	// One more byte shows that the file grew.
	if n == len(buffer) {
		extra: [1]u8
		for {
			got := posix.read(fd, raw_data(extra[:]), 1)
			if got < 0 && posix.errno() == .EINTR {continue}
			if got < 0 {return nil, .Invalid_Argument}
			if got > 0 {return nil, u64(n) >= limit ? .Input_Too_Large : .Invalid_Argument}
			break
		}
		published = true
		return buffer, .Ok
	}
	// The file got shorter: copy, so that the caller can delete what it gets.
	exact, eerr := make([]u8, n, allocator)
	if eerr != nil {return nil, .Memory}
	copy(exact, buffer[:n])
	return exact, .Ok
}

// What is at path, without following a final link.
@(private)
target_state :: proc(path: string) -> Target {
	name, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return .Other}
	info: posix.stat_t
	if posix.lstat(name, &info) != .OK {
		return posix.errno() == .ENOENT ? .Absent : .Other
	}
	return posix.S_ISREG(info.st_mode) ? .Regular : .Other
}
