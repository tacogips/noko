#+build darwin
package adapter

import "core:sys/posix"
import process "../../vendor/miko/process"

// Require canonical paths and inspect the opened directories, including hidden entries.
validate_codex_paths :: proc(executable, workdir, home: string) -> bool {
	if !process.abs_clean(executable) || len(executable) >= process.PATH_MAX_BYTES ||
	   !process.path_confined(home, workdir) || len(workdir) >= process.PATH_MAX_BYTES || len(home) >= process.PATH_MAX_BYTES { return false }
	exe_buf: [posix.PATH_MAX]u8
	copy(exe_buf[:], executable)
	exe_name := cstring(raw_data(exe_buf[:]))
	exe_canonical: [posix.PATH_MAX]u8
	exe_resolved := posix.realpath(exe_name, raw_data(exe_canonical[:]))
	if exe_resolved == nil || string(exe_resolved) != executable || posix.access(exe_name, {.X_OK}) != .OK { return false }
	if !process.is_regular_executable(exe_name) { return false }
	for path, index in ([2]string{workdir, home}) {
		if len(path) >= posix.PATH_MAX { return false }
		buf: [posix.PATH_MAX]u8
		copy(buf[:], path)
		name := cstring(raw_data(buf[:]))
		canonical: [posix.PATH_MAX]u8
		resolved := posix.realpath(name, raw_data(canonical[:]))
		if resolved == nil || string(resolved) != path || posix.access(name, {.X_OK}) != .OK { return false }
		fd := posix.open(name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
		if fd < 0 { return false }
		st: posix.stat_t
		ok := posix.fstat(posix.FD(fd), &st) == .OK && st.st_uid == posix.geteuid() && (transmute(posix._mode_t)st.st_mode & (MODE_TYPE_MASK | MODE_GROUP_OTHER_MASK)) == MODE_DIR
		if !ok {
			posix.close(posix.FD(fd))
			return false
		}
		if index == 1 {
			dir := posix.fdopendir(posix.FD(fd))
			if dir == nil {
				posix.close(posix.FD(fd))
				return false
			}
			defer posix.closedir(dir)
			for {
				posix.set_errno(.NONE)
				entry := posix.readdir(dir)
				if entry == nil { return posix.errno() == .NONE }
				entry_name := string(cstring(raw_data(entry.d_name[:])))
				if entry_name != "." && entry_name != ".." { return false }
			}
		}
		posix.close(posix.FD(fd))
	}
	return false
}
