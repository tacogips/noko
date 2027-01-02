package authcli

// Read-only admission of $XDG_CONFIG_HOME/noko/config.toml. Nothing is created
// or repaired. The walk from "/" never follows a link.

import "core:c"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

foreign import cfg_libc "system:c"

@(default_calling_convention = "c")
foreign cfg_libc {
	@(private, link_name = "__error")
	cfg_errno :: proc() -> ^i32 ---
}

@(private)
CONFIG_LIMIT :: 1024 * 1024
@(private)
ENOENT :: 2
@(private)
EINTR :: 4

// A HOME or XDG_CONFIG_HOME value.
@(private)
admitted_base :: proc(path: string) -> bool {
	return utf8.valid_string(path) && admitted_path(path, 0)
}

@(private)
Read_Status :: enum u8 {
	Present,
	Absent,
	Invalid,
}

@(private)
read_config_file :: proc(base: string, allocator: mem.Allocator) -> (data: []u8, status: Read_Status) {
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if current < 0 {return nil, .Invalid}
	defer posix.close(posix.FD(current))
	full := strings.concatenate({base, "/noko"}, allocator)
	rest := full
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {continue}
		if len(part) > 255 {return nil, .Invalid}
		name: [256]u8
		copy(name[:255], part)
		next := i32(posix.openat(posix.FD(current), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		if next < 0 {
			return nil, Read_Status.Absent if cfg_errno()^ == ENOENT else Read_Status.Invalid
		}
		posix.close(posix.FD(current))
		current = next
	}
	named: posix.stat_t
	if posix.fstatat(posix.FD(current), "config.toml", &named, {.SYMLINK_NOFOLLOW}) != .OK {
		return nil, Read_Status.Absent if cfg_errno()^ == ENOENT else Read_Status.Invalid
	}
	// Refuse a link or special file before any open.
	if u32(transmute(posix._mode_t)named.st_mode) & 0o170000 != 0o100000 {return nil, .Invalid}
	fd := i32(posix.openat(posix.FD(current), "config.toml", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return nil, .Invalid}
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return nil, .Invalid}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode & 0o170000 != 0o100000 || mode & 0o7777 & ~u32(0o600) != 0 {return nil, .Invalid}
	if u32(st.st_uid) != u32(posix.geteuid()) || u64(st.st_nlink) != 1 {return nil, .Invalid}
	buffer, err := make([]u8, CONFIG_LIMIT + 1, allocator)
	if err != nil {return nil, .Invalid}
	done := 0
	for done < len(buffer) {
		remaining := len(buffer) - done
		n := posix.read(posix.FD(fd), raw_data(buffer[done:]), c.size_t(remaining))
		if n < 0 {
			if cfg_errno()^ == EINTR {continue}
			return nil, .Invalid
		}
		if n == 0 {break}
		done += int(n)
	}
	if done > CONFIG_LIMIT {return nil, .Invalid}
	return buffer[:done], .Present
}

// The existing object at `path` has the file type `kind`. Links do not count.
@(private)
existing_type :: proc(path: string, kind: u32, allocator: mem.Allocator) -> bool {
	name := strings.clone_to_cstring(path, allocator)
	st: posix.stat_t
	if posix.lstat(name, &st) != .OK {return false}
	return u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == kind
}

// The web auth root selected by the config, owned by `allocator`. `home` and
// `xdg` are the raw environment values.
web_auth_root :: proc(home, xdg: string, allocator := context.allocator) -> (root: string, ok: bool) {
	if !admitted_base(home) {return "", false}
	if xdg != "" && !admitted_base(xdg) {return "", false}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return "", false}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)

	base := xdg
	if base == "" {base = strings.concatenate({home, "/.config"}, scratch)}
	settings: Settings
	data, status := read_config_file(base, scratch)
	switch status {
	case .Invalid:
		return "", false
	case .Absent:
	case .Present:
		parsed := parse_toml(string(data), scratch) or_return
		settings = admit_tables(&parsed) or_return
		if settings.database != "" && existing_type(settings.database, 0o040000, scratch) {return "", false}
		for path in ([?]string{settings.artifact_root, settings.event_root}) {
			if path != "" && existing_type(path, 0o100000, scratch) {return "", false}
		}
	}
	selected := settings.web_auth_root
	if selected == "" {selected = strings.concatenate({home, "/.noko/web-auth"}, scratch)}
	out, err := strings.clone(selected, allocator)
	return out, err == nil
}
