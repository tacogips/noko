#+build darwin
package pdfcli

// The real Host and `process_main` (design sections 7.1 and 2.1). macOS only.
//
// libc is declared directly, as aicli/host_darwin.odin does, instead of through
// core:sys/posix. The read commands read argv and one file: never stdin or the
// environment, never write a file, never start a process or thread. The write
// commands (write_host_darwin.odin) additionally create new files.
//
// File snapshot: `open` with O_NONBLOCK (a FIFO returns at once), O_NOFOLLOW (a
// symlink leaf gives ELOOP, reported as Not_Regular), O_NOCTTY and O_CLOEXEC;
// `fstat` on the descriptor decides, and only S_IFREG continues, so no `read`
// is ever made on another type. Size 0 and size above the cap stop before any
// allocation. One buffer of size + 1 bytes is read in chunks of at most 1 MiB;
// a total different from `size` is Input_Changed, so at most MAX_INPUT_BYTES + 1
// bytes are ever read. The descriptor is closed before `snapshot` returns.
//
// Allocation: one buffer of size + 1 bytes from `a` is returned as `backing`;
// `bytes` is a view of its first `size` bytes. The shell frees `backing` once,
// with its exact length.

import "core:c"
import "core:mem"

foreign import libc "system:c"

@(private) O_RDONLY   :: 0x0000
@(private) O_WRONLY   :: 0x0001
@(private) O_NONBLOCK :: 0x0004
@(private) O_NOFOLLOW :: 0x0100
@(private) O_NOCTTY   :: 0x20000
@(private) O_CLOEXEC  :: 0x01000000
@(private) S_IFMT     :: 0o170000
@(private) S_IFREG    :: 0o100000
@(private) EBADF      :: 9
@(private) EINTR      :: 4
@(private) EAGAIN     :: 35
@(private) ELOOP      :: 62
@(private) SIGPIPE    :: 13
@(private) SIG_IGN    :: uintptr(1)
@(private) POLLOUT    :: 0x0004
@(private) READ_CHUNK :: 1 << 20

// Darwin 64-bit `struct stat` is 144 bytes: st_mode is a u16 at offset 4 and
// st_size an i64 at offset 96.
@(private) STAT_BYTES       :: 144
@(private) STAT_MODE_OFFSET :: 4
@(private) STAT_SIZE_OFFSET :: 96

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
	// The cancellation-point-free variant of open(2): the plain `open` symbol is
	// declared with other types by core:sys/posix and would clash at link level.
	@(private, link_name = "open$NOCANCEL")
	// The libc prototype is variadic (mode). O_CREAT is never passed, so no mode
	// argument is declared and none may be added without a variadic-safe binding.
	c_open :: proc(path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "dup")
	c_dup :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "dup2")
	c_dup2 :: proc(from: c.int, to: c.int) -> c.int ---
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
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat$INODE64")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
}

@(private)
host_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {
		return Snapshot{status = .Open_Failed}
	}
	pbuf: [MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	pbuf[len(path)] = 0
	cpath := cstring(raw_data(pbuf[:]))

	fd: c.int
	for {
		fd = c_open(cpath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY | O_CLOEXEC)
		if fd >= 0 || c_errno_loc()^ != EINTR {
			break
		}
	}
	if fd < 0 {
		if c_errno_loc()^ == ELOOP {
			return Snapshot{status = .Not_Regular}
		}
		return Snapshot{status = .Open_Failed}
	}
	defer c_close(fd)

	// 8-byte aligned storage; little-endian words, so st_mode (u16 at offset 4)
	// is the high half of word 0 and st_size (i64 at offset 96) is word 12.
	st: [STAT_BYTES / 8]u64
	if fstat_retry(fd, raw_data(st[:])) != 0 {
		return Snapshot{status = .Open_Failed}
	}
	mode := u32((st[0] >> 32) & 0xFFFF) // STAT_MODE_OFFSET == 4
	if mode & S_IFMT != S_IFREG {
		return Snapshot{status = .Not_Regular}
	}
	size := i64(st[STAT_SIZE_OFFSET / 8])
	if size < 0 {
		return Snapshot{status = .Open_Failed}
	}
	if size == 0 {
		return Snapshot{status = .Empty}
	}
	if size > MAX_INPUT_BYTES {
		return Snapshot{status = .Too_Large}
	}
	want := int(size)
	buf, err := make([]u8, want + 1, a)
	if err != nil {
		return Snapshot{status = .No_Memory}
	}
	total := 0
	for total < want + 1 {
		chunk := min(READ_CHUNK, want + 1 - total)
		got := c_read(fd, rawptr(&buf[total]), uint(chunk))
		if got > 0 {
			total += got
			continue
		}
		if got == 0 {
			break
		}
		if c_errno_loc()^ == EINTR {
			continue
		}
		delete(buf, a)
		return Snapshot{status = .Read_Failed}
	}
	if total != want {
		delete(buf, a)
		return Snapshot{status = .Changed}
	}
	return Snapshot{status = .Ok, bytes = buf[:want], backing = buf}
}

