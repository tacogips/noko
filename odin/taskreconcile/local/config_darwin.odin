#+build darwin
// Package reconcilestore reads and repairs the one configured runtime database.
// Nothing here creates a config file, a database or a directory.
package reconcilestore

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import tr ".."
import ev "../../eventvalidationcli"

foreign import local_libc "system:c"

@(default_calling_convention = "c")
foreign local_libc {
	@(private, link_name = "__error")
	local_errno :: proc() -> ^i32 ---
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
CONFIG_LIMIT :: 1024 * 1024
@(private)
TYPE_MASK :: u32(0o170000)
@(private)
TYPE_REGULAR :: u32(0o100000)
@(private)
TYPE_DIRECTORY :: u32(0o040000)
@(private)
DEFAULT_DATABASE :: "/.noko/nokoapp/sessions/runtime-message-log.sqlite"

@(private)
Lookup :: enum u8 {
	Found,
	Absent,
	Refused,
}

@(private)
mode_of :: proc(st: ^posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

// A directory descriptor reached from "/" without following any link.
@(private)
open_directory :: proc(path: string) -> (fd: i32, status: Lookup) {
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if current < 0 {return -1, .Refused}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {continue}
		name: [256]u8
		if part == ".." || len(part) > 255 {
			posix.close(posix.FD(current))
			return -1, .Refused
		}
		copy(name[:255], part)
		next := i32(posix.openat(posix.FD(current), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		failure := local_errno()^
		posix.close(posix.FD(current))
		if next < 0 {return -1, .Absent if failure == ENOENT else .Refused}
		current = next
	}
	return current, .Found
}

// One private, owned, singly linked regular file of at most CONFIG_LIMIT bytes.
@(private)
read_config_bytes :: proc(directory: string, allocator: mem.Allocator) -> (data: []u8, status: Lookup) {
	dir := open_directory(directory) or_return
	defer posix.close(posix.FD(dir))
	named: posix.stat_t
	if posix.fstatat(posix.FD(dir), "config.toml", &named, {.SYMLINK_NOFOLLOW}) != .OK {
		return nil, .Absent if local_errno()^ == ENOENT else .Refused
	}
	if mode_of(&named) & TYPE_MASK != TYPE_REGULAR {return nil, .Refused}
	fd := i32(posix.openat(posix.FD(dir), "config.toml", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return nil, .Refused}
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return nil, .Refused}
	mode := mode_of(&st)
	if mode & TYPE_MASK != TYPE_REGULAR || mode & 0o7777 & ~u32(0o600) != 0 {return nil, .Refused}
	if u32(st.st_uid) != u32(posix.geteuid()) || u64(st.st_nlink) != 1 {return nil, .Refused}
	if st.st_size < 0 || st.st_size > CONFIG_LIMIT {return nil, .Refused}
	// One byte more than the file, so that a file that grows meanwhile is seen
	// and refused.
	size := int(st.st_size)
	buffer, err := make([]u8, size + 1, allocator)
	if err != nil {return nil, .Refused}
	done := 0
	for done < len(buffer) {
		// Subtract as int first. A uint conversion around len would retype len itself.
		remaining := len(buffer) - done
		n := posix.read(posix.FD(fd), raw_data(buffer[done:]), c.size_t(remaining))
		if n < 0 {
			if local_errno()^ == EINTR {continue}
			return nil, .Refused
		}
		if n == 0 {break}
		done += int(n)
	}
	if done > size {return nil, .Refused}
	return buffer[:done], .Found
}

// The one message that is not allocated.
RESOLVE_NO_MEMORY :: "invalid configuration: out of memory"

// The database selected by the runtime configuration. A nonempty message is an
// admission failure and there is never a fallback. Exactly one of the results
// is set. It is an exact allocation of allocator that the caller releases,
// except RESOLVE_NO_MEMORY, which is constant. Everything else the call
// allocates is released before it returns.
resolve_database :: proc(home, xdg: string, allocator := context.allocator) -> (database: string, message: string) {
	return resolve_through(home, xdg, allocator, Resolve_IO{nil, config_read, directory_probe})
}

// The two places the resolver touches the file system.
@(private)
Resolve_IO :: struct {
	data:         rawptr,
	read_config:  proc(data: rawptr, directory: string, allocator: mem.Allocator) -> (text: []u8, status: Lookup),
	is_directory: proc(data: rawptr, path: cstring) -> bool,
}

@(private)
config_read :: proc(_: rawptr, directory: string, allocator: mem.Allocator) -> (text: []u8, status: Lookup) {
	return read_config_bytes(directory, allocator)
}

@(private)
directory_probe :: proc(_: rawptr, path: cstring) -> bool {
	st: posix.stat_t
	return posix.lstat(path, &st) == .OK && mode_of(&st) & TYPE_MASK == TYPE_DIRECTORY
}

@(private)
resolve_through :: proc(home, xdg: string, allocator: mem.Allocator, io: Resolve_IO) -> (database: string, message: string) {
	scratch := Scratch{backing = allocator}
	defer scratch_release(&scratch)
	// The configuration parser also allocates in the context allocators.
	private := scratch_allocator(&scratch)
	context.allocator = private
	context.temp_allocator = private
	path, invalid := select_database(home, xdg, private, io)
	if scratch.refused || invalid == RESOLVE_NO_MEMORY {return "", RESOLVE_NO_MEMORY}
	owned, err := strings.clone(path if invalid == "" else invalid, allocator)
	if err != nil {return "", RESOLVE_NO_MEMORY}
	if invalid != "" {return "", owned}
	return owned, ""
}

// Both results borrow allocator, the input or constant text. A refused path is
// never used: nothing is read or probed after it.
@(private)
select_database :: proc(home, xdg: string, allocator: mem.Allocator, io: Resolve_IO) -> (database: string, message: string) {
	if len(home) == 0 || home[0] != '/' || strings.index_byte(home, 0) >= 0 {
		return "", "invalid configuration: HOME must be an absolute path"
	}
	if xdg != "" && xdg[0] != '/' {
		return "", "invalid configuration: XDG_CONFIG_HOME must be an absolute path"
	}
	base := xdg
	if base == "" {
		joined, err := strings.concatenate({home, "/.config"}, allocator)
		if err != nil {return "", RESOLVE_NO_MEMORY}
		base = joined
	}
	directory, directory_error := strings.concatenate({base, "/noko"}, allocator)
	if directory_error != nil {return "", RESOLVE_NO_MEMORY}
	invalid, invalid_error := strings.concatenate({"invalid configuration at ", directory, "/config.toml"}, allocator)
	if invalid_error != nil {return "", RESOLVE_NO_MEMORY}
	selected := ""
	data, status := io.read_config(io.data, directory, allocator)
	switch status {
	case .Refused:
		return "", invalid
	case .Absent:
	case .Found:
		text := string(data)
		// The shared admission of the historical file. Only its verdict is used.
		if _, ok := ev.parse_config(text, allocator); !ok {return "", invalid}
		value, found, ok := tr.config_database(text)
		if !ok || found && !tr.database_path_ok(value) {return "", invalid}
		if found {selected = value}
	}
	if selected == "" {
		joined, err := strings.concatenate({home, DEFAULT_DATABASE}, allocator)
		if err != nil {return "", RESOLVE_NO_MEMORY}
		selected = joined
	}
	if !tr.database_path_ok(selected) {return "", invalid}
	name, name_error := strings.clone_to_cstring(selected, allocator)
	if name_error != nil {return "", invalid}
	if io.is_directory(io.data, name) {return "", invalid}
	return selected, ""
}
