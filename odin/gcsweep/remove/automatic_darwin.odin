#+build darwin
package gcsweep_remove

import gs ".."

import gsl "../local"
import "core:strings"
import "core:sys/posix"

// One namespace per database leaf under its canonical parent, or one per project.
// All three names live under the same private .noko. Only explicit arm creates it.
Automatic_Lock :: struct {
	base, directory, file: i32,
	held: bool,
	base_stat, dir_stat, lock_stat: gsl.Stat,
	base_path, namespace: string,
	lock_name, record_name, stage_name: gsl.Cname,
}

Automatic_State :: enum {Failed, Absent, Busy, Held}
Automatic_Record :: struct {
	owner, policy: [32]u8,
	previous: Maybe(i64),
}
Automatic_Record_State :: enum {Invalid, Missing, Read}

@(private)
auto_same :: proc(a, b: gsl.Stat) -> bool {return a.dev == b.dev && a.ino == b.ino}

@(private)
auto_private :: proc(s: gsl.Stat, kind: gs.Entry_Kind, permissions: u32) -> bool {
	return gsl.kind_of(s) == kind && s.uid == u32(posix.geteuid()) && s.mode & 0o7777 == permissions
}

@(private)
auto_file :: proc(s: gsl.Stat, device: u64) -> bool {
	return s.dev == device && s.links == 1 && auto_private(s, .Regular, 0o600)
}

