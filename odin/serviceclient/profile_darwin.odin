package serviceclient

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import "core:sys/posix"
import "core:time"
import cli "../cliargs"

foreign import system "system:System"
foreign system {
	@(private, link_name = "flock")
	lock_file :: proc "c" (fd: posix.FD, operation: i32) -> i32 ---
	@(private, link_name = "acl_get_fd_np")
	get_acl :: proc "c" (fd: posix.FD, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	free_acl :: proc "c" (acl: rawptr) -> i32 ---
	@(private, link_name = "arc4random_buf")
	random_bytes :: proc "c" (buf: rawptr, size: uint) ---
}

#assert(ODIN_ENDIAN == .Little)

@(private)
INDEX_FILE :: "client-index"
@(private)
LOCK_FILE :: "client-lock"
@(private)
KEY_FILE :: "client-key"
@(private)
STAGE_FILE :: ".client-stage"
@(private)
PENDING_FILE :: "client-pending"
@(private)
VERSION :: [8]u8{'N', 'K', 'C', 'L', 1, 0, 0, 0}

@(private)
Profile :: struct {
	dir, lock: posix.FD,
	path: string,
	id, lock_id: File_ID,
	key: [32]u8,
	view: Snapshot,
}

@(private)
Index :: struct #packed {
	view: Snapshot,
	tag: [32]u8,
}

@(private)
close_profile :: proc(p: ^Profile, result: Error) -> Error {
	mem.zero_explicit(&p.key, size_of(p.key))
	good := true
	if p.lock >= 0 {good = posix.close(p.lock) == .OK}
	if p.dir >= 0 {good = (posix.close(p.dir) == .OK) && good}
	p.lock, p.dir = -1, -1
	return result if good || result != .None else .Unsafe
}

@(private)
id_from_stat :: proc(st: ^posix.stat_t) -> File_ID {
	return {device = u64(u32(st.st_dev)), inode = u64(st.st_ino),
	        birth_sec = i64(st.st_birthtimespec.tv_sec), birth_nsec = i64(st.st_birthtimespec.tv_nsec)}
}

@(private)
identity :: proc(fd: posix.FD, mode: u16) -> (File_ID, bool) {
	st: posix.stat_t
	for posix.fstat(fd, &st) != .OK {
		if posix.errno() != .EINTR {return {}, false}
	}
	if transmute(u16)st.st_mode != mode || st.st_uid != posix.geteuid() || st.st_ino == 0 ||
	   (mode == 0o100600 && st.st_nlink != 1) {return {}, false}
	acl := get_acl(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		free_acl(acl)
		return {}, false
	}
	if posix.errno() != .ENOENT {return {}, false}
	return id_from_stat(&st), true
}

@(private)
named_identity :: proc(parent: posix.FD, name: cstring, expected: File_ID) -> bool {
	st: posix.stat_t
	for posix.fstatat(parent, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() != .EINTR {return false}
	}
	return id_from_stat(&st) == expected
}

@(private)
path_matches :: proc(fd: posix.FD, path: string) -> bool {
	buf: [1024]u8
	for posix.fcntl(fd, posix.FCNTL_Cmd(50), &buf) != 0 { // F_GETPATH
		if posix.errno() != .EINTR {return false}
	}
	return len(path) < len(buf) && buf[len(path)] == 0 && string(buf[:len(path)]) == path
}

