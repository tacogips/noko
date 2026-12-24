#+build darwin
package approot

// The one walk from HOME to a default area. No link is followed, an existing
// mode is never repaired and every directory below HOME must be private.

import "core:sys/posix"

@(private)
MAX_PARTS :: 3

@(private)
area_parts :: proc "contextless" (area: Area) -> (parts: [MAX_PARTS]cstring, n: int) {
	switch area {
	case .App: return {".noko", "nokoapp", nil}, 2
	case .Profiles: return {".noko", "nokoapp", "profiles"}, 3
	case .Memory: return {".noko", "nokoapp", "memory"}, 3
	}
	return {}, 0
}

@(private)
facts_of :: proc(fd: posix.FD) -> (f: Facts, ok: bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return}
	f.mode = u32(transmute(posix._mode_t)st.st_mode)
	f.uid = u32(st.st_uid)
	f.euid = u32(posix.geteuid())
	return f, true
}

// HOME must be canonical, owned by this user and closed to other writers.
@(private)
open_home :: proc(home: string) -> (dir: posix.FD, ok: bool) {
	if len(home) > MAX_PATH {return -1, false}
	path: [MAX_PATH + 1]u8
	copy(path[:], home)
	resolved: [4096]u8
	real := posix.realpath(cstring(&path[0]), raw_data(resolved[:]))
	if real == nil || string(real) != home {return -1, false}
	dir = posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return -1, false}
	if f, got := facts_of(dir); !got || !home_private(f) {
		posix.close(dir)
		return -1, false
	}
	return dir, true
}

@(private)
open_child :: proc(parent: posix.FD, part: cstring) -> posix.FD {
	return posix.openat(parent, part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

// One component. The returned descriptor is valid only on Ready.
@(private)
open_component :: proc(parent: posix.FD, part: cstring, create: bool) -> (dir: posix.FD, status: Status) {
	dir = open_child(parent, part)
	presence: Presence
	if dir >= 0 {
		f, got := facts_of(dir)
		presence = .Private if got && component_private(f) else .Unsafe
	} else {
		presence = .Absent if posix.errno() == .ENOENT else .Unsafe
	}
	switch component_step(presence, create) {
	case .Enter:
		return dir, .Ready
	case .Refuse:
		if dir >= 0 {posix.close(dir)}
		return -1, .Unsafe
	case .Stop_Absent:
		return -1, .Absent
	case .Make:
	}
	mode := transmute(posix.mode_t)u16(0o700)
	made := posix.mkdirat(parent, part, mode) == .OK
	if !made && posix.errno() != .EEXIST {return -1, .IO}
	// The umask may have narrowed a directory that this call made, even so
	// far that it could not be opened.
	if made && posix.fchmodat(parent, part, mode, {.SYMLINK_NOFOLLOW}) != .OK {return -1, .IO}
	dir = open_child(parent, part)
	if dir < 0 {return -1, .Unsafe}
	if made && posix.fchmod(dir, mode) != .OK {
		posix.close(dir)
		return -1, .IO
	}
	if f, got := facts_of(dir); !got || !component_private(f) {
		posix.close(dir)
		return -1, .Unsafe
	}
	return dir, .Ready
}

// Walk to an area. fd is owned by the caller and valid only on Ready,
// otherwise -1.
open :: proc(home: string, area: Area, create: bool) -> (fd: i32, status: Status) {
	if home == "" {return -1, .No_Home}
	buf: [MAX_PATH]u8
	if _, ok := locate(home, area, buf[:]); !ok {return -1, .Unsafe}
	current, admitted := open_home(home)
	if !admitted {return -1, .Unsafe}
	parts, n := area_parts(area)
	for i in 0 ..< n {
		next, step := open_component(current, parts[i], create)
		posix.close(current)
		if step != .Ready {return -1, step}
		current = next
	}
	return i32(current), .Ready
}

// open, then close.
admit :: proc(home: string, area: Area, create: bool) -> Status {
	fd, status := open(home, area, create)
	if status == .Ready {posix.close(posix.FD(fd))}
	return status
}