// Walk the canonical absolute path without following any links, even in the
// base. Return an owned descriptor. No temporary path allocations.
@(private)
auto_base :: proc(path: string) -> i32 {
	if len(path) <= 1 || path[0] != '/' {return -1}
	fd := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if fd < 0 {return -1}
	tail := path[1:]
	for {
		slash := strings.index_byte(tail, '/')
		part := tail if slash < 0 else tail[:slash]
		name: gsl.Cname
		leaf, ok := gsl.cname(&name, part)
		next: i32 = -1
		if ok && part != "." && part != ".." {
			next = i32(posix.openat(posix.FD(fd), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		}
		if posix.close(posix.FD(fd)) != .OK || next < 0 {
			gsl.close_fd(next)
			return -1
		}
		fd = next
		if slash < 0 {return fd}
		tail = tail[slash + 1:]
	}
}

@(private)
auto_name :: proc(dst: ^gsl.Cname, namespace, suffix: string) -> bool {
	prefix :: "retention-"
	n := len(prefix) + len(namespace) + len(suffix)
	if n >= 128 {return false}
	used := copy(dst.buf[:], prefix)
	used += copy(dst.buf[used:], namespace)
	used += copy(dst.buf[used:], suffix)
	dst.buf[used] = 0
	return true
}

@(private)
auto_cstr :: proc(name: ^gsl.Cname) -> cstring {return cstring(&name.buf[0])}

automatic_close :: proc(lock: ^Automatic_Lock) -> bool {
	if !lock.held {return true}
	return auto_close(lock)
}

@(private)
auto_close :: proc(lock: ^Automatic_Lock) -> bool {
	ok := true
	// Close the lock last, after all name checks and changes are finished.
	for fd in ([3]i32{lock.base, lock.directory, lock.file}) {
		if fd >= 0 && posix.close(posix.FD(fd)) != .OK {ok = false}
	}
	lock^ = {base = -1, directory = -1, file = -1}
	return ok
}

automatic_lock :: proc(out: ^Automatic_Lock, path, namespace: string, create, shared: bool) -> Automatic_State {
	if out.held {return .Failed}
	l := Automatic_Lock{base = -1, directory = -1, file = -1, base_path = path, namespace = namespace}
	for c in namespace {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9') {return .Failed}
	}
	if len(namespace) == 0 || !auto_name(&l.lock_name, namespace, ".lock") ||
	   !auto_name(&l.record_name, namespace, ".state") ||
	   !auto_name(&l.stage_name, namespace, ".stage") {return .Failed}
	l.base = auto_base(path)
	if l.base < 0 {return .Absent if gcrm_errno()^ == ENOENT else .Failed}
	published := false
	defer if !published {_ = auto_close(&l)}
	base, base_ok := gsl.stat_fd(l.base)
	if !base_ok || base.uid != u32(posix.geteuid()) ||
	   (shared && !auto_private(base, .Directory, 0o700)) ||
	   (!shared && base.mode & 0o022 != 0) {return .Failed}
	l.base_stat = base
	if create && posix.mkdirat(posix.FD(l.base), ".noko", transmute(posix.mode_t)u16(0o700)) != .OK &&
	   gcrm_errno()^ != EEXIST {return .Failed}
	dir, code := gsl.stat_at(l.base, ".noko")
	if code == ENOENT {return .Absent}
	if code != 0 || dir.dev != base.dev || !auto_private(dir, .Directory, 0o700) {return .Failed}
	l.directory = gsl.open_checked(l.base, ".noko", dir)
	if l.directory < 0 || !gsl.acl_free_of_grants(l.directory) {return .Failed}
	l.dir_stat = dir

	leaf := auto_cstr(&l.lock_name)
	held, named := gsl.stat_at(l.directory, string(leaf))
	if named == ENOENT && !create {return .Absent}
	if named != ENOENT && (named != 0 || !auto_file(held, dir.dev)) {return .Failed}
	flags: posix.O_Flags = {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if named == ENOENT {flags += {.CREAT, .EXCL}}
	l.file = i32(posix.openat(posix.FD(l.directory), leaf, flags, transmute(posix.mode_t)u16(0o600)))
	if l.file < 0 {return .Busy if gcrm_errno()^ == EEXIST else .Failed}
	file, file_ok := gsl.stat_fd(l.file)
	if !file_ok || !auto_file(file, dir.dev) || !gsl.acl_free_of_grants(l.file) ||
	   (named == 0 && !auto_same(file, held)) {return .Failed}
	if gcrm_flock(l.file, LOCK_EX_NB) != 0 {
		return .Busy if gcrm_errno()^ == EWOULDBLOCK else .Failed
	}
	l.lock_stat = file
	l.held = true
	if !automatic_bound(&l) {return .Failed}
	if create && posix.fsync(posix.FD(l.base)) != .OK {return .Failed}
	out^ = l
	published = true
	return .Held
}

// Verify the current name path still selects this directory and lock inode.
automatic_bound :: proc(l: ^Automatic_Lock) -> bool {
	if !l.held {return false}
	base_fd := auto_base(l.base_path)
	if base_fd < 0 {return false}
	base, base_ok := gsl.stat_fd(base_fd)
	dir, dir_code := gsl.stat_at(base_fd, ".noko")
	closed := posix.close(posix.FD(base_fd)) == .OK
	if !closed || !base_ok || !auto_same(base, l.base_stat) || base.uid != l.base_stat.uid ||
	   base.mode != l.base_stat.mode || dir_code != 0 ||
	   !auto_same(dir, l.dir_stat) || !auto_private(dir, .Directory, 0o700) {return false}
	lock, code := gsl.stat_at(l.directory, string(auto_cstr(&l.lock_name)))
	return code == 0 && auto_file(lock, dir.dev) && auto_same(lock, l.lock_stat) &&
	       gsl.acl_free_of_grants(l.directory) && gsl.acl_free_of_grants(l.file)
}

@(private)
AUTO_MAGIC :: "NOKOGC01"
@(private)
AUTO_BYTES :: len(AUTO_MAGIC) + 32 + 32 + 8 + 1 + 24

// A fixed format rejects partial, oversized, and unknown-version records.
automatic_read :: proc(l: ^Automatic_Lock, seen: ^gsl.Stat) -> (Automatic_Record, Automatic_Record_State) {
	if !automatic_bound(l) {return {}, .Invalid}
	return auto_read_record(l, seen)
}

@(private)
auto_read_record :: proc(l: ^Automatic_Lock, seen: ^gsl.Stat) -> (Automatic_Record, Automatic_Record_State) {
	name := auto_cstr(&l.record_name)
	initial, code := gsl.stat_at(l.directory, string(name))
	if code == ENOENT {return {}, .Missing}
	if code != 0 || !auto_file(initial, l.dir_stat.dev) || initial.size != AUTO_BYTES {return {}, .Invalid}
	fd := posix.openat(posix.FD(l.directory), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, .Invalid}
	buf: [AUTO_BYTES]u8
	opened, opened_ok := gsl.stat_fd(i32(fd))
	ok := opened_ok && opened == initial && gsl.acl_free_of_grants(i32(fd)) && auto_transfer(fd, buf[:], false)
	end, end_ok := gsl.stat_fd(i32(fd))
	named, named_code := gsl.stat_at(l.directory, string(name))
	ok = posix.close(fd) == .OK && ok
	if !ok || !end_ok || end != initial || named_code != 0 || named != initial ||
	   string(buf[:len(AUTO_MAGIC)]) != AUTO_MAGIC {return {}, .Invalid}
	r: Automatic_Record
	copy(r.owner[:], buf[8:40])
	copy(r.policy[:], buf[40:72])
	last: u64
	for b, i in buf[72:80] {last |= u64(b) << (8 * uint(i))}
	if last > u64(max(i64)) || buf[80] > 1 || (buf[80] == 0 && last != 0) ||
	   r.owner == {} {return {}, .Invalid}
	if !auto_record_identity(l, buf[81:]) {return {}, .Invalid}
	if buf[80] == 1 {r.previous = i64(last)}
	seen^ = initial
	return r, .Read
}

@(private)
auto_transfer :: proc(fd: posix.FD, bytes: []u8, writing: bool) -> bool {
	done, retries := 0, 0
	for done < len(bytes) {
		room, interrupted := scripted_transfer(.Stage_Write if writing else .Record_Read, len(bytes) - done)
		n := -1
		if !interrupted {
			if writing {
				n = int(posix.write(fd, raw_data(bytes[done:]), uint(room)))
			} else {
				n = int(posix.read(fd, raw_data(bytes[done:]), uint(room)))
			}
			interrupted = n < 0 && gcrm_errno()^ == EINTR
		}
		if interrupted {
			if retries == TRANSFER_RETRIES {return false}
			retries += 1
			continue
		}
		if n <= 0 || n > room {return false}
		done += n
		retries = 0
	}
	return true
}

// Replace only the record examined under this lock. A private stale stage
// left by a killed owner can be removed under the same lock.
automatic_write :: proc(l: ^Automatic_Lock, r: Automatic_Record, prior: gsl.Stat, present: bool, stop: Stop = nil) -> bool {
	if r.owner == {} || !automatic_bound(l) || stopping(stop) {return false}
	stage, name := auto_cstr(&l.stage_name), auto_cstr(&l.record_name)
	old_stage, stage_code := gsl.stat_at(l.directory, string(stage))
	if stage_code != ENOENT {
		if stage_code != 0 || !auto_file(old_stage, l.dir_stat.dev) ||
		   posix.unlinkat(posix.FD(l.directory), stage, {}) != .OK {return false}
	}
	buf: [AUTO_BYTES]u8
	copy(buf[:8], AUTO_MAGIC)
	record := r

	copy(buf[8:40], record.owner[:])
	copy(buf[40:72], record.policy[:])
	if stamp, has := r.previous.?; has {
		if stamp < 0 {return false}
		for i in 0 ..< 8 {buf[72 + i] = u8(u64(stamp) >> (8 * uint(i)))}
		buf[80] = 1
	}
	auto_encode_identity(l, buf[81:])
	fd := posix.openat(posix.FD(l.directory), stage, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	ok := proceed(.Automatic_Before_Write, "") && posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK &&
	      gsl.acl_free_of_grants(i32(fd)) && auto_transfer(fd, buf[:], true) &&
	      proceed(.Automatic_Before_Sync, "") && posix.fsync(fd) == .OK
	written, stated := gsl.stat_fd(i32(fd))
	ok = posix.close(fd) == .OK && proceed(.Automatic_After_Close, "") && ok
	if !ok || !stated || !auto_file(written, l.dir_stat.dev) || written.size != AUTO_BYTES ||
	   !proceed(.Automatic_Before_Replace, "") || stopping(stop) {return false}
	named, code := gsl.stat_at(l.directory, string(stage))
	current, current_code := gsl.stat_at(l.directory, string(name))
	if code != 0 || named != written ||
	   (current_code != 0 || current != prior if present else current_code != ENOENT) ||
	   !automatic_bound(l) {return false}
	if posix.renameat(posix.FD(l.directory), stage, posix.FD(l.directory), name) != .OK {return false}
	if !proceed(.Automatic_Before_Parent_Sync, "") || posix.fsync(posix.FD(l.directory)) != .OK {return false}
	installed, installed_code := gsl.stat_at(l.directory, string(name))
	return installed_code == 0 && auto_same(installed, written) && auto_file(installed, l.dir_stat.dev) &&
	       installed.size == AUTO_BYTES && automatic_bound(l)
}

// The unlocked lookup is only for diagnostics when the lock is busy or
// unsafe. Its result cannot authorize a pass or publish a reservation.
automatic_consent_visible :: proc(base, namespace: string, owner: [32]u8) -> bool {
	l: Automatic_Lock
	if !auto_name(&l.record_name, namespace, ".state") || !auto_name(&l.lock_name, namespace, ".lock") {return false}
	fd, _, state := binding_directory(base)
	if state != .Read {return false}
	l.directory = fd
	dir, dir_ok := gsl.stat_fd(fd)
	lock, code := gsl.stat_at(fd, string(auto_cstr(&l.lock_name)))
	l.dir_stat, l.lock_stat = dir, lock
	seen: gsl.Stat
	r, read := auto_read_record(&l, &seen)
	if posix.close(posix.FD(fd)) != .OK || !dir_ok {return false}
	if read == .Read {return code == 0 && r.owner == owner && r.policy != {}}
	return read == .Invalid
}

@(private)
auto_encode_identity :: proc(l: ^Automatic_Lock, dst: []u8) {
	for identity, n in ([3]u64{l.dir_stat.dev, l.dir_stat.ino, l.lock_stat.ino}) {
		for i in 0 ..< 8 {dst[n * 8 + i] = u8(identity >> (8 * uint(i)))}
	}
}

@(private)
auto_record_identity :: proc(l: ^Automatic_Lock, bytes: []u8) -> bool {
	expected: [24]u8
	auto_encode_identity(l, expected[:])
	return len(bytes) == len(expected) && string(bytes) == string(expected[:])
}

automatic_store_parent :: proc(l: ^Automatic_Lock) -> Store_Parent {
	return {device = l.base_stat.dev, inode = l.base_stat.ino}
}

// Explicit arm may initialize the built-in private parent chain, even before
// the first SQLite session exists. Never create custom runtime directories.
automatic_prepare_home :: proc(home: string, default_store: bool) -> bool {
	root := auto_base(home)
	if root < 0 {return false}
	result := auto_prepare_home_at(root, default_store)
	return posix.close(posix.FD(root)) == .OK && result
}

@(private)
auto_prepare_home_at :: proc(root: i32, default_store: bool) -> bool {
	base, ok := gsl.stat_fd(root)
	if !ok || base.uid != u32(posix.geteuid()) || base.mode & 0o022 != 0 {return false}
	return auto_prepare_children(root, base.dev, {".noko", "nokoapp", "sessions"} if default_store else {".noko"})
}

@(private)
auto_prepare_children :: proc(parent: i32, device: u64, parts: []cstring) -> bool {
	if len(parts) == 0 {return true}
	part := parts[0]
	if posix.mkdirat(posix.FD(parent), part, transmute(posix.mode_t)u16(0o700)) != .OK &&
	   gcrm_errno()^ != EEXIST {return false}
	seen, code := gsl.stat_at(parent, string(part))
	if code != 0 || seen.dev != device || !auto_private(seen, .Directory, 0o700) {return false}
	child := gsl.open_checked(parent, string(part), seen)
	if child < 0 {return false}
	ok := gsl.acl_free_of_grants(child) && auto_prepare_children(child, device, parts[1:]) &&
	      posix.fsync(posix.FD(parent)) == .OK
	return posix.close(posix.FD(child)) == .OK && ok
}

// A missing database is safe for a logs-only pass. An existing name must
// denote the same kind of file the SQL writer can admit.
automatic_store_safe :: proc(l: ^Automatic_Lock, database: string) -> bool {
	if !binding_matches_lock(l, database) {return false}
	leaf := database[len(l.base_path) + 1:]
	file, code := gsl.stat_at(l.base, leaf)
	return code == ENOENT || (code == 0 && file.dev == l.base_stat.dev && file.links == 1 &&
	       file.uid == u32(posix.geteuid()) && gsl.kind_of(file) == .Regular && file.mode & 0o022 == 0)
}

// Scope identity is separate from the storage parent. A new directory at the
// same HOME or project path does not inherit the old scope's consent.
automatic_base_identity :: proc(path: string) -> (Store_Parent, bool) {
	fd := auto_base(path)
	if fd < 0 {return {}, false}
	stat, ok := gsl.stat_fd(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	if !closed || !ok || stat.uid != u32(posix.geteuid()) || stat.mode & 0o022 != 0 {return {}, false}
	return {device = stat.dev, inode = stat.ino}, true
}
