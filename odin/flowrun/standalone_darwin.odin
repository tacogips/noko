#+build darwin
package flowrun

// Darwin filesystem identity checks of the standalone grants. They only
// inspect: nothing is created, changed or removed, and no directory is ever
// emptied to become eligible. The operator vouches for stable offline
// launchers. These checks only refuse a path that is not exactly what the grant
// names. They run before the signals are armed and again before each launch.

import "core:sys/posix"
import "../adapter"

@(private)
canonical_cstr :: proc(path: string, buf: ^[posix.PATH_MAX]u8) -> (cstring, bool) {
	if len(path) == 0 || len(path) >= posix.PATH_MAX {
		return nil, false
	}
	copy(buf[:], path)
	name := cstring(raw_data(buf[:]))
	canonical: [posix.PATH_MAX]u8
	resolved := posix.realpath(name, raw_data(canonical[:]))
	if resolved == nil || string(resolved) != path || posix.access(name, {.X_OK}) != .OK {
		return nil, false
	}
	return name, true
}

// A canonical directory owned by the caller with no group or other access.
// With `empty` the directory must hold nothing but the dot entries.
@(private)
private_dir_ok :: proc(path: string, empty: bool) -> bool {
	buf: [posix.PATH_MAX]u8
	name, ok := canonical_cstr(path, &buf)
	if !ok {
		return false
	}
	fd := posix.open(name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	st: posix.stat_t
	good := posix.fstat(posix.FD(fd), &st) == .OK && st.st_uid == posix.geteuid() &&
	        (transmute(posix._mode_t)st.st_mode & 0o170077) == 0o040000
	if !good {
		posix.close(posix.FD(fd))
		return false
	}
	if !empty {
		posix.close(posix.FD(fd))
		return true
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

// A canonical regular executable owned by the caller and closed to group and
// other writers.
@(private)
closed_executable_ok :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX]u8
	name, ok := canonical_cstr(path, &buf)
	if !ok {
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

// Antigravity: an executable named agy outside both directories, a private
// working directory and a private empty scratch, all disjoint.
standalone_agy_paths_ok :: proc(executable, workdir, scratch: string) -> bool {
	return adapter.protocol_paths_clean(executable, workdir, scratch) && agy_name_ok(executable) &&
	       closed_executable_ok(executable) && private_dir_ok(workdir, false) && private_dir_ok(scratch, true)
}

// The whole filesystem admission of a standalone grant against its root
// directories, as they are before any dispatch. A grant that is not
// standalone has no such rule here.
standalone_paths_ok :: proc(g: ^Grant) -> bool {
	if g == nil || !g.standalone.active || !grant_valid(g) {
		return false
	}
	#partial switch g.route {
	case .Codex:
		return adapter.validate_codex_paths(g.executable, g.working_dir, g.home)
	case .Antigravity:
		return standalone_agy_paths_ok(g.executable, g.working_dir, g.home)
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		return adapter.validate_protocol_paths(g.executable, g.working_dir, g.home)
	}
	return false
}
