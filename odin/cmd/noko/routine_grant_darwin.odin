#+build darwin
package main

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import routine "../../routine"

@(private)
ROUTINE_GRANT_LEAF :: "routine-deactivation.grant"
@(private)
ROUTINE_GRANT_LOCK :: "routine-deactivation.lock"

foreign import routine_libc "system:c"
foreign routine_libc {
	@(private = "file", link_name = "flock")
	routine_flock :: proc "c" (fd: posix.FD, operation: i32) -> i32 ---
}

@(private)
Routine_Grant :: struct {
	lock_fd, leaf_fd: posix.FD,
	lock_id, leaf_id: routine.File_Identity,
}

@(private)
routine_grant_empty :: proc "contextless" () -> Routine_Grant {
	return {lock_fd = -1, leaf_fd = -1}
}

@(private)
routine_grant_close :: proc(g: ^Routine_Grant) -> bool {
	closed := true
	if g.leaf_fd >= 0 { closed = posix.close(g.leaf_fd) == .OK }
	if g.lock_fd >= 0 { closed = (posix.close(g.lock_fd) == .OK) && closed }
	g^ = routine_grant_empty()
	return closed
}

@(private)
routine_grant_unlock :: proc(g: ^Routine_Grant) -> bool {
	return routine_flock(g.lock_fd, 8) == 0 // LOCK_UN, retain identities across phases
}

@(private)
routine_file_identity :: proc "contextless" (st: posix.stat_t) -> routine.File_Identity {
	return {u64(st.st_dev), u64(st.st_ino)}
}

@(private = "file")
routine_grant_stat :: proc(st: posix.stat_t) -> bool {
	return posix.S_ISREG(st.st_mode) && st.st_uid == posix.geteuid() &&
		transmute(u16)st.st_mode & 0o7777 == 0o600 && st.st_nlink == 1 &&
		routine.file_identity_valid(routine_file_identity(st))
}

