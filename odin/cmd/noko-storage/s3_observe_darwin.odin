#+build darwin
package main

// Compile-time fixture for tests/storage_s3_mount. The shipped worker has no
// observer or control-file reads. The fixture uses the existing ObjectFS sync
// injection and preserves the real write, sync and atomic rename operations.
S3_TEST_OBSERVE :: #config(NOKO_STORAGE_S3_TEST_OBSERVE, false)

import "core:c"
import "core:strconv"
import "core:sys/posix"
import objectfs "../../../vendor/soko/odin/objectfs"
import disk "../../../vendor/soko/odin/publish/disk"

when S3_TEST_OBSERVE {
	S3_Observation :: enum {None, Before, After}

	s3_observe_note :: proc(name: cstring) -> bool {
		fd := posix.openat(posix.FD(DIR_FD), name, {.WRONLY, .APPEND, .CREAT, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 {return false}
		buf: [32]u8
		pid, ok := strconv.write_int(buf[:len(buf)-1], i64(posix.getpid()), 10)
		if !ok {
			_ = posix.close(fd)
			return false
		}
		n := len(pid)
		buf[n] = '\n'
		sent := posix.write(fd, &buf[0], c.size_t(n+1))
		return posix.close(fd) == .OK && sent == n+1
	}

	s3_observe_start :: proc() -> bool {
		// Sample inheritance before this fixture opens any files.
		for fd in 5 ..= 1024 {
			if posix.fcntl(posix.FD(fd), .GETFD) >= 0 {
				_ = s3_observe_note(".s3-test-leaked-fd")
				return false
			}
		}
		return s3_observe_note(".s3-test-workers")
	}

	s3_observe_phase :: proc() -> S3_Observation {
		st: posix.stat_t
		if posix.fstatat(posix.FD(DIR_FD), ".s3-test-hold-before", &st, {.SYMLINK_NOFOLLOW}) == .OK {
			return .Before
		}
		if posix.fstatat(posix.FD(DIR_FD), ".s3-test-hold-after", &st, {.SYMLINK_NOFOLLOW}) == .OK {
			return .After
		}
		return .None
	}

	s3_observe_open :: proc(ctx: ^Ctx, phase: S3_Observation) -> (^objectfs.Store, objectfs.Error) {
		// The fixture overwrites an existing a/x. Capture its old inode to
		// distinguish the post-rename parent sync from ancestor syncs.
		st: posix.stat_t
		if posix.fstatat(posix.FD(DIR_FD), "store/bkt/a/x", &st, {.SYMLINK_NOFOLLOW}) != .OK {
			return nil, .Io
		}
		store, err := objectfs.store_open(ctx.dir, STORE_CHILD, ctx.grant.bucket, durable = true)
		if err != .None {return nil, err}
		store.fault.user = &s3_observe_state
		s3_observe_state = {phase, u64(st.st_ino)}
		store.fault.sync = s3_observe_sync
		return store, .None
	}

	S3_Observe_State :: struct {phase: S3_Observation, old_inode: u64}
	s3_observe_state: S3_Observe_State

	s3_observe_sync :: proc(user: rawptr, fd: c.int) -> c.int {
		state := cast(^S3_Observe_State)user
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) != .OK {return c.int(posix.errno())}
		at_boundary := state.phase == .Before && posix.S_ISREG(st.st_mode)
		note: cstring = ".s3-test-before"
		if state.phase == .After && posix.S_ISDIR(st.st_mode) {
			leaf: posix.stat_t
			at_boundary = posix.fstatat(posix.FD(fd), "x", &leaf, {.SYMLINK_NOFOLLOW}) == .OK &&
				u64(leaf.st_ino) != state.old_inode
			note = ".s3-test-after"
		}
		if at_boundary {
			state.phase = .None
			if !s3_observe_note(note) {return c.int(posix.Errno.EIO)}
			_ = posix.kill(posix.getpid(), .SIGSTOP)
		}
		return disk.sync_full(fd)
	}
}
