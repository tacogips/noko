#+build darwin
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import ha "../../connectors/homeassistant"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
HOME_ASSISTANT_POLICY_ENV :: "NOKO_HOME_ASSISTANT_GRANT_FILE"

@(private = "file")
home_policy_dir_ok :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK && posix.S_ISDIR(st.st_mode) &&
		(st.st_uid == 0 || st.st_uid == posix.geteuid()) &&
		transmute(u16)st.st_mode & 0o022 == 0
}

@(private = "file")
home_policy_open :: proc(path: string) -> posix.FD {
	if len(path) < 2 || len(path) > 1024 || path[0] != '/' {return -1}
	fd := posix.open("/", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	left := path[1:]
	for fd >= 0 {
		split := strings.index_byte(left, '/')
		part := left if split < 0 else left[:split]
		next := posix.FD(-1)
		if part != "" && part != "." && part != ".." && len(part) <= 255 &&
		   strings.index_byte(part, 0) < 0 && home_policy_dir_ok(fd) {
			name: [256]u8
			copy(name[:], part)
			flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
			if split >= 0 {flags += {.DIRECTORY}}
			next = posix.openat(fd, cstring(&name[0]), flags, {})
		}
		if posix.close(fd) != .OK {
			if next >= 0 {_ = posix.close(next)}
			return -1
		}
		if split < 0 {return next}
		fd = next
		left = left[split+1:]
	}
	return -1
}

@(private = "file")
home_policy_stat :: proc(fd: posix.FD, st: ^posix.stat_t) -> bool {
	if posix.fstat(fd, st) != .OK {return false}
	mode := transmute(u16)st.st_mode & 0o7777
	return posix.S_ISREG(st.st_mode) &&
		st.st_uid == posix.geteuid() && st.st_nlink == 1 && st.st_ino != 0 &&
		(mode == 0o400 || mode == 0o600) &&
		st.st_size > 0 && st.st_size <= ha.POLICY_LIMIT
}

@(private = "file")
home_policy_same :: proc(a, b: ^posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
		a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private = "file")
home_policy_read :: proc(fd: posix.FD, dst: []u8, before: ^posix.stat_t) -> (int, bool) {
	after: posix.stat_t
	if !home_policy_stat(fd, before) || int(before.st_size) >= len(dst) {return 0, false}
	started := time.tick_now()
	n := 0
	for n <= int(before.st_size) {
		if time.tick_since(started) > time.Second {return 0, false}
		received := posix.read(fd, &dst[n], uint(int(before.st_size)+1-n))
		if received < 0 && posix.errno() == .EINTR {continue}
		if received < 0 {return 0, false}
		if received == 0 {
			return n, n == int(before.st_size) && home_policy_stat(fd, &after) && home_policy_same(before, &after)
		}
		n += int(received)
	}
	return 0, false
}

@(private = "file")
home_load_grant :: proc(path: string, view: fp.Home_View, a: mem.Allocator) -> (ha.Grant, bool) {
	bytes: [ha.POLICY_LIMIT+1]u8 = ---
	defer mem.zero_explicit(raw_data(bytes[:]), size_of(bytes))
	fd := home_policy_open(path)
	if fd < 0 {return {}, false}
	before: posix.stat_t
	n, read := home_policy_read(fd, bytes[:], &before)
	reopened := posix.FD(-1)
	stable := false
	if read {
		reopened = home_policy_open(path)
		held, named: posix.stat_t
		stable = reopened >= 0 && home_policy_stat(fd, &held) &&
			home_policy_stat(reopened, &named) && home_policy_same(&before, &held) && home_policy_same(&held, &named)
	}
	if reopened >= 0 && posix.close(reopened) != .OK {stable = false}
	if posix.close(fd) != .OK || !stable {return {}, false}
	raw := bytes[:n]
	if ha.digest(raw) != view.grant_digest {return {}, false}
	grant, decoded := ha.decode_grant(raw, a)
	if !decoded {return {}, false}
	bound, known := rh.catalog_token_parse(grant.snapshot)
	if !known || bound.authority != view.authority || bound.id != view.workflow_id || bound.sequence != view.sequence ||
	   grant.revision != view.revision {
		return {}, false
	}
	return grant, true
}

@(private)
home_workflow_identity :: proc(path: string, view: fp.Home_View) -> ([32]u8, bool) {
	if path == "" {return {}, false}
	a := context.allocator
	buf, err := non_zero_make([]u8, 2*1024*1024, a)
	if err != nil {return {}, false}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
	}
	arena: mem.Arena
	mem.arena_init(&arena, buf)
	scratch := mem.arena_allocator(&arena)
	grant, loaded := home_load_grant(path, view, scratch)
	if !loaded || !ha.authorize(view, &grant, scratch) {return {}, false}
	return grant.digest, true
}

@(private)
home_workflow_secret :: proc(ctx: rawptr, a: mem.Allocator) -> secret.Secret {
	text, exists := os.lookup_env_alloc(ha.CREDENTIAL_REF, a)
	if !exists {return nil}
	defer {
		if len(text) != 0 {mem.zero_explicit(raw_data(text), len(text))}
		delete(text, a)
	}
	if text == "" || len(text) > 8192 || !secret.visible(text) {return nil}
	token, _ := secret.make_secret(text, a)
	return token
}

@(private)
home_workflow_run :: proc(path: string, job: ^rh.Native_Dispatch, view: fp.Home_View, out: []u8, a: mem.Allocator) -> (int, ha.Result) {
	start := time.tick_now()
	buf, err := non_zero_make([]u8, 2*1024*1024, a)
	if err != nil {return 0, .Failed}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
	}
	arena: mem.Arena
	mem.arena_init(&arena, buf)
	scratch := mem.arena_allocator(&arena)
	grant, loaded := home_load_grant(path, view, scratch)
	if !loaded {return 0, .Refused}
	rights := ha.Authority{{job.live_ctx, job.live}, (^transport.Cancel)(job.cancel), start, job.deadline}
	return ha.execute(view, &grant, rights, {nil, home_workflow_secret}, out, scratch, a)
}
