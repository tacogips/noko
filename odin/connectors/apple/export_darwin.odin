#+build darwin
package connector_apple

import "core:c"
import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/base64"
import "core:mem"
import "core:strings"
import px "core:sys/posix"
import "core:time"

@(private)
Attachment :: struct {
	account, note, id, revision, filename: string,
}

@(private)
Claims :: struct {
	attachment: Attachment,
	generation, issued, expires: i64,
}

@(private)
HANDLE_DOMAIN :: "noko.apple.notes.attachment.v1"

@(private)
unix_now :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

@(private)
claims_current :: proc(claims: Claims, generation, now: i64) -> bool {
	return claims.generation == generation && claims.issued > 0 && claims.issued <= now &&
	       now < claims.expires && claims.expires - claims.issued <= 3600
}

@(private)
unpack_handle :: proc(token: string, allocator: mem.Allocator) -> (claims: Claims, payload, tag: []u8, ok: bool) {
	dot := strings.index_byte(token, '.')
	if dot <= 0 || len(token) - dot != 44 {return {}, nil, nil, false}
	bytes, err := base64.decode(token[:dot], base64.DEC_URL_TABLE, allocator, {.Strict, .No_Padding})
	mac, mac_err := base64.decode(token[dot+1:], base64.DEC_URL_TABLE, allocator, {.Strict, .No_Padding})
	if err != nil || mac_err != nil || len(mac) != 32 {return {}, nil, nil, false}
	w := Wire{bytes}
	if (wire_text(&w) or_else "") != HANDLE_DOMAIN {return {}, nil, nil, false}
	attachment := attachment_decode(&w) or_return
	if len(w.remaining) != 24 {return {}, nil, nil, false}
	binary: [24]u8
	copy(binary[:], w.remaining)
	values := transmute([3]u64be)binary
	for value in values {
		if u64(value) > u64(max(i64)) {return {}, nil, nil, false}
	}
	return {attachment, i64(values[0]), i64(values[1]), i64(values[2])}, bytes, mac, true
}

@(private)
attachment_decode :: proc(w: ^Wire) -> (attachment: Attachment, ok: bool) {
	local: Attachment
	local.account = wire_text(w) or_return
	local.note = wire_text(w) or_return
	local.id = wire_text(w) or_return
	local.revision = wire_text(w) or_return
	local.filename = wire_text(w) or_return
	return local, safe_leaf(local.filename)
}

@(private)
attachment_put :: proc(out: ^[dynamic]u8, a: Attachment) -> bool {
	fields := [5]string{a.account, a.note, a.id, a.revision, a.filename}
	for value in fields {
		if !wire_put_bytes(out, transmute([]u8)value) {return false}
	}
	return true
}

@(private)
sign_handle :: proc(claims: Claims, key: []u8, allocator: mem.Allocator) -> (string, bool) {
	payload: [dynamic]u8
	payload.allocator = allocator
	numbers := transmute([24]u8)([3]u64be{u64be(claims.generation), u64be(claims.issued), u64be(claims.expires)})
	if !wire_put_bytes(&payload, transmute([]u8)string(HANDLE_DOMAIN)) ||
	   !attachment_put(&payload, claims.attachment) || !wire_put(&payload, numbers[:]) {
		return "", false
	}
	tag: [32]u8
	hmac.sum(.SHA256, tag[:], payload[:], key)
	a, err := base64.encode(payload[:], base64.ENC_URL_TABLE, allocator, {.No_Padding})
	b, tag_err := base64.encode(tag[:], base64.ENC_URL_TABLE, allocator, {.No_Padding})
	if err != nil || tag_err != nil || len(a) + 1 + len(b) > MAX_TEXT {return "", false}
	handle, join_err := strings.concatenate({a, ".", b}, allocator)
	return handle, join_err == nil
}

@(private)
authentic_handle :: proc(payload, tag, key: []u8) -> bool {
	actual: [32]u8
	hmac.sum(.SHA256, actual[:], payload, key)
	return crypto.compare_constant_time(actual[:], tag) == 1
}

