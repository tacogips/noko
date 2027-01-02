#+build darwin
package gcsweep_remove

import darwinfs "../../darwinfs"
import gsl "../local"
import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"

// The HOME locator remembers which shared lock protects user consent. This
// lets disarm find that same lock even when config.toml cannot be admitted.
// The locator contains no consent and a new locator never replaces an old one.
@(private)
BINDING_NAME :: "retention-user.binding"
@(private)
BINDING_MAGIC :: "NOKOGCB1"

@(private)
binding_directory :: proc(home: string) -> (i32, u64, Automatic_Record_State) {
	base := auto_base(home)
	if base < 0 {return -1, 0, .Invalid}
	own, ok := gsl.stat_fd(base)
	seen, code := gsl.stat_at(base, ".noko")
	next: i32 = -1
	if ok && code == 0 && own.uid == u32(posix.geteuid()) &&
	   seen.dev == own.dev && auto_private(seen, .Directory, 0o700) {
		next = gsl.open_checked(base, ".noko", seen)
	}
	closed := posix.close(posix.FD(base)) == .OK
	if next >= 0 {
		if closed && gsl.acl_free_of_grants(next) {return next, seen.dev, .Read}
		gsl.close_fd(next)
	}
	return -1, 0, .Missing if closed && ok && code == ENOENT else .Invalid
}

@(private)
read_binding :: proc(dir: i32, device: u64, buf: []u8) -> (string, gsl.Stat, Automatic_Record_State) {
	seen, code := gsl.stat_at(dir, BINDING_NAME)
	if code == ENOENT {return "", {}, .Missing}
	if code != 0 || !auto_file(seen, device) || seen.size <= len(BINDING_MAGIC) || seen.size > u64(len(buf)) {
		return "", {}, .Invalid
	}
	fd := posix.openat(posix.FD(dir), BINDING_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return "", {}, .Invalid}
	opened, ok := gsl.stat_fd(i32(fd))
	data := buf[:int(seen.size)]
	ok = ok && opened == seen && gsl.acl_free_of_grants(i32(fd)) && auto_transfer(fd, data, false)
	final, final_ok := gsl.stat_fd(i32(fd))
	named, named_code := gsl.stat_at(dir, BINDING_NAME)
	ok = posix.close(fd) == .OK && ok
	if !ok || !final_ok || final != seen || named_code != 0 || named != seen ||
	   string(data[:len(BINDING_MAGIC)]) != BINDING_MAGIC {return "", {}, .Invalid}
	path := string(data[len(BINDING_MAGIC):])
	if path[0] != '/' || strings.index_byte(path, 0) >= 0 {return "", {}, .Invalid}
	return path, seen, .Read
}

// The returned path borrows the caller's buffer.
automatic_binding :: proc(home: string, buf: []u8) -> (string, Automatic_Record_State) {
	dir, device, state := binding_directory(home)
	if state != .Read {return "", state}
	path, _, read := read_binding(dir, device, buf)
	if posix.close(posix.FD(dir)) != .OK {return "", .Invalid}
	return path, read
}

@(private)
binding_matches_lock :: proc(lock: ^Automatic_Lock, database: string) -> bool {
	slash := strings.last_index_byte(database, '/')
	if slash <= 0 || slash == len(database) - 1 || database[:slash] != lock.base_path {return false}
	key := automatic_database_key(database[slash + 1:])
	return string(key[:]) == lock.namespace && automatic_bound(lock)
}

automatic_bind_user :: proc(lock: ^Automatic_Lock, home, database: string) -> bool {
	if len(database) + len(BINDING_MAGIC) > gsl.MAX_PATH || !binding_matches_lock(lock, database) {return false}
	dir, device, state := binding_directory(home)
	if state != .Read {return false}
	ok := publish_binding(lock, dir, device, database)
	return posix.close(posix.FD(dir)) == .OK && ok
}

@(private)
publish_binding :: proc(lock: ^Automatic_Lock, dir: i32, device: u64, database: string) -> bool {
	buf: [gsl.MAX_PATH]u8
	current, _, state := read_binding(dir, device, buf[:])
	if state == .Read {return current == database}
	if state != .Missing {return false}

	// The matching shared lock serializes reopens of a stage for this binding.
	// Aliases with another key use a distinct stage and still have to contend
	// for the one exclusive locator name.
	stage_name: gsl.Cname
	if !auto_name(&stage_name, lock.namespace, ".binding-stage") {return false}
	stage := auto_cstr(&stage_name)
	seen, code := gsl.stat_at(dir, string(stage))
	if code != ENOENT && (code != 0 || !auto_file(seen, device) ||
	   posix.unlinkat(posix.FD(dir), stage, {}) != .OK) {return false}
	fd := posix.openat(posix.FD(dir), stage, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	n := copy(buf[:], BINDING_MAGIC)
	n += copy(buf[n:], database)
	ok := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK &&
	      gsl.acl_free_of_grants(i32(fd)) &&
	      auto_transfer(fd, buf[:n], true) && posix.fsync(fd) == .OK
	written, stated := gsl.stat_fd(i32(fd))
	ok = posix.close(fd) == .OK && ok
	named, named_code := gsl.stat_at(dir, string(stage))
	return ok && stated && auto_file(written, device) && written.size == u64(n) &&
	       named_code == 0 && named == written && automatic_bound(lock) &&
	       darwinfs.rename_exclusive(dir, stage, dir, BINDING_NAME) && posix.fsync(posix.FD(dir)) == .OK
}

automatic_unbind_user :: proc(lock: ^Automatic_Lock, home, database: string) -> bool {
	if !binding_matches_lock(lock, database) {return false}
	dir, device, state := binding_directory(home)
	if state == .Missing {return true}
	if state != .Read {return false}
	ok := forget_binding(lock, dir, device, database)
	return posix.close(posix.FD(dir)) == .OK && ok
}

@(private)
forget_binding :: proc(lock: ^Automatic_Lock, dir: i32, device: u64, database: string) -> bool {
	buf: [gsl.MAX_PATH]u8
	path, seen, read := read_binding(dir, device, buf[:])
	if read == .Missing {return true}
	if read != .Read || path != database || !automatic_bound(lock) {return false}
	named, code := gsl.stat_at(dir, BINDING_NAME)
	return code == 0 && named == seen && posix.unlinkat(posix.FD(dir), BINDING_NAME, {}) == .OK &&
	       posix.fsync(posix.FD(dir)) == .OK
}

// The canonical parent provides the directory identity. A fixed-size leaf key
// lets the lock and its record fit in one filesystem component.
automatic_database_key :: proc(leaf: string) -> (key: [64]u8) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)string("noko-retention-database-1"))
	sha2.update(&hash, transmute([]u8)leaf)
	digest: [32]u8
	sha2.final(&hash, digest[:])
	hex := "0123456789abcdef"
	for b, i in digest {
		key[i * 2], key[i * 2 + 1] = hex[b >> 4], hex[b & 15]
	}
	return
}
