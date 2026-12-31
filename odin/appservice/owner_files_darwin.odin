#+build darwin
package appservice

import "core:crypto"
import "core:sys/posix"

@(private)
APP_LOCK :: cstring("app.lock")
@(private)
OPEN_LOCK :: cstring("open.lock")
@(private)
READY_FILE :: cstring("app.ready")
@(private)
OPEN_FILE :: cstring("app.open")
@(private)
PROCESS_FILE :: cstring("app.processing")
@(private)
REPLY_FILE :: cstring("app.reply")

@(private)
File_State :: enum {Unsafe, Missing, Private}

@(private)
private_file :: proc(st: ^posix.stat_t) -> bool {
	return u32(transmute(posix._mode_t)st.st_mode) == 0o100600 &&
		st.st_uid == posix.geteuid() && st.st_nlink == 1
}

@(private)
same_inode :: proc(a, b: ^posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private)
file_at :: proc(dir: posix.FD, name: cstring, st: ^posix.stat_t) -> File_State {
	return file_at_sample(dir, name, st, Owner_Unobserved{}, Owner_Unobserved{})
}

@(private)
file_at_sample :: proc(dir: posix.FD, name: cstring, st: ^posix.stat_t, obs: $O, slot: $S) -> File_State {
	if posix.fstatat(dir, name, st, {.SYMLINK_NOFOLLOW}) != .OK {
		err := posix.errno()
		when O != Owner_Unobserved {
			slot.found.native_set = true
			slot.found.native_error = i64(err)
		}
		return .Missing if err == .ENOENT else .Unsafe
	}
	when O != Owner_Unobserved {
		slot.mode = u32(transmute(posix._mode_t)st.st_mode)
		slot.uid, slot.links, slot.size = u32(st.st_uid), u32(st.st_nlink), i64(st.st_size)
	}
	return .Private if private_file(st) else .Unsafe
}

@(private)
checked_file :: proc(dir: posix.FD, name: cstring, fd: posix.FD, st: ^posix.stat_t) -> bool {
	named: posix.stat_t
	return posix.fstat(fd, st) == .OK && private_file(st) &&
		file_at(dir, name, &named) == .Private && same_inode(st, &named)
}

