package connector_auth

import "core:sys/posix"

ROLE_SUFFIX :: ".role-v1"

Role_Index :: struct {
	login: Login,
	ino: posix.ino_t,
	dev: posix.dev_t,
	role: u8,
}

@(private)
indexed_subject :: proc(role: u8) -> string {
	switch role {
	case 1: return "google-service:reader"
	case 2: return "google-service:writer"
	case 3: return "google-service:deleter"
	case 4: return "google-service:admin"
	case 5: return "google-document-ocr:reader"
	case 6: return "google-document-ocr:writer"
	case 7: return "google-document-ocr:deleter"
	case 8: return "google-storage:reader"
	}
	return ""
}

@(private)
indexed_role :: proc(subject: string) -> u8 {
	if subject == "" {return 0}
	for role: u8 = 1; role <= 8; role += 1 {
		if subject == indexed_subject(role) {return role}
	}
	return 0
}

@(private)
invalidate_role :: proc(dir: i32, account: string) -> bool {
	leaf: Name
	if !name_of(&leaf, account, ROLE_SUFFIX) {return false}
	if posix.unlinkat(posix.FD(dir), cstr(&leaf), {}) != .OK {return posix.errno() == .ENOENT}
	return posix.fsync(posix.FD(dir)) == .OK
}

@(private)
record_stat :: proc(dir: i32, account: string, info: ^posix.stat_t) -> bool {
	leaf: Name
	return name_of(&leaf, account, ".cred") &&
	       posix.fstatat(posix.FD(dir), cstr(&leaf), info, {.SYMLINK_NOFOLLOW}) == .OK
}

@(private)
publish_role :: proc(s: ^Store, dir: i32, service, account: string, role: u8, login: Login) -> bool {
	info: posix.stat_t
	if !record_stat(dir, account, &info) {return false}
	stamp := [2]u64be{u64be(info.st_dev), u64be(info.st_ino)}
	bytes: [33]u8
	bytes[0] = role
	identity := login
	copy(bytes[1:17], identity[:])
	copy(bytes[17:], (cast(^[16]u8)&stamp)[:])
	return account_write(s, dir, service, account, ROLE_SUFFIX, bytes[:]) == .Ok
}

// The index denies stale roles without opening .cred. stat is metadata-only.
// load also compares the opened file identity before reading any secret bytes.
@(private)
read_role :: proc(dir: i32, account, subject: string) -> (Role_Index, bool) {
	role := indexed_role(subject)
	leaf: Name
	if role == 0 || !name_of(&leaf, account, ROLE_SUFFIX) {return {}, false}
	fd := i32(posix.openat(posix.FD(dir), cstr(&leaf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}, false}
	info, secure := private_file(fd)
	bytes: [33]u8
	read := secure && info.st_size == len(bytes)
	at := 0
	for read && at < len(bytes) {
		rest := bytes[at:]
		n := posix.read(posix.FD(fd), raw_data(rest), uint(len(rest)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > len(rest) {read = false; break}
		at += int(n)
	}
	closed := posix.close(posix.FD(fd))
	if !read || closed != .OK || bytes[0] != role {return {}, false}
	index := Role_Index{role = role}
	copy(index.login[:], bytes[1:17])
	stamp: [2]u64be
	copy((cast(^[16]u8)&stamp)[:], bytes[17:])
	credential: posix.stat_t
	if index.login == {} || !record_stat(dir, account, &credential) ||
	   stamp[0] != u64be(credential.st_dev) || stamp[1] != u64be(credential.st_ino) {
		return {}, false
	}
	index.dev, index.ino = credential.st_dev, credential.st_ino
	return index, true
}

@(private)
acquire_index :: proc(dir: i32, a: Acquire) -> (Role_Index, bool) {
	if a.indexed_subject == "" {return {}, true}
	if a.service != "google" {return {}, false}
	index, ok := read_role(dir, a.account, a.indexed_subject)
	bound, has := a.bound.?
	return index, ok && has && bound == index.login && (index.role >= 5) == (a.policy_binding != nil)
}

inspect_indexed :: proc(s: ^Store, service, account, subject: string, allocator := context.allocator) -> (Summary, Status) {
	if s == nil || service != "google" || !valid_name(account) {return {}, .Invalid}
	dir, st := service_dir(s, service, false)
	if st != .Ok {return {}, st}
	defer posix.close(posix.FD(dir))
	index, ok := read_role(dir, account, subject)
	if !ok {return {}, .Conflict}
	record, loaded := load(dir, service, account, context.allocator, index = index)
	defer record_destroy(&record)
	if loaded != .Ok {return {}, loaded}
	if (index.role >= 5) != (record.grant.policy != "") {return {}, .Conflict}
	return describe(&record, allocator)
}