@(private)
load_attachment_key :: proc(dir, home: px.FD, key: ^[32]u8) -> bool {
	when TEST_TRUST {
		// The signed fixture observes the open attempt independently of the
		// command result. Shipped hosts never look for fixture files.
		fixture := open_private_dir(home, "fixture")
		if fixture >= 0 {
			log := px.openat(fixture, "key.opens", {.WRONLY, .APPEND, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if log >= 0 {
				marker: u8 = '1'
				_ = px.write(log, &marker, 1)
				_ = px.close(log)
			}
			_ = px.close(fixture)
		}
	}
	fd, n, status := private_file(dir, "attachment.key", len(key))
	if status != .Ok {return false}
	valid := n == len(key) && exact_file(fd, key[:])
	closed := px.close(fd) == .OK
	return valid && closed
}

foreign import export_libc "system:c"

@(default_calling_convention = "c")
foreign export_libc {
	@(private, link_name = "renameatx_np")
	export_rename :: proc(from: px.FD, a: cstring, to: px.FD, b: cstring, flags: u32) -> c.int ---
	@(private, link_name = "flock")
	export_lock :: proc(fd: px.FD, operation: c.int) -> c.int ---
}

@(private)
Staging :: struct {
	parent, dir: px.FD,
	name, sibling, destination: cstring,
	sibling_owned: bool,
	created, synced: px.stat_t,
}

@(private = "file")
EXPORT_PREFIX :: ".noko-export-"

@(private = "file")
EXPORT_FAULT :: #config(APPLE_EFFECT_EXPORT_FAULT, "")

@(private)
same_directory :: proc(a, b: px.FD) -> bool {
	if a < 0 || b < 0 {return false}
	first, second: px.stat_t
	return px.fstat(a, &first) == .OK && px.fstat(b, &second) == .OK &&
	       first.st_dev == second.st_dev && first.st_ino == second.st_ino
}

@(private)
destination_absent :: proc(s: ^Staging) -> bool {
	info: px.stat_t
	return px.fstatat(s.parent, s.destination, &info, {.SYMLINK_NOFOLLOW}) != .OK && px.errno() == .ENOENT
}

@(private = "file")
reserved_stage :: proc(name: string) -> bool {
	if !strings.has_prefix(name, EXPORT_PREFIX) || len(name) != len(EXPORT_PREFIX) + 32 {return false}
	for c in transmute([]u8)name[len(EXPORT_PREFIX):] {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private = "file")
sibling_name :: proc(name: string, allocator: mem.Allocator) -> (cstring, bool) {
	path, err := strings.concatenate({name, ".new"}, allocator)
	if err != nil {return nil, false}
	result, clone_err := strings.clone_to_cstring(path, allocator)
	return result, clone_err == nil
}

@(private = "file")
unlink_absent :: proc(parent: px.FD, name: cstring, flags: px.AT_Flags = {}) -> bool {
	return px.unlinkat(parent, name, flags) == .OK || px.errno() == .ENOENT
}

// Called with the parent lock held. A live owner holds a separate lock on
// its stage directory. Ignore unrecognized entries and never follow links.
@(private = "file")
reclaim_stages :: proc(parent: px.FD, allocator: mem.Allocator, started: time.Tick) -> bool {
	fd := px.openat(parent, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {return false}
	stream := px.fdopendir(fd)
	if stream == nil {
		_ = px.close(fd)
		return false
	}
	ok := true
	for effect_alive(started) {
		entry := px.readdir(stream)
		if entry == nil {break}
		cname := cstring(raw_data(entry.d_name[:]))
		name := string(cname)
		if !reserved_stage(name) {continue}
		stage := open_private_dir(parent, cname)
		if stage < 0 {continue}
		if export_lock(stage, 2 | 4) == 0 { // LOCK_EX | LOCK_NB
			sibling, made := sibling_name(name, allocator)
			if !made || !unlink_absent(parent, sibling) || !unlink_absent(stage, "payload") ||
			   !unlink_absent(parent, cname, {.REMOVEDIR}) {ok = false}
		}
		if px.close(stage) != .OK {ok = false}
	}
	closed := px.closedir(stream) == .OK
	return closed && ok && effect_alive(started)
}

@(private)
staging_open :: proc(s: ^Staging, private_dir: px.FD, leaf: string, allocator: mem.Allocator, started: time.Tick) -> Status {
	s.parent = open_private_dir(private_dir, "exports")
	if s.parent < 0 {return .Permission}
	dest, err := strings.clone_to_cstring(leaf, allocator)
	if err != nil {return .Memory}
	s.destination = dest
	if !destination_absent(s) {return .Changed}
	for export_lock(s.parent, 2 | 4) != 0 {
		if px.errno() != .EWOULDBLOCK && px.errno() != .EINTR {return .Native}
		if !effect_alive(started) {return .Timeout}
		time.sleep(time.Millisecond)
	}
	status := stage_create(s, allocator, started)
	unlocked := export_lock(s.parent, 8) == 0 // LOCK_UN
	return status if unlocked else .Native
}

@(private = "file")
stage_create :: proc(s: ^Staging, allocator: mem.Allocator, started: time.Tick) -> Status {
	if !reclaim_stages(s.parent, allocator, started) {return .Native}
	random: [16]u8
	crypto.rand_bytes(random[:])
	name_bytes: [len(EXPORT_PREFIX) + 32]u8
	copy(name_bytes[:], transmute([]u8)string(EXPORT_PREFIX))
	for byte, i in random {
		alphabet := "0123456789abcdef"
		name_bytes[len(EXPORT_PREFIX)+2*i] = alphabet[byte >> 4]
		name_bytes[len(EXPORT_PREFIX)+2*i+1] = alphabet[byte & 15]
	}
	name := string(name_bytes[:])
	encoded, err := strings.clone_to_cstring(name, allocator)
	sibling, ok := sibling_name(name, allocator)
	if err != nil || !ok {return .Memory}
	if px.mkdirat(s.parent, encoded, px.S_IRWXU) != .OK {return .Native}
	s.name, s.sibling = encoded, sibling
	s.dir = open_private_dir(s.parent, s.name)
	if s.dir < 0 || export_lock(s.dir, 2 | 4) != 0 {return .Native}
	return .Ok
}

@(private)
staging_close :: proc(s: ^Staging) -> bool {
	ok := true
	if s.sibling_owned {
		info: px.stat_t
		if px.fstatat(s.parent, s.sibling, &info, {.SYMLINK_NOFOLLOW}) != .OK {
			if px.errno() != .ENOENT {ok = false}
		} else if info.st_dev != s.created.st_dev || info.st_ino != s.created.st_ino ||
		          !unlink_absent(s.parent, s.sibling) {
			ok = false
		}
	}
	if s.dir >= 0 && !unlink_absent(s.dir, "payload") {ok = false}
	if s.name != nil {
		name, pinned: px.stat_t
		if px.fstatat(s.parent, s.name, &name, {.SYMLINK_NOFOLLOW}) != .OK {
			if px.errno() != .ENOENT {ok = false}
		} else if s.dir < 0 || px.fstat(s.dir, &pinned) != .OK ||
		          name.st_dev != pinned.st_dev || name.st_ino != pinned.st_ino ||
		          !unlink_absent(s.parent, s.name, {.REMOVEDIR}) {
			ok = false
		}
	}
	if !effect_close(&s.dir) {ok = false}
	if !effect_close(&s.parent) {ok = false}
	return ok
}

@(private)
prepare_export :: proc(s: ^Staging, advertised: int, allocator: mem.Allocator, started: time.Tick) -> Status {
	src, actual, status := private_file(s.dir, "payload", MAX_CONTENT)
	if status != .Ok {return status}
	bytes, err := make([]u8, actual, allocator)
	valid := err == nil && advertised == actual && exact_file(src, bytes)
	src_closed := effect_close(&src)
	if err != nil {return .Memory}
	if !valid || !src_closed {return .Native}
	if !effect_alive(started) {return .Timeout}
	dst := px.openat(s.parent, s.sibling, {.CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .WRONLY}, {.IRUSR, .IWUSR})
	if dst < 0 {return .Native}
	s.sibling_owned = true
	if px.fstat(dst, &s.created) != .OK {
		_ = effect_close(&dst)
		return .Native
	}
	n: int
	write_status: Status
	when TEST_TRUST && EXPORT_FAULT == "short_write" {
		n, write_status = effect_transfer(dst, bytes[:len(bytes) / 2], true, started)
	} else {
		n, write_status = effect_transfer(dst, bytes, true, started)
	}
	sync := write_status == .Ok && n == len(bytes) && px.fsync(dst) == .OK &&
	        px.fstat(dst, &s.synced) == .OK && s.synced.st_nlink == 1
	when TEST_TRUST && EXPORT_FAULT == "sync" {sync = false}
	closed := effect_close(&dst)
	when TEST_TRUST && EXPORT_FAULT == "close" {closed = false}
	if write_status != .Ok {return write_status}
	return .Ok if sync && closed else .Native
}

@(private)
publish_export :: proc(s: ^Staging) -> (Status, bool) {
	current: px.stat_t
	if px.fstatat(s.parent, s.sibling, &current, {.SYMLINK_NOFOLLOW}) != .OK ||
	   current.st_ino != s.synced.st_ino || current.st_dev != s.synced.st_dev ||
	   current.st_nlink != 1 || current.st_size != s.synced.st_size ||
	   current.st_mtim != s.synced.st_mtim || current.st_ctim != s.synced.st_ctim {
		return .Changed, false
	}
	if export_rename(s.parent, s.sibling, s.parent, s.destination, 0x4) != 0 {
		return .Changed if px.errno() == .EEXIST else .Native, false
	}
	s.sibling_owned = false
	when TEST_TRUST && EXPORT_FAULT == "directory_sync" {return .Native, true}
	return .Ok if px.fsync(s.parent) == .OK else .Native, true
}