@(private)
open_lock :: proc(dir: posix.FD, name: cstring) -> posix.FD {
	fd := posix.openat(dir, name, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 && posix.errno() == .ENOENT {
		fd = posix.openat(dir, name, {.RDWR, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
		if fd >= 0 && posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) != .OK {
			_ = posix.close(fd)
			return -1
		}
		if fd < 0 && posix.errno() == .EEXIST {
			fd = posix.openat(dir, name, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
		}
	}
	if fd < 0 {return -1}
	st: posix.stat_t
	if checked_file(dir, name, fd, &st) {return fd}
	_ = posix.close(fd)
	return -1
}

@(private)
read_record :: proc(dir: posix.FD, name: cstring, image: []u8) -> File_State {
	return read_record_sample(dir, name, image, Owner_Unobserved{}, Owner_Unobserved{})
}

@(private)
read_record_sample :: proc(dir: posix.FD, name: cstring, image: []u8, obs: $O, slot: $S) -> File_State {
	when O != Owner_Unobserved {
		slot.operand.dir, slot.operand.name = dir, owner_name_bytes(name)
		slot.length = len(image)
	}
	fd := posix.openat(dir, name, {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	when O != Owner_Unobserved {slot.fd = fd}
	if fd < 0 {
		err := posix.errno()
		when O != Owner_Unobserved {slot.open_error = i64(err)}
		return .Missing if err == .ENOENT else .Unsafe
	}
	st: posix.stat_t
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.checked)}
	checked := checked_file(dir, name, fd, &st)
	when O != Owner_Unobserved {
		slot.checked.value = checked
		if checked {slot.before = st}
		owner_note_done(obs, &slot.checked)
	}
	ok := checked && st.st_size == posix.off_t(len(image))
	when O != Owner_Unobserved {
		if checked {
			owner_note_entry(obs, &slot.size_ok)
			slot.size_ok.value = ok
			owner_note_done(obs, &slot.size_ok)
		}
	}
	total := 0
	for _ in 0 ..< len(image) + 32 {
		if !ok || total == len(image) {break}
		when O != Owner_Unobserved {slot.attempts += 1}
		n := posix.read(fd, raw_data(image[total:]), uint(len(image)) - uint(total))
		if n > 0 {total += int(n)}
		else if n == 0 || posix.errno() != .EINTR {break}
	}
	when O != Owner_Unobserved {
		slot.total = total
		if total > len(slot.image) {obs.duplicate = true}
		else {copy(slot.image[:], image[:total])}
	}
	after: posix.stat_t
	if ok && total == len(image) {
		when O != Owner_Unobserved {owner_note_entry(obs, &slot.post_checked)}
		ok = checked_file(dir, name, fd, &after)
		when O != Owner_Unobserved {
			slot.post_checked.value = ok
			if ok {slot.after = after}
			owner_note_done(obs, &slot.post_checked)
		}
		if ok {
			when O != Owner_Unobserved {owner_note_entry(obs, &slot.stable)}
			ok = after.st_size == st.st_size && after.st_ctim == st.st_ctim && after.st_mtim == st.st_mtim
			when O != Owner_Unobserved {
				slot.stable.value = ok
				owner_note_done(obs, &slot.stable)
			}
		}
	} else {
		ok = false
	}
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.closed)}
	closed := posix.close(fd) == .OK
	when O != Owner_Unobserved {
		slot.closed.value = closed
		owner_note_done(obs, &slot.closed)
	}
	return .Private if ok && closed else .Unsafe
}

@(private)
sync_record :: proc(fd: posix.FD) -> bool {
	return sync_record_sample(fd, Owner_Unobserved{}, Owner_Unobserved{})
}

@(private)
sync_record_sample :: proc(fd: posix.FD, obs: $O, slot: $S) -> bool {
	when O != Owner_Unobserved {
		owner_note_entry(obs, &slot.sync)
		slot.sync.operand = i64(fd)
	}
	ok := sync_record_attempts(fd, obs, slot)
	when O != Owner_Unobserved {
		slot.sync.value = ok
		owner_note_done(obs, &slot.sync)
	}
	return ok
}

@(private)
sync_record_attempts :: proc(fd: posix.FD, obs: $O, slot: $S) -> bool {
	for _ in 0 ..< 32 {
		when O != Owner_Unobserved {slot.sync_attempts += 1}
		if posix.fsync(fd) == .OK {return true}
		err := posix.errno()
		when O != Owner_Unobserved {
			slot.sync.native_set = true
			slot.sync.native_error = i64(err)
		}
		if err != .EINTR {return false}
	}
	return false
}

@(private)
retire_record :: proc(dir: posix.FD, name: cstring) -> bool {
	return retire_record_observed(dir, name, Owner_Unobserved{}, Owner_Unobserved{})
}

// Calls in this package pass static names or the terminated stack temp name.
@(private)
owner_name_bytes :: proc(name: cstring) -> (bytes: [42]u8) {
	if name == nil {return}
	for i in 0 ..< len(bytes) {
		bytes[i] = ([^]u8)(rawptr(name))[i]
		if bytes[i] == 0 {break}
	}
	return
}

@(private)
retire_record_observed :: proc(dir: posix.FD, name: cstring, obs: $O, slot: $S) -> bool {
	when O != Owner_Unobserved {
		owner_note_entry(obs, slot)
		slot.operand.dir, slot.operand.name = dir, owner_name_bytes(name)
	}
	ok := retire_record_body(dir, name, obs, slot)
	when O != Owner_Unobserved {
		slot.result = ok
		owner_note_done(obs, slot)
	}
	return ok
}

@(private)
retire_record_body :: proc(dir: posix.FD, name: cstring, obs: $O, slot: $S) -> bool {
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.found)}
	st: posix.stat_t
	found := file_at_sample(dir, name, &st, obs, slot)
	when O != Owner_Unobserved {
		slot.found.value = found
		if found == .Private {slot.pin = pin_of(&st)}
		owner_note_done(obs, &slot.found)
	}
	switch found {
	case .Missing: return true
	case .Unsafe: return false
	case .Private:
		when O != Owner_Unobserved {owner_note_entry(obs, &slot.unlink)}
		unlinked := posix.unlinkat(dir, name, {}) == .OK
		when O != Owner_Unobserved {
			slot.unlink.value = unlinked
			if !unlinked {
				slot.unlink.native_set = true
				slot.unlink.native_error = i64(posix.errno())
			}
			owner_note_done(obs, &slot.unlink)
		}
		return unlinked && sync_record_sample(dir, obs, slot)
	}
	return false
}

