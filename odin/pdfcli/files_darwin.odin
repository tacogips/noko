#+build darwin
package pdfcli

// The descriptor calls of the file operations, replaceable by a test, and the
// bounded operations built on them. An interrupted call is tried HOST_TRIES
// times in a row. A close is tried once: after a failure the state of the
// descriptor is unspecified.

import "core:c"
import "core:mem"
import "../pdfinspect"

@(private) HOST_TRIES :: 16

// 8-byte aligned `struct stat` storage.
@(private)
Stat_Words :: [STAT_BYTES / 8]u64

// Every err is 0 on success and the errno otherwise. Pointer arguments are
// borrowed for the call.
@(private)
File_Calls :: struct {
	// lifetime: the caller of the operation owns `user` and outlives the call.
	user:  rawptr,
	open:  proc(user: rawptr, path: cstring, flags: c.int) -> (fd: c.int, err: c.int),
	stat:  proc(user: rawptr, fd: c.int, st: ^Stat_Words) -> (err: c.int),
	read:  proc(user: rawptr, fd: c.int, dst: []u8) -> (n: int, err: c.int),
	close: proc(user: rawptr, fd: c.int) -> (err: c.int),
	sync:  proc(user: rawptr, fd: c.int) -> (err: c.int),
}

@(private)
open_bounded :: proc(files: File_Calls, path: cstring, flags: c.int) -> (fd: c.int, err: c.int) {
	for _ in 0 ..< HOST_TRIES {
		fd, err = files.open(files.user, path, flags)
		if err != EINTR {
			break
		}
	}
	return
}

// Any failure other than EINTR (EBADF included) is returned for the caller to
// distinguish.
@(private)
stat_bounded :: proc(files: File_Calls, fd: c.int, st: ^Stat_Words) -> (err: c.int) {
	for _ in 0 ..< HOST_TRIES {
		err = files.stat(files.user, fd, st)
		if err != EINTR {
			break
		}
	}
	return
}

@(private)
sync_bounded :: proc(files: File_Calls, fd: c.int) -> pdfinspect.Fs_Err {
	for _ in 0 ..< HOST_TRIES {
		err := files.sync(files.user, fd)
		if err == 0 {
			return .None
		}
		if err != EINTR {
			break
		}
	}
	return .Io
}

@(private)
open_dir_with :: proc(files: File_Calls, path: string) -> (fd: i32, err: pdfinspect.Fs_Err) {
	pbuf: [MAX_PATH_BYTES + 1]u8
	cpath, ok := write_cpath(pbuf[:], path)
	if !ok {
		return -1, .Denied
	}
	got, e := open_bounded(files, cpath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	if e != 0 {
		return -1, .Missing if e == E_NOENT else .Denied
	}
	return i32(got), .None
}

// The file is closed before anything is published. A close that fails after a
// complete read releases the buffer; an earlier failure is kept.
@(private)
snapshot_with :: proc(files: File_Calls, path: string, a: mem.Allocator) -> Snapshot {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {
		return Snapshot{status = .Open_Failed}
	}
	pbuf: [MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	pbuf[len(path)] = 0
	cpath := cstring(raw_data(pbuf[:]))

	fd, err := open_bounded(files, cpath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY | O_CLOEXEC)
	if err != 0 {
		return Snapshot{status = .Not_Regular if err == ELOOP else .Open_Failed}
	}
	snap := read_snapshot(files, fd, a)
	if files.close(files.user, fd) != 0 && snap.status == .Ok {
		delete(snap.backing, a)
		return Snapshot{status = .Read_Failed}
	}
	return snap
}

// Reads the whole of an open descriptor, which the caller closes.
@(private)
read_snapshot :: proc(files: File_Calls, fd: c.int, a: mem.Allocator) -> Snapshot {
	st: Stat_Words
	if stat_bounded(files, fd, &st) != 0 {
		return Snapshot{status = .Open_Failed}
	}
	// st_mode (u16 at offset 4) is the high half of word 0 and st_size (i64 at
	// offset 96) is word 12, little endian.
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
	buf, aerr := make([]u8, want + 1, a)
	if aerr != nil {
		return Snapshot{status = .No_Memory}
	}
	total, interrupted := 0, 0
	for total < want + 1 {
		chunk := min(READ_CHUNK, want + 1 - total)
		got, err := files.read(files.user, fd, buf[total:total + chunk])
		if got > 0 {
			total += got
			interrupted = 0
			continue
		}
		if got == 0 {
			break
		}
		if err == EINTR {
			interrupted += 1
			if interrupted < HOST_TRIES {
				continue
			}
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

@(private)
real_file_calls :: proc() -> File_Calls {
	open :: proc(user: rawptr, path: cstring, flags: c.int) -> (c.int, c.int) {
		fd := c_open(path, flags)
		return fd, c_errno_loc()^ if fd < 0 else 0
	}
	stat :: proc(user: rawptr, fd: c.int, st: ^Stat_Words) -> c.int {
		return c_errno_loc()^ if c_fstat(fd, raw_data(st[:])) != 0 else 0
	}
	read :: proc(user: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
		n := c_read(fd, raw_data(dst), uint(len(dst)))
		return n, c_errno_loc()^ if n < 0 else 0
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		return c_errno_loc()^ if c_close(fd) != 0 else 0
	}
	sync :: proc(user: rawptr, fd: c.int) -> c.int {
		return c_errno_loc()^ if c_fsync(fd) != 0 else 0
	}
	return File_Calls{open = open, stat = stat, read = read, close = close, sync = sync}
}