@(private)
open_at :: proc(parent: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t = {}) -> posix.FD {
	for {
		fd := posix.openat(parent, name, flags + {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, mode)
		if fd >= 0 || posix.errno() != .EINTR {return fd}
	}
}

@(private)
open_profile_dir :: proc(path: string) -> posix.FD {
	if !valid_path(path) {return -1}
	parent := posix.open("/", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if parent < 0 {return -1}
	start := 1
	for i := 1; i <= len(path); i += 1 {
		if i != len(path) && path[i] != '/' {continue}
		part: [256]u8
		copy(part[:], path[start:i])
		child := open_at(parent, cstring(&part[0]), {.DIRECTORY})
		closed := posix.close(parent) == .OK
		if child < 0 {return -1}
		if !closed || !path_matches(child, path[:i]) {
			posix.close(child)
			return -1
		}
		parent = child
		start = i + 1
	}
	return parent
}

@(private)
open_private :: proc(dir: posix.FD, name: cstring) -> (posix.FD, File_ID, Error) {
	fd := open_at(dir, name, {})
	if fd < 0 {
		return -1, {}, .Missing_Credential if posix.errno() == .ENOENT else .Unsafe
	}
	id, good := identity(fd, 0o100600)
	if !good || !named_identity(dir, name, id) {
		posix.close(fd)
		return -1, {}, .Unsafe
	}
	return fd, id, .None
}

@(private)
read_fixed :: proc(fd: posix.FD, out: []u8) -> bool {
	used := 0
	for used < len(out) {
		n := posix.read(fd, raw_data(out[used:]), uint(len(out)) - uint(used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		used += int(n)
	}
	extra: u8
	for {
		n := posix.read(fd, &extra, 1)
		if n < 0 && posix.errno() == .EINTR {continue}
		mem.zero_explicit(&extra, 1)
		return n == 0
	}
}

@(private)
read_private :: proc(dir: posix.FD, name: cstring, out: []u8) -> (File_ID, Error) {
	fd, id, err := open_private(dir, name)
	if err != .None {return {}, err}
	exact := read_fixed(fd, out)
	after, safe := identity(fd, 0o100600)
	safe = safe && after == id && named_identity(dir, name, id)
	closed := posix.close(fd) == .OK
	if !(exact && safe && closed) {return {}, .Unsafe}
	return id, .None
}

@(private)
write_bytes :: proc(fd: posix.FD, data: []u8) -> bool {
	used := 0
	for used < len(data) {
		n := posix.write(fd, raw_data(data[used:]), uint(len(data)) - uint(used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		used += int(n)
	}
	return true
}

@(private)
sync_fd :: proc(fd: posix.FD) -> bool {
	for posix.fsync(fd) != .OK {
		if posix.errno() != .EINTR {return false}
	}
	return true
}

@(private)
remove_private :: proc(dir: posix.FD, name: cstring) -> bool {
	fd, _, err := open_private(dir, name)
	if err == .Missing_Credential {return true}
	if err != .None || posix.close(fd) != .OK {return false}
	return posix.unlinkat(dir, name, {}) == .OK && sync_fd(dir)
}

when ODIN_TEST {
	// The cut simulates an uncertain directory sync after a real rename.
	// It is thread-local so unrelated writers and production never see it.
	@(private, thread_local)
	test_publication_cut: proc(cstring) -> bool
}

// Caller owns the profile lock. Only this fixed, never-referenced staging
// name can be removed here. A replaced index is the last publication step.
@(private)
replace_private :: proc(dir: posix.FD, name: cstring, data: []u8) -> (File_ID, Error) {
	if !remove_private(dir, STAGE_FILE) {return {}, .Unsafe}
	fd := open_at(dir, STAGE_FILE, {.CREAT, .EXCL, .WRONLY}, {.IRUSR, .IWUSR})
	if fd < 0 {return {}, .Unsafe}
	committed := false
	defer if !committed {remove_private(dir, STAGE_FILE)}
	mode_ok := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK
	id, good := identity(fd, 0o100600)
	written := mode_ok && good && write_bytes(fd, data) && sync_fd(fd)
	closed := posix.close(fd) == .OK
	if !written || !closed || !named_identity(dir, STAGE_FILE, id) {return {}, .Unsafe}
	if posix.renameat(dir, STAGE_FILE, dir, name) != .OK {return {}, .Unsafe}
	committed = true
	when ODIN_TEST {
		if test_publication_cut != nil && test_publication_cut(name) {return {}, .Unsafe}
	}
	if !sync_fd(dir) || !named_identity(dir, name, id) {return {}, .Unsafe}
	return id, .None
}

@(private)
name_canonical :: proc(name: ^Name) -> bool {
	if name^ == {} {return true}
	value := name_text(name)
	if cli.remote_name_check(value) != .None {return false}
	canonical: Name
	copy(canonical[:], value)
	return name^ == canonical
}

@(private)
valid_view :: proc(p: ^Profile, s: ^Snapshot) -> bool {
	if s.version != VERSION || s.profile != p.id || s.lock != p.lock_id ||
	   s.incarnation == {} || (s.revision == 0 && s.count != 0) || s.count > len(s.bindings) ||
	   !name_canonical(&s.selected) {return false}
	if s.selected != {} {
		_, err := named_index(s, s.selected)
		if err != .None {return false}
	}
	for i in 0..<s.count {
		b := &s.bindings[i]
		d := &b.direct
		if d.port == 0 || b.auth_port == 0 || d.port == b.auth_port ||
		   d.generation == 0 || d.run == 0 || b.nonce == {} ||
		   !identifier(string(d.instance[:])) || !identifier(string(d.reference[:])) ||
		   !name_canonical(&b.name) || b.delivery.inode == 0 || b.session.inode == 0 ||
		   b.service.pid <= 0 || b.auth.pid <= 0 || b.service.start_sec == 0 || b.auth.start_sec == 0 {
			return false
		}
		for j in 0..<i {
			prior := &s.bindings[j]
			if prior.direct.reference == d.reference || prior.nonce == b.nonce ||
			   (b.name != {} && prior.name == b.name) {return false}
		}
	}
	for i in s.count..<u32(len(s.bindings)) {
		if s.bindings[i] != {} {return false}
	}
	return true
}

@(private)
absent :: proc(dir: posix.FD, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private)
profile_current :: proc(p: ^Profile) -> bool {
	id, good := identity(p.dir, 0o40700)
	if !good || id != p.id || !path_matches(p.dir, p.path) {return false}
	if p.lock < 0 {return absent(p.dir, LOCK_FILE)}
	lock_id, locked := identity(p.lock, 0o100600)
	return locked && lock_id == p.lock_id && named_identity(p.dir, LOCK_FILE, lock_id)
}

@(private)
load_profile :: proc(p: ^Profile, path: string, enroll: bool) -> Error {
	return load_profile_until(p, path, enroll, {})
}

@(private)
load_profile_until :: proc(p: ^Profile, path: string, enroll: bool, deadline: time.Tick, stop: proc() -> bool = nil) -> Error {
	deadline := deadline
	p^ = {dir = -1, lock = -1, path = path}
	if (stop != nil && stop()) ||
	   (deadline != {} && time.tick_diff(time.tick_now(), deadline) <= 0) {return .Unavailable}
	p.dir = open_profile_dir(path)
	if p.dir < 0 {return .Unsafe}
	id, valid := identity(p.dir, 0o40700)
	if !valid {return .Unsafe}
	p.id = id
	flags: posix.O_Flags = {.RDWR}
	if enroll && absent(p.dir, INDEX_FILE) && absent(p.dir, KEY_FILE) {flags += {.CREAT}}
	p.lock = open_at(p.dir, LOCK_FILE, flags, {.IRUSR, .IWUSR})
	if p.lock < 0 {
		if posix.errno() != .ENOENT || enroll || !profile_current(p) ||
		   !absent(p.dir, KEY_FILE) || !absent(p.dir, INDEX_FILE) {return .Unsafe}
		return .None
	}
	if deadline == {} {deadline = time.tick_add(time.tick_now(), LIMIT)}
	for lock_file(p.lock, 2 | 4) != 0 { // LOCK_EX | LOCK_NB
		err := posix.errno()
		if err != .EINTR && err != .EWOULDBLOCK {return .Unsafe}
		if time.tick_diff(time.tick_now(), deadline) <= 0 || (stop != nil && stop()) {return .Unavailable}
		if err == .EWOULDBLOCK {time.sleep(time.Millisecond)}
	}
	lock_id, good := identity(p.lock, 0o100600)
	p.lock_id = lock_id
	if !good || !profile_current(p) {return .Unsafe}
	if absent(p.dir, INDEX_FILE) {
		return .None if absent(p.dir, KEY_FILE) else .Unsafe
	}
	_, key_err := read_private(p.dir, KEY_FILE, p.key[:])
	if key_err != .None {return .Unsafe}
	index: Index
	defer mem.zero_explicit(&index, size_of(index))
	_, err := read_private(p.dir, INDEX_FILE, mem.ptr_to_bytes(&index))
	if err != .None {return .Unsafe}
	if !valid_tag(&p.key, mem.ptr_to_bytes(&index.view), &index.tag) ||
	   !valid_view(p, &index.view) {return .Unsafe}
	p.view = index.view
	return .None
}

@(private)
save_profile :: proc(p: ^Profile) -> Error {
	if !profile_current(p) || !valid_view(p, &p.view) {return .Unsafe}
	index := Index{view = p.view}
	defer mem.zero_explicit(&index, size_of(index))
	index.tag = tag_bytes(&p.key, mem.ptr_to_bytes(&index.view))
	_, err := replace_private(p.dir, INDEX_FILE, mem.ptr_to_bytes(&index))
	return err
}

@(private)
tag_bytes :: proc(key: ^[32]u8, data: []u8) -> [32]u8 {
	tag: [32]u8
	context_mac: hmac.Context
	hmac.init(&context_mac, .SHA256, key[:])
	hmac.update(&context_mac, data)
	hmac.final(&context_mac, tag[:])
	hmac.reset(&context_mac)
	return tag
}

@(private)
valid_tag :: proc(key: ^[32]u8, data: []u8, expected: ^[32]u8) -> bool {
	tag := tag_bytes(key, data)
	defer mem.zero_explicit(&tag, size_of(tag))
	return tag_matches(&tag, expected)
}

@(private)
tag_matches :: proc(a, b: ^[32]u8) -> bool {
	return crypto.compare_constant_time(a[:], b[:]) == 1
}

// A pending session replacement or retirement can straddle an index rename.
// Recover by consulting the independently authenticated index under its lock.
@(private)
Pending :: struct #packed {
	reference: Identifier,
	tag: [32]u8,
}

@(private)
mark_pending :: proc(p: ^Profile, reference: Identifier) -> Error {
	if !absent(p.dir, PENDING_FILE) {return .Unsafe}
	marker := Pending{reference = reference}
	marker.tag = tag_bytes(&p.key, marker.reference[:])
	_, err := replace_private(p.dir, PENDING_FILE, mem.ptr_to_bytes(&marker))
	return err
}

@(private)
recover_pending :: proc(p: ^Profile) -> Error {
	if p.lock < 0 {return .None}
	if !remove_private(p.dir, STAGE_FILE) {return .Unsafe}
	if absent(p.dir, PENDING_FILE) {return .None}
	marker: Pending
	_, err := read_private(p.dir, PENDING_FILE, mem.ptr_to_bytes(&marker))
	if err != .None || p.view.incarnation == {} || !identifier(string(marker.reference[:])) ||
	   !valid_tag(&p.key, marker.reference[:], &marker.tag) {return .Unsafe}
	referenced := false
	for i in 0..<p.view.count {
		if p.view.bindings[i].direct.reference == marker.reference {
			referenced = true
			break
		}
	}
	if !referenced {
		// Clear the private session bytes but keep the reference consumed.
		name := session_file(marker.reference)
		_, retirement := replace_private(p.dir, cstring(&name[0]), nil)
		if retirement != .None {return retirement}
	}
	return .None if remove_private(p.dir, PENDING_FILE) else .Unsafe
}