@(private)
publish_record :: proc(dir: posix.FD, name: cstring, image: []u8) -> bool {
	return publish_record_sample(dir, name, image, Owner_Unobserved{}, Owner_Unobserved{})
}

@(private)
publish_record_sample :: proc(dir: posix.FD, name: cstring, image: []u8, obs: $O, slot: $S) -> bool {
	when O != Owner_Unobserved {
		slot.operand.dir, slot.operand.name = dir, owner_name_bytes(name)
		slot.length = len(image)
		if len(image) > len(slot.image) {obs.duplicate = true}
		else {copy(slot.image[:], image)}
	}
	bytes: [16]u8
	crypto.rand_bytes(bytes[:])
	temp: [len(".app.tmp.") + 32 + 1]u8
	n := copy(temp[:], ".app.tmp.")
	hex := "0123456789abcdef"
	for b in bytes {
		temp[n], temp[n+1] = hex[b >> 4], hex[b & 15]
		n += 2
	}
	path := cstring(&temp[0])
	when O != Owner_Unobserved {slot.temp = owner_name_bytes(path)}
	fd := posix.openat(dir, path, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
	when O != Owner_Unobserved {slot.fd = fd}
	if fd < 0 {return false}
	moved := false
	defer if !moved {
		when O == Owner_Unobserved {_ = retire_record(dir, path)}
		else {_ = retire_record_observed(dir, path, obs, &slot.cleanup)}
	}
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.mode)}
	ok := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	when O != Owner_Unobserved {
		slot.mode.value = ok
		owner_note_done(obs, &slot.mode)
	}
	total := 0
	for _ in 0 ..< len(image) + 32 {
		if !ok || total == len(image) {break}
		when O != Owner_Unobserved {slot.attempts += 1}
		w := posix.write(fd, raw_data(image[total:]), uint(len(image)) - uint(total))
		if w > 0 {total += int(w)}
		else if w == 0 || posix.errno() != .EINTR {break}
	}
	when O != Owner_Unobserved {slot.total = total}
	st: posix.stat_t
	if ok && total == len(image) {
		when O != Owner_Unobserved {owner_note_entry(obs, &slot.checked)}
		ok = checked_file(dir, path, fd, &st)
		when O != Owner_Unobserved {
			slot.checked.value = ok
			owner_note_done(obs, &slot.checked)
		}
		if ok {
			when O == Owner_Unobserved {ok = sync_record(fd)}
			else {ok = sync_record_sample(fd, obs, &slot.file_sync)}
		}
	} else {
		ok = false
	}
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.closed)}
	closed := posix.close(fd) == .OK
	when O != Owner_Unobserved {
		slot.closed.value = closed
		owner_note_done(obs, &slot.closed)
	}
	if !ok || !closed {return false}
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.destination)}
	found := file_at(dir, name, &st)
	when O != Owner_Unobserved {
		slot.destination.value = found
		owner_note_done(obs, &slot.destination)
	}
	if found == .Unsafe {return false}
	when O != Owner_Unobserved {owner_note_entry(obs, &slot.moved)}
	moved = publish_rename(dir, path, dir, name, obs, slot) == 0
	when O != Owner_Unobserved {
		slot.moved.value = moved
		owner_note_done(obs, &slot.moved)
	}
	when O == Owner_Unobserved {return moved && sync_record(dir)}
	else {return moved && sync_record_sample(dir, obs, &slot.dir_sync)}
}

@(private)
publish_rename :: proc(from_dir: posix.FD, from: cstring, to_dir: posix.FD, to: cstring, obs: $O, slot: $S) -> i32 {
	when O != Owner_Unobserved {
		slot.rename_from.dir, slot.rename_from.name = from_dir, owner_name_bytes(from)
		slot.rename_to.dir, slot.rename_to.name = to_dir, owner_name_bytes(to)
	}
	return log_renameat(i32(from_dir), from, i32(to_dir), to)
}
