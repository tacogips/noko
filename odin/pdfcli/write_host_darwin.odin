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
	return open_dir_with(real_file_calls(), path)
}

@(private)
write_host_sync :: proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err {
	return sync_bounded(real_file_calls(), c.int(fd))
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
write_host_transfer :: proc(files: File_Calls, fd: c.int, handed: bool, dst: []u8) -> (int, Secret_Status) {
	stat: Stat_Words
	if stat_bounded(files, fd, &stat) != 0 {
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
secret_with :: proc(files: File_Calls, path: string, dst: []u8) -> (int, Secret_Status) {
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
	fd, err := open_bounded(files, cpath, flags)
	if err != 0 {
		return 0, .Not_Regular if err == ELOOP else .Open_Failed
	}
	n, st := write_host_transfer(files, fd, handed, dst)
	// Closed once; a failed close is not retried.
	if files.close(files.user, fd) != 0 && st == .Ok {
		mem.zero_explicit(raw_data(dst), len(dst))
		return 0, .Read_Failed
	}
	return n, st
}

@(private)
write_host_secret :: proc(ctx: rawptr, path: string, dst: []u8) -> (int, Secret_Status) {
	return secret_with(real_file_calls(), path, dst)
}

@(private)
write_host_agree :: proc(ctx: rawptr, bytes: []u8, pages: int, encrypted: bool) -> bool {
	return write_agree_guarded(real_quiet_calls(), real_native_calls(), bytes, pages, encrypted)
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
