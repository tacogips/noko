#+build darwin
package gitstep_local

// Files are reached component by component through directory descriptors that
// follow no symbolic link.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import gs ".."

@(private)
F_GETPATH :: 50

@(private)
Seen_File :: struct {
	dev, ino, size:  u64,
	mode, links:     u32,
	mtime_s, mtime_ns, ctime_s, ctime_ns: i64,
}

@(private)
Look :: enum u8 {Found, Missing, Refused}

// The kernel's spelling of an open object equals want byte for byte.
@(private)
spelled :: proc(fd: posix.FD, want: string) -> bool {
	path: [1024]u8
	if posix.fcntl(fd, transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	return n < len(path) && string(path[:n]) == want
}

// Copies s with a final NUL into buf.
@(private)
c_name :: proc(buf: []u8, s: string) -> (cstring, bool) {
	if len(s) >= len(buf) || strings.index_byte(s, 0) >= 0 {return nil, false}
	copy(buf, s)
	buf[len(s)] = 0
	return cstring(raw_data(buf)), true
}

// The descriptor of an absolute directory. The caller closes it.
@(private)
open_dir :: proc(path: string) -> (posix.FD, bool) {
	if len(path) == 0 || path[0] != '/' {return -1, false}
	fd := posix.open("/", {.DIRECTORY, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, false}
	rest := path[1:]
	for len(rest) > 0 {
		at := strings.index_byte(rest, '/')
		part := rest if at < 0 else rest[:at]
		rest = "" if at < 0 else rest[at + 1:]
		name: [1024]u8
		cname, ok := c_name(name[:], part)
		next := posix.FD(-1)
		if ok {next = posix.openat(fd, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})}
		posix.close(fd)
		if next < 0 {return -1, false}
		fd = next
	}
	return fd, true
}

@(private)
seen_of :: proc(st: posix.stat_t) -> Seen_File {
	return {
		dev = u64(u32(st.st_dev)), ino = u64(st.st_ino), size = u64(max(st.st_size, 0)),
		mode = u32(transmute(posix._mode_t)st.st_mode), links = u32(st.st_nlink),
		mtime_s = i64(st.st_mtim.tv_sec), mtime_ns = i64(st.st_mtim.tv_nsec),
		ctime_s = i64(st.st_ctim.tv_sec), ctime_ns = i64(st.st_ctim.tv_nsec),
	}
}

@(private)
MODE_TYPE :: 0o170000
@(private)
MODE_REGULAR :: 0o100000
@(private)
MODE_DIRECTORY :: 0o040000

// One listed file below the repository: a regular file with one link, at most
// MAX_FILE_BYTES, whose stored name is the spelling given. Missing also covers a
// missing parent directory.
@(private)
look :: proc(repo, path: string) -> (Seen_File, Look) {
	root, opened := open_dir(repo)
	if !opened {return {}, .Refused}
	dir := root
	defer posix.close(dir)
	rest := path
	for {
		at := strings.index_byte(rest, '/')
		part := rest if at < 0 else rest[:at]
		name: [1024]u8
		cname, ok := c_name(name[:], part)
		if !ok {return {}, .Refused}
		st: posix.stat_t
		if posix.fstatat(dir, cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			return {}, .Missing if posix.errno() == .ENOENT else .Refused
		}
		if at < 0 {
			mode := u32(transmute(posix._mode_t)st.st_mode)
			if mode & MODE_TYPE != MODE_REGULAR || st.st_nlink != 1 || st.st_size > gs.MAX_FILE_BYTES {
				return {}, .Refused
			}
			fd := posix.openat(dir, cname, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if fd < 0 {return {}, .Refused}
			defer posix.close(fd)
			want: [2100]u8
			n := copy(want[:], repo)
			n += copy(want[n:], "/")
			if len(path) > len(want) - n {return {}, .Refused}
			n += copy(want[n:], path)
			if !spelled(fd, string(want[:n])) {return {}, .Refused}
			return seen_of(st), .Found
		}
		next := posix.openat(dir, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if next < 0 {return {}, .Refused}
		posix.close(dir)
		dir = next
		rest = rest[at + 1:]
	}
}

// Whether anything has the name, without following a final link.
@(private)
exists :: proc(path: string) -> bool {
	buf: [2100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return true}
	st: posix.stat_t
	if posix.lstat(cpath, &st) == .OK {return true}
	return posix.errno() != .ENOENT
}

// A regular file of at most limit bytes, not reached through a final link. The
// bytes belong to `a`.
@(private)
read_bounded :: proc(path: string, limit: int, a: mem.Allocator) -> (data: []u8, found: Look) {
	buf: [2100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return nil, .Refused}
	fd := posix.open(cpath, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, .Missing if posix.errno() == .ENOENT else .Refused}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return nil, .Refused}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode & MODE_TYPE != MODE_REGULAR || st.st_size < 0 || i64(st.st_size) > i64(limit) {return nil, .Refused}
	// One spare byte shows a file that grew while it was read.
	out, err := make([]u8, int(st.st_size) + 1, a)
	if err != nil {return nil, .Refused}
	n := 0
	for n < len(out) {
		left := len(out) - n
		got := posix.read(fd, raw_data(out[n:]), uint(left))
		if got == 0 {break}
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return nil, .Refused
		}
		n += int(got)
	}
	if n > int(st.st_size) {return nil, .Refused}
	return out[:n], .Found
}

@(private)
write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.write(fd, raw_data(data[done:]), uint(left))
		if n < 0 {
			if posix.errno() == .EINTR {continue}
			return false
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
remove_file :: proc(path: string) {
	buf: [2100]u8
	if cpath, ok := c_name(buf[:], path); ok {posix.unlink(cpath)}
}

// A new private file with the given bytes. A file of the same name left by the
// same token is removed first; the exclusive create then refuses any other.
@(private)
write_private :: proc(path: string, data: []u8) -> bool {
	remove_file(path)
	buf: [2100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return false}
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	good := write_all(fd, data)
	if posix.close(fd) != .OK {good = false}
	if !good {remove_file(path)}
	return good
}

// Copies the index into a new private file. A missing index counts as an empty
// one, which git spells as a missing file.
@(private)
copy_index :: proc(from, to: string) -> bool {
	remove_file(to)
	source_buf, target_buf: [2100]u8
	source_path, ok1 := c_name(source_buf[:], from)
	target_path, ok2 := c_name(target_buf[:], to)
	if !ok1 || !ok2 {return false}
	source := posix.open(source_path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if source < 0 {return posix.errno() == .ENOENT}
	defer posix.close(source)
	target := posix.open(target_path, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if target < 0 {return false}
	good := true
	chunk: [32768]u8
	for good {
		got := posix.read(source, raw_data(chunk[:]), len(chunk))
		if got == 0 {break}
		if got < 0 {
			good = posix.errno() == .EINTR
			continue
		}
		good = write_all(target, chunk[:got])
	}
	if posix.close(target) != .OK {good = false}
	if !good {remove_file(to)}
	return good
}
