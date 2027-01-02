#+build darwin
package main

// Sibling worker for `noko storage`. See docs/migration/noko-storage-soko.md.
//
// It performs one local operation and exits. It takes no arguments and reads no
// environment. The launcher passes these descriptors and nothing else.
//   0  one request frame, then end of stream
//   1  one reply frame
//   2  a stable redacted slug, and nothing else
//   3  the checked private directory
//   4  the grant channel. It carries the grant frame and then one start frame, and it
//      stays open. End of stream, control data or expiry closes authority.
//
// Exit 0 means a validated success reply was written. Exit 1 is any failure and exit 2
// is a usage error. Live S3 is not reachable from this build.

import "core:os"
import "core:sys/posix"
import "core:time"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

main :: proc() {
	if len(os.args) != 1 {
		os.exit(2)
	}
	os.exit(worker_run())
}

// The inherited directory must be the private directory the grant names.
verify_dir :: proc(c: ^Ctx) -> bool {
	st: objectfs.Stat
	if objectfs.sys_fstat(DIR_FD, &st) != 0 {
		return false
	}
	if !objectfs.is_dir(st) || !owned_by_me(st) || st.mode & PRIVATE_MODE != 0 {
		return false
	}
	return dev_of(st) == c.gf.dir_dev && u64(st.ino) == c.gf.dir_ino
}

worker_run :: proc() -> int {
	when S3_TEST_OBSERVE {
		if !s3_observe_start() {return 1}
	}
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)

	c := Ctx {
		out_fd = OUT_FD,
		err_fd = ERR_FD,
	}
	c.dir = objectfs.Trusted_Dir {
		fd = DIR_FD,
	}
	defer objectfs.trusted_dir_close(&c.dir)
	for fd in ([?]i32{i32(IN_FD), i32(OUT_FD), i32(GRANT_FD)}) {
		if !set_nonblocking(fd) {
			return fail(&c, .Unavailable)
		}
	}

	handshake := deadline_after(HANDSHAKE)
	grant_frame, gst := read_frame(GRANT_FD, handshake, false)
	if gst != .Ok {
		return fail(&c, gst)
	}
	defer delete(grant_frame)
	gf, gerr := storage.decode_grant(grant_frame)
	if gerr != .None {
		return fail(&c, .Protocol)
	}
	c.gf = gf
	c.grant = gf.grant
	if !storage.valid_name(c.grant.prefix, true) || !objectfs.validate_bucket(c.grant.bucket) {
		return fail(&c, .Invalid_Input)
	}
	if gf.deadline_ns > u64(max(i64)) {
		return fail(&c, .Protocol)
	}
	left := time.Duration(i64(gf.deadline_ns) - time.to_unix_nanoseconds(time.now()))
	if left <= 0 {
		return fail(&c, .Timeout)
	}
	if left > GRANT_LIFETIME_MAX {
		return fail(&c, .Protocol)
	}
	c.dl_grant = deadline_after(left)
	if !verify_dir(&c) {
		return fail(&c, .Denied)
	}

	request_frame, rst := read_frame(IN_FD, handshake, true)
	if rst != .Ok {
		return fail(&c, rst)
	}
	defer delete(request_frame)
	rf, rerr := storage.decode_request(request_frame)
	if rerr != .None {
		return fail(&c, .Protocol)
	}
	c.frame = rf
	c.have_req = true
	if d := storage.admit(c.grant, c.frame.req); d != .Allow {
		return fail(&c, storage.status_for(d))
	}

	// One start decision. Revocation, expiry and refusal all end the attempt here.
	start_frame, sst := read_frame(GRANT_FD, c.dl_grant, false)
	if sst != .Ok {
		return fail(&c, sst)
	}
	defer delete(start_frame)
	sf, serr := storage.decode_start(start_frame)
	if serr != .None || sf.attempt != c.frame.attempt {
		return fail(&c, .Protocol)
	}
	if !sf.go {
		return fail(&c, .Cancelled)
	}
	attempt: storage.Attempt
	return start_effect(&c, &attempt)
}

// The single start decision of the storage rules, then the effect it admitted.
start_effect :: proc(c: ^Ctx, attempt: ^storage.Attempt) -> int {
	if d := storage.start(attempt, c.grant, c.frame.req); d != .Allow {
		return fail(c, storage.status_for(d))
	}
	return run_effect(c)
}
