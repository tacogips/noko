#+build darwin
package pdfcli

// The real host of the write commands. The libc declarations of
// host_darwin.odin are reused; only fsync is new. The native library sees only
// bytes this command built, with descriptor 2 silenced.

import "core:c"
import "core:crypto"
import "core:mem"
import "core:time"
import "../pdfinspect"

foreign import libc "system:c"

@(private) O_DIRECTORY :: 0x100000
@(private) E_NOENT     :: 2
@(private) DEV_FD      :: "/dev/fd/"
@(private) F_GETFL     :: 3
@(private) F_SETFL     :: 4

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "fsync")
	c_fsync :: proc(fd: c.int) -> c.int ---
	// Variadic in libc; the NOCANCEL name cannot clash with core:sys/posix.
	@(private, link_name = "fcntl$NOCANCEL")
	c_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
}

@(private)
write_cpath :: proc "contextless" (buf: []u8, path: string) -> (cstring, bool) {
	if len(path) == 0 || len(path) >= len(buf) {
		return nil, false
	}
	for k in 0 ..< len(path) {
		if path[k] == 0 {
			return nil, false
		}
		buf[k] = path[k]
	}
	buf[len(path)] = 0
	return cstring(raw_data(buf)), true
}

@(private)
write_host_open_dir :: proc(ctx: rawptr, path: string) -> (fd: i32, err: pdfinspect.Fs_Err) {
	pbuf: [MAX_PATH_BYTES + 1]u8
	cpath, ok := write_cpath(pbuf[:], path)
	if !ok {
		return -1, .Denied
	}
	for {
		got := c_open(cpath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
		if got >= 0 {
			return i32(got), .None
		}
		e := c_errno_loc()^
		if e != EINTR {
			return -1, .Missing if e == E_NOENT else .Denied
		}
	}
}

@(private)
write_host_sync :: proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err {
	for {
		if c_fsync(c.int(fd)) == 0 {
			return .None
		}
		if c_errno_loc()^ != EINTR {
			return .Io
		}
	}
}

// "/dev/fd/N" with digits only: a descriptor the caller handed over, which may
// be a pipe.
@(private)
write_is_descriptor :: proc "contextless" (path: string) -> bool {
	if len(path) <= len(DEV_FD) || path[:len(DEV_FD)] != DEV_FD {
		return false
	}
	for k in len(DEV_FD) ..< len(path) {
		if path[k] < '0' || path[k] > '9' {
			return false
		}
	}
	return true
}

@(private)
write_host_get_flags :: proc(ctx: rawptr, fd: c.int) -> (c.int, c.int) {
	held := c_fcntl(fd, F_GETFL)
	return held, c_errno_loc()^ if held < 0 else 0
}

@(private)
write_host_set_flags :: proc(ctx: rawptr, fd: c.int, flags: c.int) -> c.int {
	return c_errno_loc()^ if c_fcntl(fd, F_SETFL, flags) < 0 else 0
}

// Reads an open password descriptor. A path this command opened must be a
// regular file. A handed one may be anything; unless it is a regular file its
// read could block, so it is made non-blocking for the transfer.
@(private)
write_host_transfer :: proc(fd: c.int, handed: bool, dst: []u8) -> (int, Secret_Status) {
	stat: [STAT_BYTES / 8]u64
	if fstat_retry(fd, raw_data(stat[:])) != 0 {
		return 0, .Open_Failed
	}
	regular := u32((stat[0] >> 32) & 0xFFFF) & S_IFMT == S_IFREG
	if !handed && !regular {
		return 0, .Not_Regular
	}
	// lifetime: start lives in this frame and the transfer is synchronous.
	start := time.tick_now()
	if regular {
		return stall_read(stall_host(&start), fd, dst)
	}
	return stall_read_nonblocking({get = write_host_get_flags, set = write_host_set_flags}, stall_host(&start), fd, dst)
}

@(private)
write_host_secret :: proc(ctx: rawptr, path: string, dst: []u8) -> (int, Secret_Status) {
	pbuf: [MAX_PATH_BYTES + 1]u8
	cpath, ok := write_cpath(pbuf[:], path)
	if !ok {
		return 0, .Open_Failed
	}
	handed := write_is_descriptor(path)
	flags: c.int = O_RDONLY | O_CLOEXEC
	if !handed {
		flags |= O_NONBLOCK | O_NOFOLLOW | O_NOCTTY
	}
	fd: c.int
	for {
		fd = c_open(cpath, flags)
		if fd >= 0 || c_errno_loc()^ != EINTR {
			break
		}
	}
	if fd < 0 {
		return 0, .Not_Regular if c_errno_loc()^ == ELOOP else .Open_Failed
	}
	n, st := write_host_transfer(fd, handed, dst)
	// Closed once; a failed close is not retried.
	if c_close(fd) != 0 && st == .Ok {
		mem.zero_explicit(raw_data(dst), len(dst))
		return 0, .Read_Failed
	}
	return n, st
}

// A plain output must open with its page count; an encrypted one must be seen
// as encrypted.
@(private)
write_host_agree :: proc(ctx: rawptr, bytes: []u8, pages: int, encrypted: bool) -> bool {
	q, ok := quiet_begin()
	defer quiet_end(q)
	if !ok {
		return false
	}
	doc, facts := native_load(bytes, false)
	defer if facts.status == .Ok {
		native_close(&doc)
	}
	if encrypted {
		return facts.status == .Encrypted
	}
	return facts.status == .Ok && facts.page_count == u64(pages)
}

@(private)
write_host_random :: proc(ctx: rawptr, dst: []u8) {
	crypto.rand_bytes(dst)
}

real_write_host :: proc() -> Write_Host {
	return Write_Host {
		base     = real_host(),
		fs       = pdfinspect.real_fs(),
		open_dir = write_host_open_dir,
		sync     = write_host_sync,
		secret   = write_host_secret,
		agree    = write_host_agree,
		random   = write_host_random,
	}
}