@(private = "file")
routine_grant_identity :: proc(dir, fd: posix.FD, leaf: cstring) -> (routine.File_Identity, bool) {
	if fd < 0 { return {}, false }
	held, named: posix.stat_t
	if posix.fstat(fd, &held) != .OK || posix.fstatat(dir, leaf, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !routine_grant_stat(held) || !routine_grant_stat(named) || routine_file_identity(held) != routine_file_identity(named) {
		return {}, false
	}
	return routine_file_identity(held), true
}

@(private)
routine_grant_open :: proc(g: ^Routine_Grant, dir: posix.FD) -> bool {
	g.lock_fd = posix.openat(dir, ROUTINE_GRANT_LOCK, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
	if _, ok := routine_grant_identity(dir, g.lock_fd, ROUTINE_GRANT_LOCK); !ok { return false }
	if routine_flock(g.lock_fd, 2 | 4) != 0 { return false } // LOCK_EX | LOCK_NB
	g.lock_id = routine_grant_identity(dir, g.lock_fd, ROUTINE_GRANT_LOCK) or_return
	g.leaf_fd = posix.openat(dir, ROUTINE_GRANT_LEAF, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
	g.leaf_id = routine_grant_identity(dir, g.leaf_fd, ROUTINE_GRANT_LEAF) or_return
	return g.lock_id != g.leaf_id
}

// The pipe is private to the issuer and child. Check EOF on the same bounded
// deadline as the body and reject named FIFOs and every other descriptor type.
@(private)
routine_grant_pipe :: proc(out: ^[66]u8) -> bool {
	st: posix.stat_t
	if posix.fstat(0, &st) != .OK || !posix.S_ISFIFO(st.st_mode) || st.st_nlink != 0 { return false }
	flags := posix.fcntl(0, .GETFL)
	if flags < 0 || posix.fcntl(0, .SETFL, flags | posix.O_NONBLOCK) < 0 { return false }
	ok := routine_pipe_read(out)
	return posix.fcntl(0, .SETFL, flags) == 0 && ok
}

@(private = "file")
routine_pipe_read :: proc(out: ^[66]u8) -> bool {
	start := time.tick_now()
	n := 0
	for n < len(out^) {
		remaining := 2000 - time.duration_milliseconds(time.tick_since(start))
		if remaining <= 0 { return false }
		wait := posix.pollfd{fd = 0, events = {.IN}}
		ready := posix.poll(&wait, 1, i32(remaining) + 1)
		if ready < 0 && posix.errno() == .EINTR { continue }
		if ready <= 0 || .ERR in wait.revents || .NVAL in wait.revents { return false }
		got := posix.read(0, &out[n], uint(len(out^) - n))
		if got < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) { continue }
		if got < 0 { return false }
		if got == 0 { return n == 65 && out[64] == '\n' && routine_lower_hex(string(out[:64]), 64) }
		n += int(got)
	}
	return false
}

@(private = "file")
routine_lower_hex :: proc "contextless" (s: string, size: int) -> bool {
	if len(s) != size { return false }
	for c in s {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') { return false }
	}
	return true
}

@(private)
routine_bound_token :: proc(token: string) -> (key: catalog.Snapshot, valid: bool) {
	key = catalog.cli_snapshot(token) or_return
	if !routine_lower_hex(token[:32], 32) || token[33 + len(key.id) + 1] == '0' { return {}, false }
	return key, true
}

@(private = "file")
routine_grant_uint :: proc "contextless" (s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 || (s[0] == '0' && len(s) > 1) { return 0, false }
	n: u64
	for c in s {
		if c < '0' || c > '9' || n > (max(u64) - u64(c - '0')) / 10 { return 0, false }
		n = n * 10 + u64(c - '0')
	}
	return n, true
}

@(private = "file")
routine_grant_pair :: proc(s: string) -> (value: routine.File_Identity, valid: bool) {
	separator := strings.index_byte(s, ',')
	if separator < 0 { return {}, false }
	device := routine_grant_uint(s[:separator]) or_return
	inode := routine_grant_uint(s[separator + 1:]) or_return
	id := routine.File_Identity{device, inode}
	return id, routine.file_identity_valid(id)
}

@(private = "file")
routine_grant_parse :: proc(line: string, secret: []u8, want: routine.Completion_Scope) -> bool {
	if len(line) == 0 || line[len(line) - 1] != '\n' { return false }
	fields: [17]string
	start, n := 0, 0
	for i in 0 ..< len(line) - 1 {
		c := line[i]
		if c < 32 || c > 126 { return false }
		if c == ' ' {
			if i == start || n >= len(fields) - 1 { return false }
			fields[n] = line[start:i]
			start, n = i + 1, n + 1
		}
	}
	if n != len(fields) - 1 { return false }
	fields[n] = line[start:len(line) - 1]
	if fields[0] != "v1" || fields[1] != "complete-and-deactivate" || fields[2] != routine.LOCAL_OWNER { return false }
	uid := routine_grant_uint(fields[3]) or_return
	if uid != u64(posix.geteuid()) { return false }
	project := routine_grant_pair(fields[4]) or_return
	config := routine_grant_pair(fields[5]) or_return
	store := routine_grant_pair(fields[6]) or_return
	db := routine_grant_pair(fields[7]) or_return
	rdir := routine_grant_pair(fields[8]) or_return
	rdb := routine_grant_pair(fields[9]) or_return
	expected := routine_decimal(fields[11]) or_return
	snapshot := routine_bound_token(fields[13]) or_return
	if fields[14] != "active" { return false }
	got := routine.Completion_Scope{
		project = {project, config, store}, catalog_db = db, registry = {rdir, rdb},
		owner = fields[2], target = fields[10], expected = expected, request = fields[12],
		authority = snapshot.authority, workflow = snapshot.id, sequence = snapshot.sequence, grant_id = fields[15],
	}
	return got == want && routine_lower_hex(fields[16], 64) &&
		crypto.compare_constant_time(transmute([]u8)fields[16], secret) == 1
}

@(private)
routine_grant_check :: proc(g: ^Routine_Grant, dir: posix.FD, secret: []u8, want: routine.Completion_Scope) -> bool {
	lock := routine_grant_identity(dir, g.lock_fd, ROUTINE_GRANT_LOCK) or_return
	leaf := routine_grant_identity(dir, g.leaf_fd, ROUTINE_GRANT_LEAF) or_return
	if lock != g.lock_id || leaf != g.leaf_id || posix.lseek(g.leaf_fd, 0, .SET) != 0 { return false }
	bytes: [2048]u8
	defer mem.zero_explicit(raw_data(bytes[:]), len(bytes))
	n := 0
	for n < len(bytes) {
		got := posix.read(g.leaf_fd, &bytes[n], uint(len(bytes) - n))
		if got < 0 && posix.errno() == .EINTR { continue }
		if got < 0 { return false }
		if got == 0 {
			after := routine_grant_identity(dir, g.leaf_fd, ROUTINE_GRANT_LEAF) or_return
			return after == leaf && routine_grant_parse(string(bytes[:n]), secret, want)
		}
		n += int(got)
	}
	return false
}

@(private)
routine_grant_lock_current :: proc(g: ^Routine_Grant, config: posix.FD) -> bool {
	id := routine_grant_identity(config, g.lock_fd, ROUTINE_GRANT_LOCK) or_return
	return id == g.lock_id
}

@(private)
routine_grant_sync :: proc(dir: posix.FD) -> bool {
	for posix.fsync(dir) != .OK {
		if posix.errno() != .EINTR { return false }
	}
	return true
}
