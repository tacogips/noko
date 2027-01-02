#+build darwin
package hookcli

// The private journal at <root>/hooks/captures.jsonl. Every component is opened
// by descriptor without following links. Unsafe objects are refused and never
// repaired. Writers hold an exclusive advisory lock. This assumes cooperating
// writers and stable private parents. No crash recovery or exactly-once retry
// is claimed.

import agenthook "../agenthook"
import "core:c"
import "core:sys/posix"
import "core:time"

foreign import hk_libc "system:c"

@(default_calling_convention = "c")
foreign hk_libc {
	@(private, link_name = "__error")
	hk_errno :: proc() -> ^i32 ---
	@(private, link_name = "openat")
	hk_openat :: proc(dir: i32, path: cstring, flags: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "fcntl")
	hk_fcntl :: proc(fd: i32, cmd: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "flock")
	hk_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private) AT_FDCWD    :: -2
@(private) O_RDONLY    :: 0x0
@(private) O_RDWR      :: 0x2
@(private) O_NONBLOCK  :: 0x4
@(private) O_NOFOLLOW  :: 0x100
@(private) O_CREAT     :: 0x200
@(private) O_EXCL      :: 0x800
@(private) O_NOCTTY    :: 0x20000
@(private) O_DIRECTORY :: 0x100000
@(private) O_CLOEXEC   :: 0x1000000
@(private) LOCK_EX     :: 2
@(private) LOCK_NB     :: 4
@(private) F_FULLFSYNC :: 51
@(private) EINTR       :: 4
@(private) EEXIST      :: 17
@(private) EAGAIN      :: 35

@(private) MAX_ROOT_BYTES :: 1000
@(private) MAX_COMPONENT  :: 255
@(private) LOCK_ATTEMPTS  :: 40
@(private) LOCK_PAUSE     :: 25 * time.Millisecond

// Test-only failure points. The zero value injects nothing.
@(private)
Faults :: struct {
	cut_write:     int, // write only this many bytes, then fail
	fail_sync:     bool,
	fail_restore:  bool,
	fail_dir_sync: bool,
}

// Appends one complete line. Confirmed means the bytes and both directory
// entries are durable. Refused means the earlier bytes are unchanged and
// durable. Uncertain means neither can be promised.
append_capture :: proc(root: string, line: []u8) -> agenthook.Sink_Result {
	return append_with(root, line, Faults{})
}

@(private)
append_with :: proc(root: string, line: []u8, faults: Faults) -> agenthook.Sink_Result {
	if !agenthook.admits(u64(len(line)), 0) || line[len(line) - 1] != '\n' {
		return .Refused
	}
	root_fd := open_root(root)
	if root_fd < 0 {
		return .Refused
	}
	defer posix.close(posix.FD(root_fd))
	hooks := open_hooks(root_fd)
	if hooks < 0 {
		return .Refused
	}
	defer posix.close(posix.FD(hooks))
	fd := open_journal(hooks)
	if fd < 0 {
		return .Refused
	}
	// Closing the descriptor releases the lock.
	defer posix.close(posix.FD(fd))
	if _, ok := journal_size(fd); !ok {
		return .Refused
	}
	if !lock_journal(fd) {
		return .Refused
	}
	// Under the lock: the names still lead to the held objects.
	size, safe := journal_size(fd)
	if !safe || !same_entry(hooks, "captures.jsonl", fd) || !same_entry(root_fd, "hooks", hooks) {
		return .Refused
	}
	if !agenthook.admits(u64(len(line)), u64(size)) {
		return .Refused
	}
	if size > 0 {
		last: u8
		if posix.pread(posix.FD(fd), &last, 1, posix.off_t(size - 1)) != 1 || last != '\n' {
			return .Refused
		}
	}
	if faults.fail_dir_sync || posix.fsync(posix.FD(hooks)) != .OK || posix.fsync(posix.FD(root_fd)) != .OK {
		return .Uncertain
	}
	written := write_line(fd, size, line, faults.cut_write)
	synced := written && !faults.fail_sync && sync_file(fd)
	restored := false
	if !written || !synced {
		restored = !faults.fail_restore && posix.ftruncate(posix.FD(fd), posix.off_t(size)) == .OK && sync_file(fd)
	}
	return agenthook.commit_result(written, synced, restored)
}

@(private)
owned_private_dir :: proc(fd: i32) -> bool {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {
		return false
	}
	mode := transmute(u16)s.st_mode
	return posix.S_ISDIR(s.st_mode) && s.st_uid == posix.geteuid() && mode & 0o7777 == 0o700
}