// CoreGraphics and PDFKit print their own diagnostics ("CoreGraphics PDF has
// logged an error ...") on file descriptor 2. Design section 10 forbids native
// error text on stderr, so descriptor 2 points at /dev/null during every
// native call and is restored before this process writes anything itself. The
// process is single threaded, so nothing else can write meanwhile.
//
// Only a closed descriptor 2 (fstat fails with EBADF) needs no guard. Any other
// failure to set the guard up fails closed (ok = false): the caller refuses the
// native call. A closed descriptor 0 or 1 stays closed: the temporary /dev/null
// and saved descriptors may take those slots during the native call, but both
// are closed again by quiet_end or on every failure path. Our own writes to a
// closed stdout or stderr fail with EBADF and are reported by exit code.
@(private)
Quiet :: struct {
	saved:  c.int,
	active: bool,
}

// fstat that retries only EINTR; any other failure (EBADF included) is returned
// with errno intact for the caller to distinguish.
@(private)
fstat_retry :: proc(fd: c.int, buf: rawptr) -> c.int {
	for {
		r := c_fstat(fd, buf)
		if r == 0 || c_errno_loc()^ != EINTR {
			return r
		}
	}
}

@(private)
dup2_retry :: proc(from, to: c.int) -> c.int {
	for {
		r := c_dup2(from, to)
		if r >= 0 || c_errno_loc()^ != EINTR {
			return r
		}
	}
}

@(private)
quiet_begin :: proc() -> (q: Quiet, ok: bool) {
	st: [STAT_BYTES / 8]u64
	if fstat_retry(2, raw_data(st[:])) != 0 {
		// EBADF: stderr is closed, native text has nowhere to go. Any other
		// error: the state of descriptor 2 is unknown, so refuse.
		return {}, c_errno_loc()^ == EBADF
	}
	null: c.int
	for {
		null = c_open(cstring("/dev/null"), O_WRONLY | O_CLOEXEC)
		if null >= 0 || c_errno_loc()^ != EINTR {
			break
		}
	}
	if null < 0 {
		return {}, false
	}
	saved := c_dup(2)
	if saved < 0 {
		_ = c_close(null)
		return {}, false
	}
	if dup2_retry(null, 2) < 0 {
		_ = c_close(saved)
		_ = c_close(null)
		return {}, false
	}
	_ = c_close(null)
	return Quiet{saved = saved, active = true}, true
}

@(private)
quiet_end :: proc(q: Quiet) {
	if q.active {
		_ = dup2_retry(q.saved, 2)
		_ = c_close(q.saved)
	}
}

@(private)
host_load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
	q, ok := quiet_begin()
	defer quiet_end(q)
	if !ok {
		return {}, Doc_Facts{status = .No_Memory}
	}
	return native_load(bytes, want_text)
}

@(private)
host_geometry :: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
	q, qok := quiet_begin()
	defer quiet_end(q)
	if !qok {
		return {}, {}, 0, false
	}
	return native_geometry(doc, page)
}

@(private)
host_text :: proc(ctx: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
	q, qok := quiet_begin()
	defer quiet_end(q)
	if !qok {
		return Page_Units{status = .No_Memory}
	}
	return native_text(doc, page, max_units, a)
}

@(private)
host_outline :: proc(ctx: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result {
	q, qok := quiet_begin()
	defer quiet_end(q)
	if !qok {
		return Outline_Result{status = .No_Memory} // the guard failed: no native call
	}
	return native_outline(doc, a)
}

@(private)
host_close ::proc(ctx: rawptr, doc: ^Doc) {
	// Release must always run; closing a document logs nothing, so an
	// unsilenced close is accepted when the guard cannot be set up.
	q, _ := quiet_begin()
	defer quiet_end(q)
	native_close(doc)
}

@(private)
fd_of :: proc "contextless" (stream: Stream) -> c.int {
	return 2 if stream == .Err else 1
}

// All bytes or false. EPIPE (SIGPIPE is ignored) and every other error fail.
@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	fd := fd_of(stream)
	base := raw_data(data)
	off := 0
	for off < len(data) {
		wrote := c_write(fd, rawptr(&base[off]), uint(len(data)) - uint(off))
		if wrote > 0 {
			off += wrote
			continue
		}
		if wrote == 0 {
			return false
		}
		err := c_errno_loc()^
		if err == EINTR {
			continue
		}
		if err == EAGAIN {
			pfd := Pollfd{fd = fd, events = POLLOUT}
			_ = c_poll(&pfd, 1, 100)
			continue
		}
		return false
	}
	return true
}

// For the entrypoint's discovery suffix. All bytes or false.
write_all :: proc(stream: Stream, data: string) -> bool {
	return host_write(nil, stream, data)
}

real_host :: proc() -> Host {
	return Host {
		snapshot = host_snapshot,
		load     = host_load,
		geometry = host_geometry,
		text     = host_text,
		outline  = host_outline,
		close   = host_close,
		write    = host_write,
	}
}

// `tail` is argv after "pdf". SIGPIPE is ignored so that a closed stdout is a
// write error and not a signal death. No other signal handler is installed:
// SIGINT and SIGTERM end the process by default action with nothing on stdout.
process_main :: proc(tail: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &ignore, nil)
	if len(tail) > 0 && inspect_verb_of(tail[0]) != .None {
		return execute_inspect(tail, real_inspect_host(), context.allocator)
	}
	if len(tail) > 0 && write_verb_of(tail[0]) != .None {
		return execute_write(tail, real_write_host(), context.allocator)
	}
	return execute(tail, real_host(), context.allocator)
}
