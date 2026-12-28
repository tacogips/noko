#+build darwin
package webcollect

import "core:sys/posix"
import "core:time"

@(private)
RULE_FILE :: cstring("rule")

@(private)
strategy_directory :: proc(home, key: string, create: bool, read: ^Strategy_Read) -> (i32, Decision) {
	if !valid_key(key) {return -1, .Invalid}
	name: [33]u8
	copy(name[:], key)
	h, d: posix.stat_t
	fd, st := open_private_area(home, {".noko-web-strategies", "v1", cstring(&name[0])}, create, &h, &d)
	read.home_dev, read.home_ino = u64(h.st_dev), u64(h.st_ino)
	if st == .Ok {read.dir_dev, read.dir_ino = u64(d.st_dev), u64(d.st_ino)}
	return fd, st
}

@(private)
record_stamp :: proc(st: posix.stat_t) -> [4]i64 {
	return {i64(st.st_mtim.tv_sec), i64(st.st_mtim.tv_nsec), i64(st.st_ctim.tv_sec), i64(st.st_ctim.tv_nsec)}
}

// Opened record identity, plus a complete bounded read into the caller buffer.
@(private)
private_read :: proc(dir: i32, name: cstring, buffer: []u8, file: ^posix.stat_t) -> (int, Decision) {
	fd := i32(posix.openat(posix.FD(dir), name, FILE_FLAGS))
	if fd < 0 {return 0, .Missing if posix.errno() == .ENOENT else .Corrupt}
	n := 0
	st := Decision.Corrupt
	if named(dir, name, fd, file) && private_file(file^) && file.st_size > 0 &&
	   file.st_size < posix.off_t(len(buffer)) {
		n = read_to_eof(fd, buffer)
		after: posix.stat_t
		if n == int(file.st_size) && named(dir, name, fd, &after) &&
		   same(file^, after) && private_file(after) && after.st_size == file.st_size &&
		   record_stamp(file^) == record_stamp(after) {
			st = .Ok
		} else if n < 0 {
			st = .Io
		}
	}
	if !close_fd(fd) {st = .Io}
	return n, st
}

@(private)
read_rule :: proc(dir: i32, key, source: string, read: ^Strategy_Read) -> (Strategy, Decision) {
	file: posix.stat_t
	n, st := private_read(dir, RULE_FILE, read.data[:], &file)
	if st != .Ok {return {}, st}
	rule, decoded := strategy_decode(read.data[:n], read, key)
	if decoded != .Ok {return {}, decoded}
	if rule.source != source {return {}, .Conflict}
	read.present = true
	read.file_dev, read.file_ino, read.revision = u64(file.st_dev), u64(file.st_ino), rule.revision
	read.record_stamp = record_stamp(file)
	copy(read.record_checksum[:], read.data[n - len(read.record_checksum):n])
	return rule, .Ok
}

// Source is the normalized HTTPS address admitted by the command.
strategy_read :: proc(home, key, source: string, read: ^Strategy_Read) -> (Strategy, Decision) {
	read^ = {}
	dir, st := strategy_directory(home, key, false, read)
	if st == .Missing {
		read.checked = true
		return {}, st
	}
	if st != .Ok {return {}, st}
	rule, loaded := read_rule(dir, key, source, read)
	again: Strategy_Read
	reopened, checked := strategy_directory(home, key, false, &again)
	consistent := checked == .Ok && same_strategy_area(read, &again)
	reopened_closed := close_fd(reopened)
	synced := loaded != .Ok || posix.fsync(posix.FD(dir)) == .OK
	if !close_fd(dir) || !reopened_closed {return {}, .Io}
	if !consistent {return {}, .Conflict}
	if !synced {return {}, .Uncertain}
	read.checked = loaded == .Ok || loaded == .Missing
	return rule, loaded
}

@(private)
same_strategy_area :: proc(a, b: ^Strategy_Read) -> bool {
	return a.home_dev == b.home_dev && a.home_ino == b.home_ino && a.dir_dev == b.dir_dev && a.dir_ino == b.dir_ino
}

@(private)
lock_private_record :: proc(dir: i32, name: cstring) -> (i32, Decision) {
	fd, st := open_lock(dir, name, true)
	if st != .Ok {return -1, st}
	end := time.tick_add(time.tick_now(), time.Second)
	for {
		if collection_flock(fd, 2 | 4) == 0 {return fd, .Ok}
		e := posix.errno()
		if e != .EWOULDBLOCK && e != .EINTR {
			_ = close_fd(fd)
			return -1, .Io
		}
		if time.tick_diff(time.tick_now(), end) <= 0 {
			_ = close_fd(fd)
			return -1, .Busy
		}
		if e == .EWOULDBLOCK {time.sleep(time.Millisecond)}
	}
}

