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
// An interrupted open, fstat, fstatfs or read is tried HOST_TRIES times in a
// row. The descriptor is closed exactly once; a close that fails after a
// complete read refuses the snapshot.
//
// A refused SIGPIPE installation ends the process entry before any read or
// write.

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
@(private) SIGPIPE    :: 13
@(private) SIG_IGN    :: uintptr(1)
@(private) O_NOFOLLOW :: 0x0100
@(private) MNT_LOCAL :: 0x00001000
@(private) STATFS_BYTES :: 2176

// Darwin 64-bit `struct stat` is 144 bytes; st_mode is a u16 at offset 4.
@(private) STAT_BYTES :: 144
@(private) HOST_TRIES :: 16

// 8-byte aligned `struct stat` and `struct statfs` storage.
@(private)
Stat_Words :: [STAT_BYTES / 8]u64
@(private)
Statfs_Words :: [STATFS_BYTES / 8]u64

// The descriptor calls of a snapshot, replaceable by a test. Every err is 0 on
// success and the errno otherwise. Pointer arguments are borrowed for the call.
@(private)
File_Calls :: struct {
	// lifetime: the caller of snapshot_with owns `user` and outlives the call.
	user:   rawptr,
	open:   proc(user: rawptr, path: cstring, flags: c.int) -> (fd: c.int, err: c.int),
	stat:   proc(user: rawptr, fd: c.int, st: ^Stat_Words) -> (err: c.int),
	statfs: proc(user: rawptr, fd: c.int, fs: ^Statfs_Words) -> (err: c.int),
	read:   proc(user: rawptr, fd: c.int, dst: []u8) -> (n: int, err: c.int),
	close:  proc(user: rawptr, fd: c.int) -> (err: c.int),
}

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	// core:sys/posix declares `open` with other types; the NOCANCEL variant is
	// the same call. O_CREAT is never passed, so no mode argument is declared.
	@(private, link_name = "open$NOCANCEL")
	c_open :: proc(path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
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
	return snapshot_with(real_file_calls(), path, a, false)
}

@(private)
host_snapshot_strict :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return snapshot_with(real_file_calls(), path, a, true)
}

@(private)
real_file_calls :: proc() -> File_Calls {
	open :: proc(user: rawptr, path: cstring, flags: c.int) -> (c.int, c.int) {
		fd := c_open(path, flags)
		return fd, c_errno_loc()^ if fd < 0 else 0
	}
	stat :: proc(user: rawptr, fd: c.int, st: ^Stat_Words) -> c.int {
		return c_errno_loc()^ if c_fstat(fd, raw_data(st[:])) != 0 else 0
	}
	statfs :: proc(user: rawptr, fd: c.int, fs: ^Statfs_Words) -> c.int {
		return c_errno_loc()^ if c_fstatfs(fd, raw_data(fs[:])) != 0 else 0
	}
	read :: proc(user: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
		n := c_read(fd, raw_data(dst), uint(len(dst)))
		return n, c_errno_loc()^ if n < 0 else 0
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		return c_errno_loc()^ if c_close(fd) != 0 else 0
	}
	return File_Calls{open = open, stat = stat, statfs = statfs, read = read, close = close}
}

// The descriptor is closed before anything is handed over. A close that fails
// after a complete read wipes and frees the buffer; an earlier failure is kept.
@(private)
snapshot_with :: proc(files: File_Calls, path: string, a: mem.Allocator, strict: bool) -> Snapshot {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {
		return Snapshot{status = .Io}
	}
	pbuf: [MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	cpath := cstring(raw_data(pbuf[:]))

	flags: c.int = O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC
	if strict { flags |= O_NOFOLLOW }
	fd, err: c.int
	for _ in 0 ..< HOST_TRIES {
		fd, err = files.open(files.user, cpath, flags)
		if err != EINTR { break }
	}
	if err != 0 { return Snapshot{status = .Io} }
	snap := read_snapshot(files, fd, a, strict)
	if files.close(files.user, fd) != 0 && snap.status == .Ok {
		release_snapshot(snap, a)
		return Snapshot{status = .Io}
	}
	return snap
}

// Reads the whole of an open descriptor, which the caller closes.
@(private)
read_snapshot :: proc(files: File_Calls, fd: c.int, a: mem.Allocator, strict: bool) -> Snapshot {
	st: Stat_Words // st_mode is the high half of word 0
	err: c.int
	for _ in 0 ..< HOST_TRIES {
		err = files.stat(files.user, fd, &st)
		if err != EINTR { break }
	}
	if err != 0 { return Snapshot{status = .Io} }
	if u32((st[0] >> 32) & 0xFFFF) & S_IFMT != S_IFREG {
		return Snapshot{status = .Io}
	}
	if strict {
		fs: Statfs_Words // f_flags is the u32 at byte offset 64
		for _ in 0 ..< HOST_TRIES {
			err = files.statfs(files.user, fd, &fs)
			if err != EINTR { break }
		}
		if err != 0 || u32(fs[8] & 0xFFFFFFFF) & MNT_LOCAL == 0 { return Snapshot{status = .Io} }
	}

	buf, aerr := make([]u8, MAX_INPUT_BYTES + 1, a)
	if aerr != nil { return Snapshot{status = .Out_Of_Memory} }
	total, interrupted := 0, 0
	for total < len(buf) {
		got, e := files.read(files.user, fd, buf[total:])
		if got > 0 {
			total += got
			interrupted = 0
			continue
		}
		if got == 0 { break }
		if e == EINTR {
			interrupted += 1
			if interrupted < HOST_TRIES { continue }
		}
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

// The bounded descriptor writer of the composing command: all bytes or false.
// It is injected so this package does not depend on the one that owns it.
Descriptor_Write :: proc(fd: i32, data: string) -> bool

@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	write := (^Descriptor_Write)(ctx)^
	return write(2 if stream == .Err else 1, data)
}

// The signal installation of the entry, replaceable by a test.
@(private)
Installer :: struct {
	// lifetime: the caller of process_with owns `user` and outlives the call.
	user:    rawptr,
	// 0 on success. `act` is borrowed for the call.
	install: proc(user: rawptr, sig: c.int, act: ^Sigaction) -> c.int,
}

// Without an ignored SIGPIPE a closed stdout would end the process inside a
// write, so a refused installation ends the call before any read or write.
@(private)
process_with :: proc(installer: Installer, host: Host, tail: []string, a: mem.Allocator) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	if installer.install(installer.user, SIGPIPE, &ignore) != 0 {
		return 1
	}
	return execute(host, tail, a)
}

// Entry for `noko workflow ...`; `tail` is argv after `workflow`.
process_main :: proc(tail: []string, write: Descriptor_Write) -> int {
	install :: proc(user: rawptr, sig: c.int, act: ^Sigaction) -> c.int {
		return c_sigaction(sig, act, nil)
	}
	// lifetime: writer lives in this frame and the host is used only by execute.
	writer := write
	host := Host{ctx = &writer, snapshot = host_snapshot, snapshot_strict = host_snapshot_strict, write = host_write}
	return process_with({install = install}, host, tail, context.allocator)
}
