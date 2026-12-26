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
// bytes are ever read. The descriptor is closed before `snapshot` returns, and
// a close that fails after a complete read refuses the snapshot
// (files_darwin.odin). The native calls run under the stderr guard
// (quiet_darwin.odin).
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
	return snapshot_with(real_file_calls(), path, a)
}

@(private)
host_load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
	return load_guarded(real_quiet_calls(), real_native_calls(), bytes, want_text)
}

@(private)
host_geometry :: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
	return geometry_guarded(real_quiet_calls(), real_native_calls(), doc, page)
}

@(private)
host_text :: proc(ctx: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
	return text_guarded(real_quiet_calls(), real_native_calls(), doc, page, max_units, a)
}

@(private)
host_outline :: proc(ctx: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result {
	return outline_guarded(real_quiet_calls(), real_native_calls(), doc, a)
}

// The command's last native call. The document is always released; false means
// stderr could not be guarded or restored around it.
@(private)
host_release :: proc(ctx: rawptr, doc: ^Doc) -> bool {
	return close_guarded(real_quiet_calls(), real_native_calls(), doc)
}

// For a caller with no result left to refuse.
@(private)
host_close :: proc(ctx: rawptr, doc: ^Doc) {
	_ = host_release(ctx, doc)
}

@(private)
fd_of :: proc "contextless" (stream: Stream) -> i32 {
	return 2 if stream == .Err else 1
}

// All bytes or false, bounded as in stall_darwin.odin.
@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	return write_descriptor(fd_of(stream), data)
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
		close    = host_close,
		release  = host_release,
		write    = host_write,
	}
}

// The signal call and the three command routes of `process_main`, replaceable by
// a test.
@(private)
Dispatch :: struct {
	// lifetime: the caller of process_with owns `user` and outlives the call.
	user:    rawptr,
	// 0 on success. `act` is borrowed for the call.
	install: proc(user: rawptr, sig: c.int, act: ^Sigaction) -> c.int,
	inspect: proc(user: rawptr, tail: []string) -> int,
	write:   proc(user: rawptr, tail: []string) -> int,
	read:    proc(user: rawptr, tail: []string) -> int,
}

// Without an ignored SIGPIPE a closed stdout would end the process inside a
// write, so a refused installation ends the call before anything is dispatched
// or written.
@(private)
process_with :: proc(d: Dispatch, tail: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	if d.install(d.user, SIGPIPE, &ignore) != 0 {
		return 1
	}
	if len(tail) > 0 && inspect_verb_of(tail[0]) != .None {
		return d.inspect(d.user, tail)
	}
	if len(tail) > 0 && write_verb_of(tail[0]) != .None {
		return d.write(d.user, tail)
	}
	return d.read(d.user, tail)
}

// `tail` is argv after "pdf". SIGPIPE is ignored so that a closed stdout is a
// write error and not a signal death. No other signal handler is installed:
// SIGINT and SIGTERM end the process by default action with nothing on stdout.
process_main :: proc(tail: []string) -> int {
	install :: proc(user: rawptr, sig: c.int, act: ^Sigaction) -> c.int {
		return c_sigaction(sig, act, nil)
	}
	inspect :: proc(user: rawptr, tail: []string) -> int {
		return execute_inspect(tail, real_inspect_host(), context.allocator)
	}
	write :: proc(user: rawptr, tail: []string) -> int {
		return execute_write(tail, real_write_host(), context.allocator)
	}
	read :: proc(user: rawptr, tail: []string) -> int {
		return execute(tail, real_host(), context.allocator)
	}
	return process_with({install = install, inspect = inspect, write = write, read = read}, tail)
}
