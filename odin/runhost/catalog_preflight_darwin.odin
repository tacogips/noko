package runhost

// Launch authority preflight for a durable catalog start. It runs before the
// catalog is opened, so a grant that could never launch refuses the start with
// nothing selected, staged or committed. It reads only paths named by the
// caller's own grant and opens no catalog or runstore resource.

import "core:sys/posix"

@(private)
dir_exists_ok :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX]u8
	if len(path) == 0 || path[0] != '/' || len(path) >= len(buf) {
		return false
	}
	copy(buf[:], path)
	fd := posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .CLOEXEC})
	if fd < 0 {
		return false
	}
	posix.close(fd)
	return true
}

@(private)
exe_runnable_ok :: proc(path: string) -> bool {
	if len(path) == 0 || path[0] != '/' || !exe_reviewed_ok(path) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	return posix.access(cstring(raw_data(buf[:])), {.X_OK}) == .OK
}

// True when the request carries no single-grant authority, or when that grant
// names an absolute reviewed executable, an existing working directory and an
// existing home. Profile grants keep their own preflight.
@(private)
catalog_grant_preflight :: proc(req: Request) -> bool {
	if !req.has_grant {
		return true
	}
	g := req.grant
	return exe_runnable_ok(g.executable) && dir_exists_ok(g.working_dir) && dir_exists_ok(g.home)
}
