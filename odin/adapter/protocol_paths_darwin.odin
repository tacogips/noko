#+build darwin
package adapter

// Host-side filesystem identity check of one protocol launcher grant. It runs
// before stdin is read and again just before dispatch, and only inspects: it
// creates, changes and removes nothing.
//
// The grant attests a stable, reviewed, credential-free offline executable.
// This check cannot sandbox arbitrary code; it only refuses a launcher or a
// directory that is not exactly what the grant names: a symlink or alias on any
// path component, a launcher that is not a regular executable owned by the
// caller and closed to group and other writers, or a working directory or
// scratch parent that is not an empty private directory owned by the caller.

import "core:sys/posix"
import process "../../vendor/miko/process"

@(private)
private_empty_dir :: proc(path: string) -> bool {
	if len(path) >= posix.PATH_MAX || !process.abs_clean(path) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	name := cstring(raw_data(buf[:]))
	canonical: [posix.PATH_MAX]u8
	resolved := posix.realpath(name, raw_data(canonical[:]))
	if resolved == nil || string(resolved) != path || posix.access(name, {.X_OK}) != .OK {
		return false
	}
	fd := posix.open(name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	st: posix.stat_t
	ok := posix.fstat(posix.FD(fd), &st) == .OK && st.st_uid == posix.geteuid() &&
	      (transmute(posix._mode_t)st.st_mode & 0o170077) == 0o040000
	if !ok {
		posix.close(posix.FD(fd))
		return false
	}
	dir := posix.fdopendir(posix.FD(fd))
	if dir == nil {
		posix.close(posix.FD(fd))
		return false
	}
	defer posix.closedir(dir)
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			return posix.errno() == .NONE
		}
		entry_name := string(cstring(raw_data(entry.d_name[:])))
		if entry_name != "." && entry_name != ".." {
			return false
		}
	}
}

@(private)
reviewed_executable :: proc(path: string) -> bool {
	if len(path) >= posix.PATH_MAX || !process.abs_clean(path) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	name := cstring(raw_data(buf[:]))
	canonical: [posix.PATH_MAX]u8
	resolved := posix.realpath(name, raw_data(canonical[:]))
	if resolved == nil || string(resolved) != path || posix.access(name, {.X_OK}) != .OK {
		return false
	}
	if !process.is_regular_executable(name) {
		return false
	}
	fd := posix.open(name, {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {
		return false
	}
	mode := transmute(posix._mode_t)st.st_mode
	return st.st_uid == posix.geteuid() && (mode & 0o170000) == 0o100000 && (mode & 0o022) == 0
}

// True only when all three paths are clean, disjoint with the launcher outside
// both directories, and each is what the grant needs. Allocation free.
validate_protocol_paths :: proc(executable, workdir, scratch_root: string) -> bool {
	if !protocol_paths_clean(executable, workdir, scratch_root) {
		return false
	}
	return reviewed_executable(executable) && private_empty_dir(workdir) && private_empty_dir(scratch_root)
}
