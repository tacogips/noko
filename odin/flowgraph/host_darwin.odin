#+build darwin
package flowgraph

// The real Host and `process_main`. macOS only. libc is declared directly, as
// pdfcli does, so the package imports nothing but base and core. The process
// reads argv and one file: never stdin or the environment, and it writes only
// stdout and stderr.
//
// Snapshot: `open` with O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC (a FIFO
// returns at once), `fstat` on the descriptor, and only S_IFREG is read. One
// buffer of MAX_INPUT_BYTES + 1 bytes is allocated whatever the metadata says
// and read until EOF or full, so at most MAX_INPUT_BYTES + 1 bytes are read.
// The descriptor is closed exactly once, by defer.

import "core:c"
import "core:mem"

foreign import libc "system:c"

@(private) O_RDONLY   :: 0x0000
@(private) O_NONBLOCK :: 0x0004
@(private) O_NOCTTY   :: 0x20000
@(private) O_CLOEXEC  :: 0x01000000
@(private) S_IFMT     :: 0o170000
@(private) S_IFREG    :: 0o100000
@(private) EINTR      :: 4
@(private) EAGAIN     :: 35
@(private) SIGPIPE    :: 13
@(private) SIG_IGN    :: uintptr(1)
@(private) POLLOUT    :: 0x0004
@(private) O_NOFOLLOW :: 0x0100
@(private) MNT_LOCAL :: 0x00001000
@(private) STATFS_BYTES :: 2176

// Darwin 64-bit `struct stat` is 144 bytes; st_mode is a u16 at offset 4.
@(private) STAT_BYTES :: 144

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	// core:sys/posix declares `open` with other types; the NOCANCEL variant is
	// the same call. O_CREAT is never passed, so no mode argument is declared.
	@(private, link_name = "open$NOCANCEL")
	c_open :: proc(path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
}

when ODIN_ARCH == .arm64 {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
		@(private, link_name = "fstatfs")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat$INODE64")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
		@(private, link_name = "fstatfs$INODE64")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
}

@(private)
host_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return host_snapshot_impl(ctx, path, a, false)
}

@(private)
host_snapshot_strict :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return host_snapshot_impl(ctx, path, a, true)
}

@(private)
host_snapshot_impl :: proc(ctx: rawptr, path: string, a: mem.Allocator, strict: bool) -> Snapshot {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {
		return Snapshot{status = .Io}
	}
	pbuf: [MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	cpath := cstring(raw_data(pbuf[:]))

	fd: c.int
	for {
		flags: c.int = O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC
		if strict { flags |= O_NOFOLLOW }
		fd = c_open(cpath, flags)
		if fd >= 0 || c_errno_loc()^ != EINTR { break }
	}
	if fd < 0 { return Snapshot{status = .Io} }
	defer c_close(fd)

	st: [STAT_BYTES / 8]u64 // aligned; st_mode is the high half of word 0
	for {
		r := c_fstat(fd, raw_data(st[:]))
		if r == 0 { break }
		if c_errno_loc()^ != EINTR { return Snapshot{status = .Io} }
	}
	if u32((st[0] >> 32) & 0xFFFF) & S_IFMT != S_IFREG {
		return Snapshot{status = .Io}
	}
	if strict {
		fs: [STATFS_BYTES / 8]u64 // f_flags is the u32 at byte offset 64
		for {
			if c_fstatfs(fd, raw_data(fs[:])) == 0 { break }
			if c_errno_loc()^ != EINTR { return Snapshot{status = .Io} }
		}
		if u32(fs[8] & 0xFFFFFFFF) & MNT_LOCAL == 0 { return Snapshot{status = .Io} }
	}

	buf, err := make([]u8, MAX_INPUT_BYTES + 1, a)
	if err != nil { return Snapshot{status = .Out_Of_Memory} }
	total := 0
	for total < len(buf) {
		room := len(buf) - total
		got := c_read(fd, rawptr(&buf[total]), uint(room))
		if got > 0 {
			total += got
			continue
		}
		if got == 0 { break }
		if c_errno_loc()^ == EINTR { continue }
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return Snapshot{status = .Io}
	}
	if total > MAX_INPUT_BYTES {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return Snapshot{status = .Limit}
	}
	return Snapshot{status = .Ok, bytes = buf[:total], backing = buf}
}

// All bytes or false. Retries EINTR and polls on EAGAIN; EPIPE (SIGPIPE is
// ignored) and every other error fail.
@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	fd := c.int(2) if stream == .Err else c.int(1)
	base := raw_data(data)
	off := 0
	for off < len(data) {
		left := len(data) - off
		wrote := c_write(fd, rawptr(&base[off]), uint(left))
		if wrote > 0 {
			off += wrote
			continue
		}
		if wrote == 0 { return false }
		e := c_errno_loc()^
		if e == EINTR { continue }
		if e == EAGAIN {
			pfd := Pollfd{fd = fd, events = POLLOUT}
			_ = c_poll(&pfd, 1, 100)
			continue
		}
		return false
	}
	return true
}

// Entry for `noko workflow ...`; `tail` is argv after `workflow`.
process_main :: proc(tail: []string) -> int {
	act := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &act, nil)
	host := Host{snapshot = host_snapshot, snapshot_strict = host_snapshot_strict, write = host_write}
	return execute(host, tail, context.allocator)
}
