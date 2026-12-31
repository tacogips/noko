package documentocr_intent

import "core:c"
import "core:crypto"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "../../transport"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "acl_get_fd_np")
	acl_get :: proc(fd: posix.FD, kind: c.int) -> rawptr ---
	@(private, link_name = "acl_free")
	acl_free :: proc(value: rawptr) -> c.int ---
}

no_acl :: proc(fd: posix.FD) -> bool {
	acl := acl_get(fd, 0x100)
	if acl != nil {
		acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

// The caller owns the anchored private app directory and the returned descriptor.
open_at :: proc(root: posix.FD, create: bool) -> posix.FD {
	name :: cstring("document-ocr-intents")
	if create && posix.mkdirat(root, name, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return -1}
	fd := posix.openat(root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return -1}
	st: posix.stat_t
	if posix.fstat(fd, &st) == .OK && st.st_uid == posix.geteuid() &&
	   u32(transmute(posix._mode_t)st.st_mode) == 0o040700 && no_acl(fd) &&
	   (!create || posix.fsync(root) == .OK) {return fd}
	posix.close(fd)
	return -1
}

@(private)
private_file :: proc(fd: posix.FD, count: int) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK && st.st_uid == posix.geteuid() &&
	       st.st_nlink == 1 && i64(st.st_size) == i64(count) &&
	       u32(transmute(posix._mode_t)st.st_mode) == 0o100600 && no_acl(fd)
}

@(private)
write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	at := 0
	for at < len(data) {
		rest := data[at:]
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > len(rest) {return false}
		at += int(n)
	}
	return true
}

@(private)
write_exclusive :: proc(dir: posix.FD, name: cstring, bytes: []u8) -> bool {
	fd := posix.openat(dir, name, {.WRONLY, .NOFOLLOW, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	full_sync := transmute(posix.FCNTL_Cmd)i32(51)
	wrote := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && write_all(fd, bytes) &&
	         private_file(fd, len(bytes)) && posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd)
	sync_fault := false
	_ = os.get_env_alloc
	_ = strings.has_suffix
	when #config(DOCUMENT_OCR_OFFLINE_FIXTURE, false) {
		if strings.has_suffix(string(name), ".consumed") {
			// Still release the real descriptor when injecting a close
			// failure. Leave the exclusive claim in place in both cases.
			fault := os.get_env_alloc("NOKO_OCR_TEST_CUT", context.temp_allocator)
			if fault == "claim_close" {closed = .FAIL}
			sync_fault = fault == "claim_sync"
		}
	}
	if !wrote || closed != .OK {return false}
	synced := posix.fsync(dir) if !sync_fault else posix.result.FAIL
	return synced == .OK
}

@(private)
read :: proc(dir: posix.FD, name: cstring, bytes: []u8) -> bool {
	fd := posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	ok := private_file(fd, len(bytes)) && transport.read_exact(i32(fd), bytes) == .Ok
	closed := posix.close(fd)
	return ok && closed == .OK && posix.fsync(dir) == .OK
}

@(private)
absent :: proc(dir: posix.FD, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private)
Name :: [88]u8

@(private)
name_at :: proc(out: ^Name, key: []u8, suffix: string) -> cstring {
	out^ = {}
	text := hex(key, out[:])
	copy(out[len(text):], suffix)
	return cstring(&out[0])
}

signing_key :: proc(dir: posix.FD, preview: bool, out: ^Key) -> bool {
	out^ = {}
	leaf :: cstring("signing-v1.key")
	if !read(dir, leaf, out[:]) {
		if !preview || !absent(dir, leaf) {return false}
		key: Key
		crypto.rand_bytes(key[:])
		defer mem.zero_explicit(&key, size_of(key))
		if key == {} || !write_exclusive(dir, leaf, key[:]) {return false}
		out^ = key
	}
	return out^ != {}
}

save_plan :: proc(dir: posix.FD, p: ^Plan, key: ^Key) -> bool {
	name: Name
	p.confirmation = sign(p, key)
	return authentic(p, key, p.id) &&
	       write_exclusive(dir, name_at(&name, p.id[:], ".plan"), (cast(^[size_of(Plan)]u8)p)[:])
}

