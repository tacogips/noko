#+build darwin
// Reading a file below an allowed folder. The real path is found first, then it
// is opened one component at a time without following any link, so that nothing
// that changes meanwhile leads outside.
package connector_notion

import "core:strings"
import "core:sys/posix"

@(private)
F_GETPATH :: 50

@(private)
MAX_PATH :: 1024

// text with a closing zero byte; false when it has one or is too long.
@(private)
c_path :: proc(text: string, buffer: ^[MAX_PATH + 1]u8) -> (cstring, bool) {
	if len(text) == 0 || len(text) >= MAX_PATH || strings.index_byte(text, 0) >= 0 {return nil, false}
	copy(buffer[:], text)
	buffer[len(text)] = 0
	return cstring(raw_data(buffer[:])), true
}

// Opens at most MAX_DIRS folders; closed again when one cannot be opened.
files_open :: proc(f: ^Files, dirs: []string) -> bool {
	f^ = {}
	if len(dirs) < 1 || len(dirs) > MAX_DIRS {return false}
	for dir in dirs {
		buffer: [MAX_PATH + 1]u8
		name, ok := c_path(dir, &buffer)
		if !ok {
			files_close(f)
			return false
		}
		fd := i32(posix.open(name, {.DIRECTORY, .CLOEXEC}))
		if fd < 0 {
			files_close(f)
			return false
		}
		slot := &f.dirs[f.n]
		slot.fd = fd
		f.n += 1
		if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &slot.path) != 0 {
			files_close(f)
			return false
		}
		n := 0
		for n < len(slot.path) && slot.path[n] != 0 {n += 1}
		slot.n = n
	}
	return true
}

// Safe twice.
files_close :: proc(f: ^Files) {
	for i in 0 ..< f.n {posix.close(posix.FD(f.dirs[i].fd))}
	f^ = {}
}

// The part of real below folder, "" when it is not below it.
@(private)
below :: proc(real, folder: string) -> string {
	if folder == "/" {return real[1:]}
	if len(real) > len(folder) + 1 && strings.has_prefix(real, folder) && real[len(folder)] == '/' {
		return real[len(folder) + 1:]
	}
	return ""
}

// The descriptor of the file named by rest, walked from root without following a
// link; -1 on a failure. root stays open.
@(private)
walk :: proc(root: i32, rest: string) -> i32 {
	current := root
	remaining := rest
	for {
		slash := strings.index_byte(remaining, '/')
		name := slash < 0 ? remaining : remaining[:slash]
		buffer: [MAX_PATH + 1]u8
		text, ok := c_path(name, &buffer)
		next: i32 = -1
		if ok {
			flags: posix.O_Flags = slash < 0 ? {.NOFOLLOW, .CLOEXEC, .NONBLOCK} : {.DIRECTORY, .NOFOLLOW, .CLOEXEC}
			next = i32(posix.openat(posix.FD(current), text, flags))
		}
		if current != root {posix.close(posix.FD(current))}
		if next < 0 || slash < 0 {return next}
		current = next
		remaining = remaining[slash + 1:]
	}
}

// The file at path, with before and after spare bytes around it. The result is
// owned; the file is data[before:len(data) - after]. It is a regular file of 1
// to MAX_FILE bytes below an allowed folder.
files_read :: proc(f: ^Files, path: string, before, after: int) -> (data: []u8, st: Status) {
	buffer: [MAX_PATH + 1]u8
	name, ok := c_path(path, &buffer)
	if !ok || before < 0 || after < 0 {return nil, .File_Refused}
	resolved: [MAX_PATH + 1]u8
	if posix.realpath(name, raw_data(resolved[:])) == nil {return nil, .File_Refused}
	real := string(cstring(raw_data(resolved[:])))
	fd: i32 = -1
	when MUTANT == "folder_open" {
		// Starts at the folder of the file itself, whatever was allowed.
		cut := strings.last_index_byte(real, '/')
		parent_buffer: [MAX_PATH + 1]u8
		parent, parent_ok := c_path(cut == 0 ? "/" : real[:cut], &parent_buffer)
		if parent_ok {
			root := i32(posix.open(parent, {.DIRECTORY, .CLOEXEC}))
			if root >= 0 {
				fd = walk(root, real[cut + 1:])
				posix.close(posix.FD(root))
			}
		}
	} else {
		for i in 0 ..< f.n {
			folder := string(f.dirs[i].path[:f.dirs[i].n])
			rest := below(real, folder)
			if rest == "" {continue}
			fd = walk(f.dirs[i].fd, rest)
			break
		}
	}
	if fd < 0 {return nil, .File_Refused}
	defer posix.close(posix.FD(fd))
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK || !posix.S_ISREG(info.st_mode) {return nil, .File_Refused}
	if info.st_size < 1 || i64(info.st_size) > MAX_FILE {return nil, .File_Refused}
	size := int(info.st_size)
	if before > max(int) - size || after > max(int) - size - before {return nil, .Memory}
	buf, err := make([]u8, before + size + after)
	if err != nil {return nil, .Memory}
	published := false
	defer if !published {delete(buf)}
	got_total := 0
	// One byte of room more than the size shows a file that grew.
	for got_total <= size {
		spare: [1]u8
		target := got_total < size ? buf[before + got_total:before + size] : spare[:]
		got := posix.read(posix.FD(fd), raw_data(target), uint(len(target)))
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return nil, .File_Refused
		}
		if got == 0 {break}
		got_total += int(got)
	}
	if got_total != size {return nil, .File_Refused}
	published = true
	return buf, .Ok
}
