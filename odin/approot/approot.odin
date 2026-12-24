package approot

// The default application root, HOME/.noko/nokoapp, shared by every command
// that has no explicit location. This file is pure: it never reads the
// environment or the filesystem. HOME is read at the binary boundary.

// Test-only. Empty in every shipped build.
MUTANT :: #config(APPROOT_MUTANT, "")

PROFILE_NAME :: "default"
MAX_PATH :: 1024

Area :: enum u8 {
	App,
	Profiles,
	Memory,
}

Status :: enum u8 {
	Ready,
	Absent,
	No_Home,
	Unsafe,
	IO,
}

Choice :: enum u8 {
	Explicit,
	Default,
	No_Home,
}

Presence :: enum u8 {
	Absent,
	Unsafe,
	Private,
}

Step :: enum u8 {
	Enter,
	Make,
	Stop_Absent,
	Refuse,
}

// Facts of an opened directory. mode is the full 16-bit st_mode.
Facts :: struct {
	mode, uid, euid: u32,
}

// Explicit location, else HOME. An empty home counts as unset.
choose :: proc "contextless" (explicit: bool, home: string) -> Choice {
	given := explicit
	when MUTANT == "env_ignored" {
		given = false
	}
	if given {return .Explicit}
	if home == "" {return .No_Home}
	return .Default
}

// Path of an area, written into buf and borrowed from it. No IO. ok is false
// for an empty, relative, "/" or slash-terminated home, a NUL byte, a result
// over MAX_PATH bytes, or a short buf.
locate :: proc "contextless" (home: string, area: Area, buf: []u8) -> (path: string, ok: bool) {
	if len(home) < 2 || home[0] != '/' || home[len(home) - 1] == '/' {return "", false}
	for i in 0 ..< len(home) {
		if home[i] == 0 {return "", false}
	}
	suffix: string
	switch area {
	case .App: suffix = "/.noko/nokoapp"
	case .Profiles: suffix = "/.noko/nokoapp/profiles"
	case .Memory: suffix = "/.noko/nokoapp/memory"
	}
	n := len(home) + len(suffix)
	if n > MAX_PATH || n > len(buf) {return "", false}
	copy(buf, home)
	copy(buf[len(home):], suffix)
	return string(buf[:n]), true
}

// HOME: a directory owned by this user with no group or other write bits.
home_private :: proc "contextless" (f: Facts) -> bool {
	return f.mode & 0o170022 == 0o040000 && f.uid == f.euid
}

// Every directory below HOME: exactly 0700 and owned by this user.
component_private :: proc "contextless" (f: Facts) -> bool {
	when MUTANT == "accept_mode" {
		return f.mode & 0o170000 == 0o040000 && f.uid == f.euid
	} else {
		return f.mode == 0o040700 && f.uid == f.euid
	}
}

component_step :: proc "contextless" (p: Presence, create: bool) -> Step {
	when MUTANT == "read_creates" {
		if p == .Absent && !create {return .Make}
	}
	switch p {
	case .Absent: return .Make if create else .Stop_Absent
	case .Unsafe: return .Refuse
	case .Private: return .Enter
	}
	return .Refuse
}