load_plan :: proc(dir: posix.FD, id: ID, key: ^Key, out: ^Plan) -> bool {
	name: Name
	identity := id
	return id != {} && read(dir, name_at(&name, identity[:], ".plan"), (cast(^[size_of(Plan)]u8)out)[:]) &&
	       authentic(out, key, id)
}

// A partial entry is durable refusal evidence. Consumption never rolls back.
consume :: proc(dir: posix.FD, p: ^Plan, key: ^Key, execution: Digest) -> bool {
	if (p.workflow == {}) != (execution == {}) {return false}
	name: Name
	record := Consumption{confirmation = p.confirmation, execution = execution}
	record.tag = consumption_tag(&record, key)
	return record.tag != {} && write_exclusive(dir, name_at(&name, p.id[:], ".consumed"),
	                      (cast(^[size_of(Consumption)]u8)&record)[:])
}

// Prefixes are exclusive across intents, including after possible dispatch.
reserve_prefix :: proc(dir: posix.FD, p: ^Plan, uri: string) -> bool {
	name: Name
	digest := sha(uri)
	return uri != "" && write_exclusive(dir, name_at(&name, digest[:], ".prefix"), p.confirmation[:])
}

consumed :: proc(dir: posix.FD, p: ^Plan, key: ^Key) -> (present, verified: bool) {
	name: Name
	leaf := name_at(&name, p.id[:], ".consumed")
	stamp: Consumption
	verified = read_consumption(dir, leaf, p, key, &stamp)
	return verified || !absent(dir, leaf), verified
}

@(private)
read_consumption :: proc(dir: posix.FD, leaf: cstring, p: ^Plan, key: ^Key, stamp: ^Consumption) -> bool {
	return read(dir, leaf, (cast(^[size_of(Consumption)]u8)stamp)[:]) &&
	       equal(stamp.confirmation, p.confirmation) && equal(stamp.tag, consumption_tag(stamp, key)) &&
	       (p.workflow == {}) == (stamp.execution == {})
}

// Requires an authenticated workflow plan and the digest of the original
// host dispatch. Status alone confers no right to attach a host result.
matches_dispatch :: proc(dir: posix.FD, p: ^Plan, key: ^Key, expected: Digest) -> bool {
	if expected == {} || p.workflow == {} || !authentic(p, key, p.id) {return false}
	name: Name
	stamp: Consumption
	return read_consumption(dir, name_at(&name, p.id[:], ".consumed"), p, key, &stamp) &&
	       equal(stamp.execution, expected)
}

save_receipt :: proc(dir: posix.FD, p: ^Plan, key: ^Key, state: State, operation: string) -> bool {
	if state == .Unknown || (state == .Pending && operation == "") {return false}
	_, verified := consumed(dir, p, key)
	if !verified {return false}
	r := Receipt{schema = 1, state = state, id = p.id, confirmation = p.confirmation}
	if !text_set(&r.operation, operation) {return false}
	r.tag = receipt_tag(&r, key)
	name: Name
	suffix := ".pending" if state == .Pending else ".terminal"
	return r.tag != {} && write_exclusive(dir, name_at(&name, p.id[:], suffix), (cast(^[size_of(Receipt)]u8)&r)[:])
}

// A damaged terminal record prevents falling back to older pending evidence.
load_receipt :: proc(dir: posix.FD, p: ^Plan, key: ^Key) -> (Receipt, bool) {
	_, verified := consumed(dir, p, key)
	if !verified {return {}, false}
	for suffix in ([2]string{".terminal", ".pending"}) {
		name: Name
		leaf := name_at(&name, p.id[:], suffix)
		r: Receipt
		if !read(dir, leaf, (cast(^[size_of(Receipt)]u8)&r)[:]) {
			if !absent(dir, leaf) {return {}, false}
			continue
		}
		if r.schema != 1 || r.id != p.id || !equal(r.confirmation, p.confirmation) ||
		   !equal(r.tag, receipt_tag(&r, key)) || r.state == .Unknown ||
		   int(r.state) > int(State.Failed) || int(r.operation.n) > len(r.operation.bytes) ||
		   (suffix == ".pending") != (r.state == .Pending) {return {}, false}
		return r, true
	}
	return {}, false
}
