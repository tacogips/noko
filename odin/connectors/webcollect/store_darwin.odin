package webcollect

import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import libc "system:c"
foreign libc {
	@(private, link_name = "flock")
	collection_flock :: proc "c" (fd, operation: i32) -> i32 ---
	@(private, link_name = "mkdirat")
	collection_mkdirat :: proc "c" (parent: i32, name: cstring, mode: u16) -> i32 ---
}

@(private)
DIR_FLAGS :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}
@(private)
FILE_FLAGS :: posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
@(private)
WRITER :: cstring("writer")
@(private)
TRANSACTION :: cstring("transaction")
@(private)
SNAPSHOT :: cstring("snapshot")
@(private)
STAGE :: cstring("staging")

@(private)
mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
same :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private)
named :: proc(dir: i32, name: cstring, fd: i32, st: ^posix.stat_t) -> bool {
	current: posix.stat_t
	return posix.fstat(posix.FD(fd), st) == .OK &&
	       posix.fstatat(posix.FD(dir), name, &current, {.SYMLINK_NOFOLLOW}) == .OK &&
	       same(st^, current)
}

@(private)
private_file :: proc(st: posix.stat_t) -> bool {
	return mode(st) == 0o100600 && st.st_nlink == 1 && st.st_uid == posix.geteuid()
}

@(private)
close_fd :: proc(fd: i32) -> bool {
	return fd < 0 || posix.close(posix.FD(fd)) == .OK
}

@(private)
open_home :: proc(home: string, info: ^posix.stat_t) -> (i32, Decision) {
	if len(home) < 2 || len(home) > 1024 || home[0] != '/' || home[len(home)-1] == '/' {return -1, .Corrupt}
	cur := i32(posix.open("/", DIR_FLAGS))
	if cur < 0 {return -1, .Io}
	for start := 1; start < len(home); {
		n := strings.index_byte(home[start:], '/')
		if n < 0 {n = len(home) - start}
		part := home[start:start+n]
		name: [256]u8
		if n == 0 || n >= len(name) || part == "." || part == ".." || strings.index_byte(part, 0) >= 0 {
			_ = close_fd(cur)
			return -1, .Corrupt
		}
		copy(name[:], part)
		leaf := cstring(&name[0])
		next := i32(posix.openat(posix.FD(cur), leaf, DIR_FLAGS))
		valid := next >= 0 && named(cur, leaf, next, info) && (mode(info^) & 0o022) == 0 &&
		         (info.st_uid == 0 || info.st_uid == posix.geteuid())
		closed := close_fd(cur)
		if !valid || !closed {
			_ = close_fd(next)
			return -1, .Corrupt if !valid else .Io
		}
		cur = next
		start += n + 1
	}
	if info.st_uid != posix.geteuid() {
		_ = close_fd(cur)
		return -1, .Corrupt
	}
	return cur, .Ok
}

@(private)
open_area :: proc(o: ^Owner, create: bool, home_info, dir_info: ^posix.stat_t) -> (i32, Decision) {
	name: [33]u8
	copy(name[:], o.key)
	return open_private_area(o.home, {".noko-web-collection", "v1", cstring(&name[0])}, create, home_info, dir_info)
}

@(private)
open_private_area :: proc(home: string, parts: []cstring, create: bool, home_info, dir_info: ^posix.stat_t) -> (i32, Decision) {
	cur, result := open_home(home, home_info)
	if result != .Ok {return -1, result}
	for part in parts {
		fd := i32(posix.openat(posix.FD(cur), part, DIR_FLAGS))
		created := false
		if fd < 0 && posix.errno() == .ENOENT && create {
			created = collection_mkdirat(cur, part, 0o700) == 0
			if created || posix.errno() == .EEXIST {fd = i32(posix.openat(posix.FD(cur), part, DIR_FLAGS))}
		}
		st: Decision = .Ok if fd >= 0 else (.Missing if posix.errno() == .ENOENT else .Corrupt)
		if st == .Ok && (!named(cur, part, fd, dir_info) || mode(dir_info^) != 0o40700 ||
		                 dir_info.st_uid != posix.geteuid()) {st = .Corrupt}
		if st == .Ok && created && posix.fsync(posix.FD(cur)) != .OK {st = .Io}
		if !close_fd(cur) && st == .Ok {st = .Io}
		if st != .Ok {
			_ = close_fd(fd)
			return -1, st
		}
		cur = fd
	}
	return cur, .Ok
}

