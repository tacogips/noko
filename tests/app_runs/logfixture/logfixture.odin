#+build darwin
// Package logfixture makes and changes the files of the native log test of the
// Operations screen. Only that test imports it: the source gate of the screen
// forbids the words of a file system change in its folders, tests included.
// Everything happens with fixed names in one new private directory below TMPDIR.
package logfixture

import "core:sys/posix"

Name :: enum u8 {
	Log,
	Fresh,
	Second,
	Supervisor,
}

name_of :: proc "contextless" (name: Name) -> cstring {
	switch name {
	case .Log: return "log"
	case .Fresh: return "new"
	case .Second: return "second"
	case .Supervisor: return "supervisor.jsonl"
	}
	return "log"
}

@(private)
SUFFIX :: "/oplog.XXXXXX"
@(private)
MAX_PATH :: 1100

Fixture :: struct {
	path: [MAX_PATH]u8, // the directory, NUL terminated
	// lifetime: owned from open_fixture until close_fixture, which closes it once
	dir:  posix.FD,
}

// False with nothing made or open. TMPDIR must name a directory of this user
// that no one else can reach.
open_fixture :: proc() -> (Fixture, bool) {
	base := posix.getenv("TMPDIR")
	if base == nil {return {}, false}
	text := string(base)
	// A path that leaves no room for the suffix and the terminator is refused.
	if len(text) == 0 || len(text) >= MAX_PATH - len(SUFFIX) {return {}, false}
	st: posix.stat_t
	if posix.stat(base, &st) != .OK || !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)st.st_mode) & 0o077 != 0 {
		return {}, false
	}
	f: Fixture
	n := copy(f.path[:], text)
	copy(f.path[n:], SUFFIX)
	if posix.mkdtemp(raw_data(f.path[:])) == nil {return {}, false}
	f.dir = posix.open(cstring(raw_data(f.path[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if f.dir < 0 {
		posix.rmdir(cstring(raw_data(f.path[:])))
		return {}, false
	}
	return f, true
}

// Removes the names and the directory. Only after a successful open_fixture.
// False: something was left or a close failed.
close_fixture :: proc(f: ^Fixture) -> bool {
	ok := true
	for name in Name {
		if posix.unlinkat(f.dir, name_of(name), {}) != .OK && posix.errno() != .ENOENT {ok = false}
	}
	if posix.close(f.dir) != .OK {ok = false}
	f.dir = -1
	if posix.rmdir(cstring(raw_data(f.path[:]))) != .OK {ok = false}
	return ok
}

// A new empty file with exactly this mode.
create :: proc(f: ^Fixture, name: Name, mode: posix.mode_t) -> bool {
	fd := posix.openat(f.dir, name_of(name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, mode)
	if fd < 0 {return false}
	set := set_mode(fd, mode)
	closed := posix.close(fd) == .OK
	return set && closed
}

// The mode of an open file. The caller keeps the descriptor.
set_mode :: proc(fd: posix.FD, mode: posix.mode_t) -> bool {
	return posix.fchmod(fd, mode) == .OK
}

// Puts the file of from over the name to, as the writer of the log rotates.
replace :: proc(f: ^Fixture, from, to: Name) -> bool {
	return posix.renameat(f.dir, name_of(from), f.dir, name_of(to)) == .OK
}

hard_link :: proc(f: ^Fixture, from, to: Name) -> bool {
	return posix.linkat(f.dir, name_of(from), f.dir, name_of(to), {}) == .OK
}

symbolic_link :: proc(f: ^Fixture, target, at: Name) -> bool {
	return posix.symlinkat(name_of(target), f.dir, name_of(at)) == .OK
}

drop :: proc(f: ^Fixture, name: Name) -> bool {
	return posix.unlinkat(f.dir, name_of(name), {}) == .OK
}
