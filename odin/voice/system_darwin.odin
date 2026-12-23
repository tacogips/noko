package voice

// Darwin declarations and descriptor helpers. Signatures match the other
// declarations of the same symbols in the root binary.

import "core:c"
import "core:sys/posix"

foreign import libc "system:System"

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, n: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "pipe")
	c_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "fsync")
	c_fsync :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "fchmod")
	c_fchmod :: proc(fd: c.int, mode: u16) -> c.int ---
	@(private, link_name = "kill")
	c_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(private, link_name = "waitpid")
	c_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(private, link_name = "mkdirat")
	c_mkdirat :: proc(fd: c.int, path: cstring, mode: u16) -> c.int ---
	@(private, link_name = "unlinkat")
	c_unlinkat :: proc(fd: c.int, path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "renameatx_np")
	c_renameatx :: proc(from_fd: c.int, from: cstring, to_fd: c.int, to: cstring, flags: c.uint) -> c.int ---
	@(private, link_name = "clock_gettime_nsec_np")
	c_clock_nsec :: proc(clock_id: c.int) -> u64 ---
	@(private, link_name = "arc4random_buf")
	c_random :: proc(buf: rawptr, n: uint) ---
	@(private, link_name = "_NSGetExecutablePath")
	c_exec_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
	@(private, link_name = "realpath")
	c_realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
	@(private, link_name = "posix_spawn")
	c_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	c_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	c_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	c_actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	c_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	c_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	c_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	c_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	@(private, link_name = "posix_spawnattr_setpgroup")
	c_attr_pgroup :: proc(attr: ^rawptr, pgroup: c.int) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigdefault")
	c_attr_sigdef :: proc(attr: ^rawptr, set: ^u32) -> c.int ---
}

@(private)
CLOCK_MONOTONIC :: 6
@(private)
CLOCK_REALTIME :: 0
@(private)
SPAWN_SETPGROUP :: 0x0002
@(private)
SPAWN_SETSIGDEF :: 0x0004
@(private)
SPAWN_CLOEXEC_DEFAULT :: 0x4000
@(private)
POLLIN :: 0x1
@(private)
SIGKILL :: 9
@(private)
SIGTERM :: 15
@(private)
SIGPIPE :: 13
@(private)
WNOHANG :: 1
@(private)
AT_REMOVEDIR :: 0x80
@(private)
RENAME_EXCL :: 4

// A fixed NUL terminated path.
@(private)
Path :: struct {
	bytes: [1024]u8,
	len:   int,
}

@(private)
path_set :: proc(p: ^Path, parts: ..string) -> bool {
	p.len = 0
	for part in parts {
		if p.len + len(part) >= len(p.bytes) {return false}
		for i in 0 ..< len(part) {
			if part[i] == 0 {return false}
		}
		copy(p.bytes[p.len:], part)
		p.len += len(part)
	}
	p.bytes[p.len] = 0
	return true
}

@(private)
path_c :: proc(p: ^Path) -> cstring {
	return cstring(raw_data(p.bytes[:]))
}

@(private)
path_string :: proc(p: ^Path) -> string {
	return string(p.bytes[:p.len])
}

// The resolved form of an existing path.
@(private)
path_resolve :: proc(name: cstring, out: ^Path) -> bool {
	if c_realpath(name, raw_data(out.bytes[:])) == nil {return false}
	out.len = len(string(cstring(raw_data(out.bytes[:]))))
	return out.len > 0
}

@(private)
now_ms :: proc() -> u64 {
	return c_clock_nsec(CLOCK_MONOTONIC) / 1_000_000
}

@(private)
epoch_ns :: proc() -> u64 {
	return c_clock_nsec(CLOCK_REALTIME)
}

@(private)
write_all :: proc(fd: c.int, data: []u8) -> bool {
	used := 0
	for used < len(data) {
		remaining: int = len(data) - used
		n := c_write(fd, raw_data(data[used:]), uint(remaining))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		used += n
	}
	return true
}
