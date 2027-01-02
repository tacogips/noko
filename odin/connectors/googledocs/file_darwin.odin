#+build darwin
package connector_googledocs

import "core:strings"
import "core:sys/posix"
import transport "../transport"

@(private)
Target :: enum u8 {
	Other,
	Absent,
	Regular,
}

// The whole input file, owned by the caller (delete). It must be a regular file
// of at most limit bytes; a link or a pipe is refused without blocking. A file
// that shrank or grew since its size was read is refused. It is in memory once:
// the buffer has the size of the file. source is for tests.
@(private)
read_input :: proc(path: string, limit: u64, allocator := context.allocator, source: transport.Source = {}) -> (data: []u8, st: Status) {
	name, nerr := strings.clone_to_cstring(path, allocator)
	if nerr != nil {return nil, .Memory}
	fd := posix.open(name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	delete(name, allocator)
	if fd < 0 {return nil, .Invalid_Argument}
	buffer: []u8
	info: posix.stat_t
	st = .Invalid_Argument
	if posix.fstat(fd, &info) == .OK && posix.S_ISREG(info.st_mode) && info.st_size >= 0 {
		if u64(info.st_size) > limit {
			st = .Input_Too_Large
		} else if made, berr := make([]u8, int(info.st_size), allocator); berr != nil {
			st = .Memory
		} else {
			buffer = made
			switch transport.read_exact(i32(fd), buffer, source) {
			case .Ok:    st = .Ok
			case .Grown: st = u64(len(buffer)) >= limit ? .Input_Too_Large : .Invalid_Argument
			case .Short, .Failed:
			}
		}
	}
	// A failed close leaves the read in doubt.
	if posix.close(fd) != .OK && st == .Ok {st = .Invalid_Argument}
	if st != .Ok {
		delete(buffer, allocator)
		return nil, st
	}
	return buffer, .Ok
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