@(private)
open_lock :: proc(dir: i32, name: cstring, create: bool) -> (i32, Decision) {
	flags := FILE_FLAGS + {.RDWR}
	fd := i32(posix.openat(posix.FD(dir), name, flags))
	if fd < 0 && posix.errno() == .ENOENT && create {
		fd = i32(posix.openat(posix.FD(dir), name, flags + {.CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {
			if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK || posix.fsync(posix.FD(dir)) != .OK {
				_ = close_fd(fd)
				return -1, .Io
			}
		} else if posix.errno() == .EEXIST {
			fd = i32(posix.openat(posix.FD(dir), name, flags))
		}
	}
	st: posix.stat_t
	if fd < 0 || !named(dir, name, fd, &st) || !private_file(st) {
		_ = close_fd(fd)
		return -1, .Corrupt
	}
	return fd, .Ok
}

owner_open :: proc(o: ^Owner, home, key: string, source: Source, create, writer: bool) -> Decision {
	if !valid_key(key) || o.opened {return .Conflict}
	o.home, o.key, o.source = home, key, source
	o.dir, o.writer, o.transaction = -1, -1, -1
	o.opened = true
	h, d: posix.stat_t
	st: Decision
	o.dir, st = open_area(o, create, &h, &d)
	if st != .Ok {return st}
	o.binding = {home, key, u64(h.st_dev), u64(h.st_ino), u64(d.st_dev), u64(d.st_ino), u64(posix.geteuid())}
	// A visible snapshot can only have been installed after both lock
	// names existed. Never replace a lock that an earlier owner may hold.
	visible: posix.stat_t
	snapshot_status := posix.fstatat(posix.FD(o.dir), SNAPSHOT, &visible, {.SYMLINK_NOFOLLOW})
	create_locks := create && snapshot_status != .OK && posix.errno() == .ENOENT
	o.writer, st = open_lock(o.dir, WRITER, create_locks)
	if st != .Ok {return st}
	if writer {
		for _ in 0..<8 {
			if collection_flock(o.writer, 2 | 4) == 0 {
				o.writer_held = true
				break
			}
			if posix.errno() != .EINTR {
				return .Busy if posix.errno() == .EWOULDBLOCK else .Io
			}
		}
		if !o.writer_held {return .Io}
	}
	o.transaction, st = open_lock(o.dir, TRANSACTION, create_locks)
	return st
}

owner_close :: proc(o: ^Owner) -> Decision {
	if !o.opened {return .Ok}
	ok := close_fd(o.transaction)
	ok = close_fd(o.writer) && ok
	ok = close_fd(o.dir) && ok
	changed := o.changed
	o^ = {}
	if ok {return .Ok}
	return .Uncertain if changed else .Io
}

@(private)
still_owned :: proc(o: ^Owner) -> Decision {
	h, d, a, b: posix.stat_t
	again, st := open_area(o, false, &h, &d)
	if st != .Ok {return .Corrupt}
	ok := u64(h.st_dev) == o.binding.home_dev && u64(h.st_ino) == o.binding.home_ino &&
	      u64(d.st_dev) == o.binding.dir_dev && u64(d.st_ino) == o.binding.dir_ino &&
	      named(o.dir, WRITER, o.writer, &a) && private_file(a) && a.st_size >= 0 && a.st_size <= 1 &&
	      named(o.dir, TRANSACTION, o.transaction, &b) && private_file(b) && b.st_size == 0
	closed := close_fd(again)
	if !ok {return .Corrupt}
	return .Ok if closed else .Io
}

lock :: proc(o: ^Owner, end: time.Tick) -> Decision {
	if o.transaction < 0 || o.transaction_held {return .Conflict}
	for {
		left := time.tick_diff(time.tick_now(), end)
		if left <= 0 {return .Busy}
		if collection_flock(o.transaction, 2 | 4) == 0 {
			o.transaction_held = true
			o.loaded = false
			return still_owned(o)
		}
		#partial switch posix.errno() {
		case .EINTR:
		case .EWOULDBLOCK: time.sleep(min(left, 2 * time.Millisecond))
		case: return .Io
		}
	}
}

unlock :: proc(o: ^Owner) -> Decision {
	if !o.transaction_held {return .Ok}
	if collection_flock(o.transaction, 8) != 0 {return .Uncertain if o.changed else .Io}
	o.transaction_held = false
	o.loaded = false
	return .Ok
}

@(private)
full_sync :: proc(fd: i32) -> bool {
	// Darwin F_FULLFSYNC flushes through the underlying device cache.
	return posix.fsync(posix.FD(fd)) == .OK &&
	       posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0
}

@(private)
read_to_eof :: proc(fd: i32, data: []u8) -> int {
	n, interrupts := 0, 0
	for n < len(data) {
		got := int(posix.read(posix.FD(fd), raw_data(data[n:]), uint(len(data)) - uint(n)))
		if got == 0 {break}
		if got < 0 {
			if posix.errno() != .EINTR || interrupts >= 8 {return -1}
			interrupts += 1
			continue
		}
		n += got
		interrupts = 0
	}
	return n
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	n, interrupts := 0, 0
	for n < len(data) {
		put := int(posix.write(posix.FD(fd), raw_data(data[n:]), uint(len(data)) - uint(n)))
		if put <= 0 {
			if put == 0 || posix.errno() != .EINTR || interrupts >= 8 {return false}
			interrupts += 1
			continue
		}
		n += put
		interrupts = 0
	}
	return true
}

load :: proc(o: ^Owner, s: ^State) -> Decision {
	if !o.transaction_held {return .Conflict}
	o.loaded = false
	marker: [2]u8
	if posix.lseek(posix.FD(o.writer), 0, .SET) != 0 {return .Io}
	n := read_to_eof(o.writer, marker[:])
	if n < 0 {return .Io}
	if n > 1 || (n == 1 && marker[0] != 1) {return .Corrupt}
	o.marked = n == 1
	fd := i32(posix.openat(posix.FD(o.dir), SNAPSHOT, FILE_FLAGS))
	if fd < 0 {
		if posix.errno() != .ENOENT || o.marked {return .Corrupt}
		o.present = false
		o.loaded = true
		return .Missing
	}
	st := Decision.Corrupt
	f: posix.stat_t
	if named(o.dir, SNAPSHOT, fd, &f) && private_file(f) && f.st_size > 0 && f.st_size <= SNAPSHOT_LIMIT {
		got := read_to_eof(fd, o.buffer[:])
		if got == int(f.st_size) {
			st = decode(o.buffer[:got], o.binding, o.source, s)
			if st == .Ok && (!validate(s, &o.replay, &o.next, &o.page, o.source) ||
			   (!o.marked && (s.requests != 0 || (s.phase != .Ready && s.phase != .Stopped)))) {st = .Corrupt}
		}
	}
	if !close_fd(fd) && st == .Ok {st = .Io}
	if st == .Ok {
		if posix.fsync(posix.FD(o.dir)) != .OK {return .Uncertain}
		o.present, o.loaded = true, true
		o.expected_dev, o.expected_ino = u64(f.st_dev), u64(f.st_ino)
	}
	return st
}

mark :: proc(o: ^Owner) -> Decision {
	if !o.transaction_held || !o.loaded || !o.present {return .Conflict}
	if o.marked {return .Ok if full_sync(o.writer) else .Uncertain}
	marker := [1]u8{1}
	if posix.lseek(posix.FD(o.writer), 0, .SET) != 0 ||
	   !write_all(o.writer, marker[:]) || !full_sync(o.writer) {return .Uncertain}
	o.marked = true
	return .Ok
}

@(private)
remove_stage :: proc(o: ^Owner) -> Decision {
	st: posix.stat_t
	if posix.fstatat(posix.FD(o.dir), STAGE, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return .Ok if posix.errno() == .ENOENT else .Io
	}
	if !private_file(st) || st.st_size < 0 || st.st_size > SNAPSHOT_LIMIT {return .Corrupt}
	return .Ok if posix.unlinkat(posix.FD(o.dir), STAGE, {}) == .OK else .Io
}

@(private)
unchanged :: proc(o: ^Owner) -> bool {
	st: posix.stat_t
	if posix.fstatat(posix.FD(o.dir), SNAPSHOT, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return !o.present && posix.errno() == .ENOENT
	}
	return o.present && private_file(st) && o.expected_dev == u64(st.st_dev) && o.expected_ino == u64(st.st_ino)
}

@(private)
reach :: proc(h: Observer, point: Point, committing: bool) -> bool {
	return h.probe == nil || h.probe(h.data, point, committing)
}

save :: proc(o: ^Owner, s: ^State, observer: Observer, committing := false) -> Decision {
	if !o.transaction_held || !o.loaded {return .Conflict}
	if !reach(observer, .Before_Stage, committing) {return .Io}
	if st := remove_stage(o); st != .Ok {return st}
	count := s.count
	when MUTANT == "collect_frontier_first" {
		if committing {s.count = 0}
	}
	data := encode(o.buffer[:SNAPSHOT_LIMIT], o.binding, o.source, s)
	s.count = count
	if len(data) == 0 {return .Corrupt}
	fd := i32(posix.openat(posix.FD(o.dir), STAGE, FILE_FLAGS + {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Io}
	file: posix.stat_t
	result := Decision.Io
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK &&
	   named(o.dir, STAGE, fd, &file) && private_file(file) {
		half := len(data) / 2
		if write_all(fd, data[:half]) && reach(observer, .After_Partial_Write, committing) &&
		   write_all(fd, data[half:]) && reach(observer, .Before_File_Sync, committing) && full_sync(fd) {
			result = .Ok
		}
	}
	if !close_fd(fd) || result != .Ok {return .Io}
	if !reach(observer, .Before_Rename, committing) {return .Io}
	stage: posix.stat_t
	if still_owned(o) != .Ok || !unchanged(o) ||
	   posix.fstatat(posix.FD(o.dir), STAGE, &stage, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !same(stage, file) || !private_file(stage) || stage.st_size != posix.off_t(len(data)) {return .Conflict}
	if observer.permit != nil && !observer.permit(observer.data) {return .Expired}
	if posix.renameat(posix.FD(o.dir), STAGE, posix.FD(o.dir), SNAPSHOT) != .OK {return .Uncertain}
	o.changed = true
	o.present = true
	o.expected_dev, o.expected_ino = u64(file.st_dev), u64(file.st_ino)
	if !reach(observer, .After_Rename, committing) || posix.fsync(posix.FD(o.dir)) != .OK ||
	   !reach(observer, .After_Sync, committing) {return .Uncertain}
	return .Ok
}
