#+build darwin
package approot

// The one walk from HOME to a default area. No link is followed, an existing
// mode is never repaired and every directory below HOME must be private.

import "core:sys/posix"

@(private)
MAX_PARTS :: 4

@(private)
area_parts :: proc "contextless" (area: Area) -> (parts: [MAX_PARTS]cstring, n: int) {
	switch area {
	case .App: return {".noko", "nokoapp", nil, nil}, 2
	case .Profiles: return {".noko", "nokoapp", "profiles", nil}, 3
	case .Memory: return {".noko", "nokoapp", "memory", nil}, 3
	case .Catalog_Config: return {".noko", "nokoapp", "catalog", "config"}, 4
	case .Catalog_Store: return {".noko", "nokoapp", "catalog", "store"}, 4
	case .Runs: return {".noko", "nokoapp", "runs", nil}, 3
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

// Why facts of an opened directory are refused. Owner is reported first.
@(private)
refusal_of :: proc "contextless" (f: Facts, got: bool) -> Cause {
	if !got {return .Open}
	if f.mode & 0o170000 != 0o040000 {return .Not_Directory}
	if f.uid != f.euid {return .Owner}
	return .Mode
}

// The cause of a directory that could not be opened, read without following.
@(private)
closed_cause :: proc(parent: posix.FD, part: cstring) -> Cause {
	st: posix.stat_t
	if posix.fstatat(parent, part, &st, {.SYMLINK_NOFOLLOW}) != .OK {return .Open}
	if !posix.S_ISDIR(st.st_mode) {return .Not_Directory}
	if st.st_uid != posix.geteuid() {return .Owner}
	if u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != 0o700 {return .Mode}
	return .Open
}

// HOME must be canonical, owned by this user and closed to other writers.
@(private)
open_home :: proc(home: string) -> (dir: posix.FD, cause: Cause) {
	if len(home) > MAX_PATH {return -1, .Spelling}
	path: [MAX_PATH + 1]u8
	copy(path[:], home)
	resolved: [4096]u8
	real := posix.realpath(cstring(&path[0]), raw_data(resolved[:]))
	if real == nil {return -1, .Open}
	if string(real) != home {
		st: posix.stat_t
		if posix.lstat(cstring(&path[0]), &st) == .OK && posix.S_ISLNK(st.st_mode) {return -1, .Not_Directory}
		return -1, .Spelling
	}
	dir = posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		return -1, .Not_Directory if posix.errno() == .ENOTDIR else .Open
	}
	f, got := facts_of(dir)
	if !got || !home_private(f) {
		posix.close(dir)
		return -1, refusal_of(f, got)
	}
	return dir, .None
}

// The seam of the walk tests. A nil procedure is the real close. A replacement
// closes too and may then report an error.
@(private)
Release_Seam :: struct {
	data:    rawptr, // lifetime: owned by the test that set it
	release: proc(data: rawptr, fd: posix.FD) -> bool,
}

@(private, thread_local)
release_seam: Release_Seam

// The close of a directory that a successful walk passes or returns.
@(private)
release_dir :: proc(fd: posix.FD) -> bool {
	if release_seam.release != nil {return release_seam.release(release_seam.data, fd)}
	return posix.close(fd) == .OK
}

@(private)
open_child :: proc(parent: posix.FD, part: cstring) -> posix.FD {
	return posix.openat(parent, part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

// One component. The returned descriptor is valid only on Ready.
@(private)
open_component :: proc(parent: posix.FD, part: cstring, create: bool) -> (dir: posix.FD, status: Status, cause: Cause) {
	dir = open_child(parent, part)
	presence: Presence
	if dir >= 0 {
		f, got := facts_of(dir)
		presence = .Private if got && component_private(f) else .Unsafe
		if presence == .Unsafe {cause = refusal_of(f, got)}
	} else {
		presence = .Absent if posix.errno() == .ENOENT else .Unsafe
		if presence == .Unsafe {cause = closed_cause(parent, part)}
	}
	switch component_step(presence, create) {
	case .Enter:
		return dir, .Ready, .None
	case .Refuse:
		if dir >= 0 {posix.close(dir)}
		return -1, .Unsafe, cause
	case .Stop_Absent:
		return -1, .Absent, .None
	case .Make:
	}
	mode := transmute(posix.mode_t)u16(0o700)
	made := posix.mkdirat(parent, part, mode) == .OK
	if !made && posix.errno() != .EEXIST {return -1, .IO, .Create}
	// The umask may have narrowed a directory that this call made, even so
	// far that it could not be opened.
	if made && posix.fchmodat(parent, part, mode, {.SYMLINK_NOFOLLOW}) != .OK {return -1, .IO, .Create}
	dir = open_child(parent, part)
	if dir < 0 {return -1, .Unsafe, closed_cause(parent, part)}
	if made && posix.fchmod(dir, mode) != .OK {
		posix.close(dir)
		return -1, .IO, .Create
	}
	f, got := facts_of(dir)
	if !got || !component_private(f) {
		posix.close(dir)
		return -1, .Unsafe, refusal_of(f, got)
	}
	return dir, .Ready, .None
}

// Walk to an area and name the folder and the reason of a refusal. fd is owned
// by the caller and valid only on Ready, otherwise -1. why is zero on Ready,
// Absent and No_Home.
open_explained :: proc(home: string, area: Area, create: bool) -> (fd: i32, status: Status, why: Refusal) {
	if home == "" {return -1, .No_Home, {}}
	buf: [MAX_PATH]u8
	if _, ok := locate(home, area, buf[:]); !ok {return -1, .Unsafe, {"HOME", .Spelling}}
	current, cause := open_home(home)
	if cause != .None {return -1, .Unsafe, {"HOME", cause}}
	parts, n := area_parts(area)
	holder := "HOME"
	for i in 0 ..< n {
		next, step, refused := open_component(current, parts[i], create)
		released := release_dir(current)
		// A parent that did not close cleanly withdraws a success or an absence.
		// An earlier refusal stands.
		if !released && (step == .Ready || step == .Absent) {
			if step == .Ready {_ = release_dir(next)}
			return -1, .IO, {holder, .Release}
		}
		if step != .Ready {
			if step == .Absent {return -1, step, {}}
			return -1, step, {string(parts[i]), refused}
		}
		current = next
		holder = string(parts[i])
	}
	return i32(current), .Ready, {}
}

// open_explained without the reason.
open :: proc(home: string, area: Area, create: bool) -> (fd: i32, status: Status) {
	fd, status, _ = open_explained(home, area, create)
	return fd, status
}

// open, then close. A folder that does not close cleanly is not admitted.
admit :: proc(home: string, area: Area, create: bool) -> Status {
	fd, status := open(home, area, create)
	if status == .Ready && !release_dir(posix.FD(fd)) {return .IO}
	return status
}