@(private)
strategy_replace :: proc(dir, lock_fd: i32, home: string, current: ^Strategy_Read, rule: Strategy, h: Observer) -> Decision {
	if !reach(h, .Before_Stage, true) {return .Io}
	data: [STRATEGY_LIMIT]u8
	encoded := strategy_encode(data[:], current, rule)
	if len(encoded) == 0 {return .Corrupt}
	// Remove only a private leftover staging file while holding the key lock.
	stage: posix.stat_t
	if posix.fstatat(posix.FD(dir), STAGE, &stage, {.SYMLINK_NOFOLLOW}) == .OK {
		if !private_file(stage) || stage.st_size < 0 || stage.st_size > STRATEGY_LIMIT {return .Corrupt}
		if posix.unlinkat(posix.FD(dir), STAGE, {}) != .OK {return .Io}
	} else if posix.errno() != .ENOENT {
		return .Io
	}
	fd := i32(posix.openat(posix.FD(dir), STAGE, FILE_FLAGS + {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Io}
	file: posix.stat_t
	half := len(encoded) / 2
	ok := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK &&
	      named(dir, STAGE, fd, &file) && private_file(file) &&
	      write_all(fd, encoded[:half]) && reach(h, .After_Partial_Write, true) &&
	      write_all(fd, encoded[half:]) && reach(h, .Before_File_Sync, true) && full_sync(fd)
	if !close_fd(fd) || !ok || !reach(h, .Before_Rename, true) {return .Io}
	again: Strategy_Read
	reopened, st := strategy_directory(home, rule.key, false, &again)
	if st != .Ok {return .Conflict}
	if !close_fd(reopened) {return .Io}
	lock_info, prior: posix.stat_t
	prior_status := posix.fstatat(posix.FD(dir), RULE_FILE, &prior, {.SYMLINK_NOFOLLOW})
	same_prior := prior_status == .OK && current.present && private_file(prior) &&
	              u64(prior.st_dev) == current.file_dev && u64(prior.st_ino) == current.file_ino &&
	              record_stamp(prior) == current.record_stamp
	if !current.present {same_prior = prior_status != .OK && posix.errno() == .ENOENT}
	if !same_prior || !same_strategy_area(&again, current) ||
	   !named(dir, WRITER, lock_fd, &lock_info) || !private_file(lock_info) || lock_info.st_size != 0 ||
	   posix.fstatat(posix.FD(dir), STAGE, &stage, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !same(stage, file) || !private_file(stage) || stage.st_size != posix.off_t(len(encoded)) {return .Conflict}
	if h.permit != nil && !h.permit(h.data) {return .Expired}
	if posix.renameat(posix.FD(dir), STAGE, posix.FD(dir), RULE_FILE) != .OK {return .Uncertain}
	if !reach(h, .After_Rename, true) || posix.fsync(posix.FD(dir)) != .OK || !reach(h, .After_Sync, true) {
		return .Uncertain
	}
	return .Ok
}

strategy_save :: proc(home: string, expected: ^Strategy_Read, rule: Strategy, h := Observer{}) -> Decision {
	if !expected.checked || !valid_strategy(rule) || expected.revision == max(u64) ||
	   rule.revision != expected.revision + 1 {return .Conflict}
	current: Strategy_Read
	dir, st := strategy_directory(home, rule.key, !expected.present, &current)
	if st != .Ok {return st}
	lock_fd, locked := lock_private_record(dir, WRITER)
	result := locked
	if locked == .Ok {
		_, loaded := read_rule(dir, rule.key, rule.source, &current)
		if loaded != .Ok && loaded != .Missing {
			result = loaded
		} else if current.home_dev != expected.home_dev || current.home_ino != expected.home_ino ||
		          (expected.dir_ino != 0 && (current.dir_ino != expected.dir_ino || current.dir_dev != expected.dir_dev)) ||
		          current.present != expected.present || current.revision != expected.revision ||
		          current.file_dev != expected.file_dev || current.file_ino != expected.file_ino ||
		          current.record_stamp != expected.record_stamp || current.record_checksum != expected.record_checksum {
			result = .Conflict
		} else {
			result = strategy_replace(dir, lock_fd, home, &current, rule, h)
		}
	}
	lock_closed := close_fd(lock_fd)
	dir_closed := close_fd(dir)
	if (!lock_closed || !dir_closed) && result == .Ok {return .Uncertain}
	return result
}