@(private)
open_dir_at :: proc(dir: i32, name: string) -> i32 {
	if len(name) == 0 || len(name) > MAX_COMPONENT || name == "." || name == ".." {
		return -1
	}
	buf: [MAX_COMPONENT + 1]u8
	copy(buf[:], name)
	return hk_openat(dir, cstring(&buf[0]), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
}

// Walks an absolute path from "/". Empty, dot and dot-dot components, NUL and
// symlinks are refused. The final directory must be owned and exactly 0700.
@(private)
open_root :: proc(path: string) -> i32 {
	if len(path) < 2 || len(path) > MAX_ROOT_BYTES || path[0] != '/' || path[len(path) - 1] == '/' {
		return -1
	}
	for k in 0 ..< len(path) {
		if path[k] == 0 {
			return -1
		}
	}
	current := hk_openat(AT_FDCWD, "/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	start := 1
	for k in 1 ..= len(path) {
		if current < 0 {
			return -1
		}
		if k != len(path) && path[k] != '/' {
			continue
		}
		child := open_dir_at(current, path[start:k])
		posix.close(posix.FD(current))
		current = child
		start = k + 1
	}
	if current < 0 {
		return -1
	}
	if !owned_private_dir(current) {
		posix.close(posix.FD(current))
		return -1
	}
	return current
}

@(private)
open_hooks :: proc(root_fd: i32) -> i32 {
	created := posix.mkdirat(posix.FD(root_fd), "hooks", transmute(posix.mode_t)u16(0o700)) == .OK
	if !created && hk_errno()^ != EEXIST {
		return -1
	}
	fd := open_dir_at(root_fd, "hooks")
	if fd < 0 {
		return -1
	}
	// Only a directory made by this call has its mode set.
	if (created && posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o700)) != .OK) || !owned_private_dir(fd) {
		posix.close(posix.FD(fd))
		return -1
	}
	return fd
}

@(private)
open_journal :: proc(hooks: i32) -> i32 {
	flags: i32 = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY
	fd := hk_openat(hooks, "captures.jsonl", flags | O_CREAT | O_EXCL, i32(0o600))
	if fd >= 0 {
		if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {
			posix.close(posix.FD(fd))
			return -1
		}
		return fd
	}
	if hk_errno()^ != EEXIST {
		return -1
	}
	return hk_openat(hooks, "captures.jsonl", flags)
}

// Size of an owned, regular, single-link 0600 file.
@(private)
journal_size :: proc(fd: i32) -> (size: i64, ok: bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {
		return 0, false
	}
	mode := transmute(u16)s.st_mode
	if !posix.S_ISREG(s.st_mode) || s.st_uid != posix.geteuid() || mode & 0o7777 != 0o600 ||
	   s.st_nlink != 1 || s.st_size < 0 {
		return 0, false
	}
	return i64(s.st_size), true
}

@(private)
same_entry :: proc(dir: i32, name: cstring, fd: i32) -> bool {
	held, entry: posix.stat_t
	if posix.fstat(posix.FD(fd), &held) != .OK {
		return false
	}
	if posix.fstatat(posix.FD(dir), name, &entry, {.SYMLINK_NOFOLLOW}) != .OK {
		return false
	}
	return held.st_dev == entry.st_dev && held.st_ino == entry.st_ino
}

@(private)
lock_journal :: proc(fd: i32) -> bool {
	for _ in 0 ..< LOCK_ATTEMPTS {
		if hk_flock(fd, LOCK_EX | LOCK_NB) == 0 {
			return true
		}
		time.sleep(LOCK_PAUSE)
	}
	return false
}

@(private)
write_line :: proc(fd: i32, old: i64, line: []u8, cut: int) -> bool {
	if posix.lseek(posix.FD(fd), posix.off_t(old), .SET) < 0 {
		return false
	}
	data := line
	if cut > 0 && cut < len(line) {
		data = line[:cut]
	}
	done, interrupted := 0, 0
	for done < len(data) {
		remaining := len(data) - done
		n := int(posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(uint(remaining))))
		if n < 0 && hk_errno()^ == EINTR && interrupted < 64 {
			interrupted += 1
			continue
		}
		if n <= 0 || n > remaining {
			return false
		}
		done += n
	}
	return cut <= 0
}

@(private)
sync_file :: proc(fd: i32) -> bool {
	return hk_fcntl(fd, F_FULLFSYNC) == 0 || posix.fsync(posix.FD(fd)) == .OK
}
