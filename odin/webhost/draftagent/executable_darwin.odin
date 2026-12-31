#+build darwin
package draftagent

import "core:sys/posix"

// The app compares the approved file again on the joining turn owner before
// handing the executable path to the existing provider process adapter.
Executable_Identity :: struct {
	device, inode: u64,
	size: i64,
	mtime, ctime: posix.timespec,
	mode, uid: u32,
}

executable_identity :: proc(path: string) -> (Executable_Identity, bool) {
	if len(path) < 2 || len(path) >= posix.PATH_MAX || path[0] != '/' {return {}, false}
	name, resolved: [posix.PATH_MAX]u8
	copy(name[:], path)
	cname := cstring(raw_data(name[:]))
	real := posix.realpath(cname, raw_data(resolved[:]))
	if real == nil || string(real) != path {return {}, false}
	st: posix.stat_t
	if posix.lstat(cname, &st) != .OK {return {}, false}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode & 0o170000 != 0o100000 || mode & 0o111 == 0 || mode & 0o022 != 0 ||
	   (st.st_uid != posix.geteuid() && st.st_uid != 0) {return {}, false}
	return {u64(st.st_dev), u64(st.st_ino), i64(st.st_size), st.st_mtim, st.st_ctim, mode, u32(st.st_uid)}, true
}
