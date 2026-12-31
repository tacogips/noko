package intentstore

import "core:c"
import "core:sys/posix"

// Compile-time aliases preserve the ordinary call sites. The audit variants
// sample errno immediately and restore it before returning the raw result.
when RACE_AUDIT {
	race_openat :: proc(dir: posix.FD, leaf: cstring, flags: posix.O_Flags, mode: ..posix.mode_t) -> posix.FD {
		bits := i32(transmute(posix._mode_t)mode[0]) if len(mode) != 0 else 0
		scope := race_begin(.Open, {0 = i64(dir), 1 = i64(transmute(i32)flags), 2 = i64(bits)},
			commitment = race_leaf(leaf))
		fd := posix.openat(dir, leaf, flags, mode[0]) if len(mode) != 0 else posix.openat(dir, leaf, flags)
		saved := posix.errno()
		id := scope.operation if fd >= 0 else 0
		race_track(fd, id)
		race_end(scope, i64(fd), error = i64(saved) if fd < 0 else 0, descriptor = id)
		race_barrier_open(leaf, flags, fd)
		posix.errno(saved)
		return fd
	}

	@(private)
	race_fstat :: proc(fd: posix.FD, info: ^posix.stat_t) -> posix.result {
		scope := race_begin(.Stat, {0 = i64(fd)}, race_descriptor(fd))
		res := posix.fstat(fd, info)
		saved := posix.errno()
		values: [6]i64
		if res == .OK {
			values = {i64(u32(info.st_dev)), i64(info.st_ino), i64(u32(transmute(posix._mode_t)info.st_mode)),
				i64(info.st_uid), i64(info.st_nlink), i64(info.st_size)}
		}
		race_end(scope, i64(res), values, error = i64(saved) if res != .OK else 0)
		posix.errno(saved)
		return res
	}

	race_close :: proc(fd: posix.FD) -> posix.result {
		id := race_descriptor(fd)
		scope := race_begin(.Close, {0 = i64(fd)}, id)
		res := posix.close(fd)
		saved := posix.errno()
		race_forget(id)
		race_end(scope, i64(res), error = i64(saved) if res != .OK else 0)
		posix.errno(saved)
		return res
	}

	race_fsync :: proc(fd: posix.FD) -> posix.result {
		scope := race_begin(.Dir_Sync, {0 = i64(fd)}, race_descriptor(fd))
		res := posix.fsync(fd)
		saved := posix.errno()
		race_end(scope, i64(res), error = i64(saved) if res != .OK else 0)
		posix.errno(saved)
		return res
	}

	@(private)
	race_fchmod :: proc(fd: posix.FD, mode: posix.mode_t) -> posix.result {
		scope := race_begin(.Chmod, {0 = i64(fd), 1 = i64(transmute(posix._mode_t)mode)}, race_descriptor(fd))
		res := posix.fchmod(fd, mode)
		saved := posix.errno()
		race_end(scope, i64(res), error = i64(saved) if res != .OK else 0)
		posix.errno(saved)
		return res
	}

	@(private)
	race_full_sync :: proc(fd: posix.FD, command: posix.FCNTL_Cmd) -> c.int {
		scope := race_begin(.Full_Sync, {0 = i64(fd), 1 = i64(transmute(i32)command)}, race_descriptor(fd))
		res := posix.fcntl(fd, command, c.int(0))
		saved := posix.errno()
		race_end(scope, i64(res), error = i64(saved) if res < 0 else 0)
		posix.errno(saved)
		return res
	}

	@(private)
	race_flock :: proc(fd: posix.FD, operation: c.int) -> c.int {
		scope := race_begin(.Flock, {0 = i64(fd), 1 = i64(operation)}, race_descriptor(fd))
		res := intent_flock(fd, operation)
		saved := posix.errno()
		race_end(scope, i64(res), error = i64(saved) if res != 0 else 0)
		posix.errno(saved)
		return res
	}

	@(private)
	race_acl :: proc(fd: posix.FD, kind: c.int) -> rawptr {
		scope := race_begin(.ACL, {0 = i64(fd), 1 = i64(kind)}, race_descriptor(fd))
		acl := marker_acl_get(fd, kind)
		saved := posix.errno()
		race_end(scope, i64(acl != nil), error = i64(saved) if acl == nil else 0)
		posix.errno(saved)
		return acl
	}

	@(private)
	race_acl_free :: proc(acl: rawptr) {
		scope := race_begin(.ACL_Free)
		res := marker_acl_free(acl)
		saved := posix.errno()
		race_end(scope, i64(res), error = i64(saved) if res != 0 else 0)
		posix.errno(saved)
	}

	@(private)
	race_io :: proc(fd: posix.FD, rest: []u8, offset: int, $writing: bool) -> c.ssize_t {
		scope := race_begin(.Write if writing else .Read,
			{0 = i64(fd), 1 = i64(len(rest)), 2 = i64(offset)}, race_descriptor(fd))
		when writing {
			count := posix.write(fd, raw_data(rest), uint(len(rest)))
		} else {
			count := posix.read(fd, raw_data(rest), uint(len(rest)))
		}
		saved := posix.errno()
		race_end(scope, i64(count), error = i64(saved) if count < 0 else 0)
		posix.errno(saved)
		return count
	}
} else {
	@(private)
	race_openat :: #force_inline proc(dir: posix.FD, leaf: cstring, flags: posix.O_Flags, mode: ..posix.mode_t) -> posix.FD {
		return posix.openat(dir, leaf, flags, mode[0]) if len(mode) != 0 else posix.openat(dir, leaf, flags)
	}

	@(private)
	race_close :: #force_inline proc(fd: posix.FD) -> posix.result {return posix.close(fd)}
	@(private)
	race_fsync :: #force_inline proc(fd: posix.FD) -> posix.result {return posix.fsync(fd)}
	@(private)
	race_fstat :: #force_inline proc(fd: posix.FD, info: ^posix.stat_t) -> posix.result {return posix.fstat(fd, info)}
	@(private)
	race_fchmod :: #force_inline proc(fd: posix.FD, mode: posix.mode_t) -> posix.result {return posix.fchmod(fd, mode)}
	@(private)
	race_flock :: #force_inline proc(fd: posix.FD, operation: c.int) -> c.int {return intent_flock(fd, operation)}
	@(private)
	race_acl :: #force_inline proc(fd: posix.FD, kind: c.int) -> rawptr {return marker_acl_get(fd, kind)}
	@(private)
	race_acl_free :: #force_inline proc(acl: rawptr) {_ = marker_acl_free(acl)}

	@(private)
	race_full_sync :: #force_inline proc(fd: posix.FD, command: posix.FCNTL_Cmd) -> c.int {
		return posix.fcntl(fd, command, c.int(0))
	}
}

@(private)
metadata_check :: #force_inline proc(check, actual, expected: i64) -> bool {
	valid := actual == expected
	when RACE_AUDIT {
		race_point(.Metadata, i64(valid), {0 = check, 1 = actual, 2 = expected})
	} else {
		_ = check
	}
	return valid
}

when RACE_AUDIT {
	@(private)
	race_lock_class :: proc(leaf: cstring) -> i64 {
		if race_area == nil {return 0}
		saved := posix.errno()
		name := string(leaf)
		posix.errno(saved)
		if len(name) == 44 && name[:10] == "social-v1-" && name[42:] == "-7" {return 1}
		if len(name) == 79 && name[:15] == "social-lock-v1-" {return 2}
		return 0
	}
}

@(private)
create_step :: #force_inline proc(step: i64, passed: bool) -> bool {
	when RACE_AUDIT {
		race_point(.Create_Step, i64(passed), {0 = step})
		if step == 2 && passed {race_publication_barrier(.Written)}
		if !passed && step < 3 {
			for skipped in step + 1 ..= 3 {race_point(.Create_Step, -1, {0 = skipped})}
		}
	} else {
		_ = step
	}
	return passed
}
