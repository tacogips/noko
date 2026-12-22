#+build darwin
// Private read-only descriptor operations. No procedure here creates, writes,
// renames or removes anything.
package doctorstorage_local

import ds ".."
import "core:sys/posix"

foreign import ds_libc "system:c"

@(default_calling_convention = "c")
foreign ds_libc {
	@(private, link_name = "__error")
	ds_errno :: proc() -> ^i32 ---
}

// Fault injection exists only in builds that define DOCTORSTORAGE_FAULTS.
FAULTS :: #config(DOCTORSTORAGE_FAULTS, false)

when FAULTS {
	// Fail enumeration of the directory named fault_interrupt_dir after
	// fault_interrupt_after entries, and fail the stat of fault_stat_name.
	fault_interrupt_dir: string
	fault_interrupt_after: int
	fault_stat_name: string
}

@(private)
EPERM :: 1
@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EACCES :: 13
@(private)
ENOTDIR :: 20
@(private)
ELOOP :: 62

@(private)
Stat :: struct {
	dev, ino, size, links: u64,
	uid, mode:             u32,
	kind:                  ds.Kind,
	regular:               bool,
}

@(private)
Cname :: struct {
	buf: [1024]u8,
}

@(private)
cname :: proc(c: ^Cname, name: string) -> bool {
	if len(name) == 0 || len(name) >= len(c.buf) {return false}
	n := copy(c.buf[:], name)
	c.buf[n] = 0
	return true
}

@(private)
cptr :: proc(c: ^Cname) -> cstring {
	return cstring(&c.buf[0])
}

@(private)
last_errno :: proc() -> i32 {
	return ds_errno()^
}

@(private)
errno_reason :: proc(code: i32) -> ds.Reason {
	switch code {
	case ENOENT: return .Absent
	case EACCES, EPERM: return .Inaccessible
	case ENOTDIR: return .Wrong_Type
	case ELOOP: return .Refused_Link
	}
	return .Read_Failed
}

@(private)
stat_of :: proc(s: posix.stat_t) -> Stat {
	mode := u32(transmute(posix._mode_t)s.st_mode)
	kind := ds.Kind.Other
	switch mode & 0o170000 {
	case 0o040000: kind = .Directory
	case 0o120000: kind = .Link
	}
	return Stat{
		dev = u64(u32(s.st_dev)),
		ino = u64(s.st_ino),
		size = u64(max(s.st_size, 0)),
		links = u64(s.st_nlink),
		uid = u32(s.st_uid),
		mode = mode,
		kind = kind,
		regular = mode & 0o170000 == 0o100000,
	}
}

// code is zero on success.
@(private)
stat_at :: proc(dir: i32, name: cstring, follow: bool) -> (result: Stat, code: i32) {
	for _ in 0 ..< 16 {
		s: posix.stat_t
		ok: bool
		if follow {
			ok = posix.fstatat(posix.FD(dir), name, &s, {}) == .OK
		} else {
			ok = posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK
		}
		if ok {return stat_of(s), 0}
		code = last_errno()
		if code != EINTR {return {}, code}
	}
	return {}, code
}

@(private)
stat_fd :: proc(fd: i32) -> (Stat, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return stat_of(s), true
}

@(private)
owned_private :: proc(s: Stat, permissions: u32) -> bool {
	return s.uid == u32(posix.geteuid()) && s.mode & 0o7777 == permissions
}

@(private)
open_slash :: proc() -> i32 {
	return i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

@(private)
open_dir_at :: proc(parent: i32, name: cstring) -> i32 {
	return i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

@(private)
open_file_at :: proc(parent: i32, name: cstring) -> i32 {
	return i32(posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
read_all :: proc(fd: i32, dst: []u8) -> (int, bool) {
	done, interrupted := 0, 0
	for done < len(dst) {
		want: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), uint(want))
		if n < 0 {
			if last_errno() != EINTR || interrupted >= 16 {return done, false}
			interrupted += 1
			continue
		}
		if n == 0 {break}
		done += int(n)
	}
	return done, true
}

@(private)
Dir_Iter :: struct {
	handle: posix.DIR,
}

// The iterator owns a duplicate. The caller keeps fd for openat.
@(private)
dir_iter_open :: proc(fd: i32) -> (Dir_Iter, bool) {
	dup := posix.dup(posix.FD(fd))
	if dup < 0 {return {}, false}
	handle := posix.fdopendir(dup)
	if handle == nil {
		posix.close(dup)
		return {}, false
	}
	return Dir_Iter{handle}, true
}

@(private)
dir_iter_close :: proc(it: ^Dir_Iter) {
	_ = posix.closedir(it.handle)
}

// The returned name borrows the iterator until the next call.
@(private)
dir_iter_next :: proc(it: ^Dir_Iter, label: string, kept: int) -> (name: string, more, failed: bool) {
	when FAULTS {
		if fault_interrupt_dir != "" && label == fault_interrupt_dir && kept >= fault_interrupt_after {
			return "", false, true
		}
	}
	ds_errno()^ = 0
	entry := posix.readdir(it.handle)
	if entry == nil {return "", false, ds_errno()^ != 0}
	return string(cstring(rawptr(&entry.d_name[0]))), true, false
}

@(private)
stat_fault :: proc(name: string) -> bool {
	when FAULTS {
		return fault_stat_name != "" && name == fault_stat_name
	} else {
		return false
	}
}

@(private)
regular_file :: proc(dir, name: string) -> bool {
	buf: [1024]u8
	if len(dir) + 1 + len(name) >= len(buf) {return false}
	n := copy(buf[:], dir)
	buf[n] = '/'
	n += 1
	n += copy(buf[n:], name)
	s: posix.stat_t
	if posix.stat(cstring(&buf[0]), &s) != .OK {return false}
	return stat_of(s).regular
}
