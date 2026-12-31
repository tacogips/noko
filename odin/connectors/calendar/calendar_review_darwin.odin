package connector_calendar

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import files "../intentstore"
import review "../productivityreview"
import spec "spec"

// Calendar reviews use the shared subject, physical ticket and receipt types.
// The key and all filenames are separate from direct or Gmail approvals.
@(private)
REVIEW_DIRECTORY :: "calendar-productivity-v1"
@(private)
REVIEW_KEY :: cstring("review.key")
@(private)
Review_Key :: distinct [32]u8

Review_Store :: struct {
	app, dir: posix.FD,
	key: Review_Key,
}

Review_Plan :: struct #packed {
	id: review.ID,
	operation: spec.ID,
	device, inode: u64be,
	issued, expires: i64be,
	binding, preview, request, frozen, body_digest: review.Digest,
	body_size: u32be,
	confirmation: review.Digest,
}

@(private)
Calendar_Claim :: struct #packed {
	physical: review.Physical,
	tag: review.Digest,
}

@(private)
Calendar_Receipt :: struct #packed {
	data: review.Receipt,
	tag: review.Digest,
}

review_open :: proc(app: posix.FD, create: bool, out: ^Review_Store) -> bool {
	out^ = {app = -1, dir = -1}
	if !files.private_directory(app) {return false}
	dir := posix.openat(app, REVIEW_DIRECTORY, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 && create && posix.errno() == .ENOENT {
		if posix.mkdirat(app, REVIEW_DIRECTORY, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return false}
		dir = posix.openat(app, REVIEW_DIRECTORY, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if dir < 0 {return false}
	out.app, out.dir = app, dir
	owned := false
	defer if !owned {_ = review_close(out)}
	if !review_linked(out) || posix.fsync(app) != .OK {return false}
	if create && review_absent(dir, REVIEW_KEY) {
		key: Review_Key
		defer mem.zero_explicit(&key, size_of(key))
		crypto.rand_bytes(key[:])
		if key == {} {return false}
		// A competing review may publish the key first.
		_ = files.publish(dir, REVIEW_KEY, key[:])
	}
	if !files.read(dir, REVIEW_KEY, out.key[:]) || out.key == {} {return false}
	owned = true
	return true
}

// The app descriptor belongs to the caller.
review_close :: proc(s: ^Review_Store) -> bool {
	closed := s.dir < 0 || posix.close(s.dir) == .OK
	mem.zero_explicit(&s.key, size_of(s.key))
	s.app, s.dir = -1, -1
	return closed
}

review_linked :: proc(s: ^Review_Store) -> bool {
	opened, entry: posix.stat_t
	return files.private_directory(s.app) && files.private_directory(s.dir) &&
	       posix.fstat(s.dir, &opened) == .OK &&
	       posix.fstatat(s.app, REVIEW_DIRECTORY, &entry, {.SYMLINK_NOFOLLOW}) == .OK &&
	       opened.st_dev == entry.st_dev && opened.st_ino == entry.st_ino
}

@(private)
review_absent :: proc(dir: posix.FD, leaf: cstring) -> bool {
	info: posix.stat_t
	return posix.fstatat(dir, leaf, &info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

review_hex :: proc(bytes, dst: []u8) -> string {
	if len(bytes) > len(dst)/2 {return ""}
	digits := "0123456789abcdef"
	for c, i in bytes {dst[2*i], dst[2*i+1] = digits[c >> 4], digits[c & 15]}
	return string(dst[:2*len(bytes)])
}

review_unhex :: proc(src: string, dst: []u8) -> bool {
	if len(src) != 2*len(dst) {return false}
	digits := "0123456789abcdef"
	for _, i in dst {
		hi, lo := strings.index_byte(digits, src[2*i]), strings.index_byte(digits, src[2*i+1])
		if hi < 0 || lo < 0 {return false}
		dst[i] = u8(16*hi + lo)
	}
	return true
}

review_equal :: proc(left, right: review.Digest) -> bool {
	a, b := left, right
	return crypto.compare_constant_time(a[:], b[:]) == 1
}

@(private)
Review_Leaf :: [48]u8

@(private)
review_leaf :: proc(id: review.ID, suffix: string, storage: ^Review_Leaf) -> cstring {
	id := id
	storage^ = {}
	_ = review_hex(id[:], storage[:32])
	copy(storage[32:], suffix)
	return cstring(&storage[0])
}

@(private)
review_mac :: proc(s: ^Review_Store, purpose: string, parts: ..[]u8) -> (digest: review.Digest) {
	hash: hmac.Context
	hmac.init(&hash, .SHA256, s.key[:])
	defer mem.zero_explicit(&hash, size_of(hash))
	review_frame(&hash, transmute([]u8)string("noko/productivity/calendar/v1"))
	review_frame(&hash, transmute([]u8)purpose)
	for part in parts {review_frame(&hash, part)}
	hmac.final(&hash, digest[:])
	return
}

@(private)
review_frame :: proc(hash: ^hmac.Context, bytes: []u8) {
	size := u64be(len(bytes))
	hmac.update(hash, (cast(^[8]u8)&size)[:])
	hmac.update(hash, bytes)
}

@(private)
review_plan_tag :: proc(s: ^Review_Store, p: ^Review_Plan) -> review.Digest {
	return review_mac(s, "preview", (cast(^[offset_of(Review_Plan, confirmation)]u8)p)[:])
}

@(private)
review_approve_valid :: proc(p: ^Review_Plan) -> bool {
	row := spec.get(p.operation)
	return row.id != .Invalid && row.effect != .Read && p.id != {} && p.binding != {} &&
	       p.preview != {} && p.request != {} && p.frozen != {} && p.body_digest != {} && p.inode != 0 && p.issued > 0 &&
	       i64(p.issued) <= max(i64) - review.TTL && i64(p.expires) == i64(p.issued) + review.TTL &&
	       p.body_size <= spec.MAX_BODY
}

review_current :: proc(p: ^Review_Plan, now: i64) -> bool {
	return i64(p.issued) <= now && now < i64(p.expires)
}

review_unused :: proc(s: ^Review_Store, p: ^Review_Plan) -> bool {
	leaf: Review_Leaf
	return review_absent(s.dir, review_leaf(p.id, ".claim", &leaf)) &&
	       review_absent(s.dir, review_leaf(p.id, ".receipt", &leaf))
}

@(private)
review_disk_matches :: proc(s: ^Review_Store, p: ^Review_Plan) -> bool {
	info: posix.stat_t
	return review_linked(s) && posix.fstat(s.dir, &info) == .OK &&
	       p.device == u64be(info.st_dev) && p.inode == u64be(info.st_ino)
}

review_save :: proc(s: ^Review_Store, subject: review.Subject, frozen: ^Prepared_Saved, now: i64) -> (Review_Plan, bool) {
	if frozen == nil || subject.family != .Calendar || now <= 0 || now > max(i64) - review.TTL ||
	   (!strings.has_prefix(subject.operation, "calendar.") || subject.operation[len("calendar."):] != spec.get(frozen.selection.id).name) || !review_linked(s) {return {}, false}
	info: posix.stat_t
	if posix.fstat(s.dir, &info) != .OK {return {}, false}
	p := Review_Plan{
		operation = frozen.selection.id, device = u64be(info.st_dev), inode = u64be(info.st_ino),
		issued = i64be(now), expires = i64be(now + review.TTL), binding = subject.binding,
		preview = subject.preview, request = subject.request, frozen = saved_request_digest(frozen),
		body_size = u32be(len(frozen.plan.body)), body_digest = saved_bytes_digest(frozen.plan.body),
	}
	crypto.rand_bytes(p.id[:])
	if !review_approve_valid(&p) {return {}, false}
	p.confirmation = review_plan_tag(s, &p)
	leaf: Review_Leaf
	if !review_absent(s.dir, review_leaf(p.id, ".review", &leaf)) ||
	   !review_unused(s, &p) {return {}, false}
	if !files.publish(s.dir, review_leaf(p.id, ".body", &leaf), frozen.plan.body) {return {}, false}
	if !files.publish(s.dir, review_leaf(p.id, ".review", &leaf), (cast(^[size_of(p)]u8)&p)[:]) {
		_ = review_discard_body(s, &p)
		return {}, false
	}
	return p, review_disk_matches(s, &p)
}

// Status has no catalog selector: its caller must compare binding and op.
// Fresh admission additionally checks the exact preview, request and body.
review_load :: proc(s: ^Review_Store, id: review.ID) -> (Review_Plan, bool) {
	if id == {} || !review_linked(s) {return {}, false}
	leaf: Review_Leaf
	p: Review_Plan
	if !files.read(s.dir, review_leaf(id, ".review", &leaf), (cast(^[size_of(p)]u8)&p)[:]) ||
	   p.id != id || !review_approve_valid(&p) || !review_disk_matches(s, &p) ||
	   !review_equal(p.confirmation, review_plan_tag(s, &p)) {return {}, false}
	return p, true
}

review_restore :: proc(s: ^Review_Store, p: ^Review_Plan, prepared: ^Prepared_Saved, storage: []u8, a: mem.Allocator) -> (Prepared_Saved, bool) {
	if len(storage) < int(p.body_size) || !review_disk_matches(s, p) {return {}, false}
	leaf: Review_Leaf
	body := storage[:int(p.body_size)]
	if !files.read(s.dir, review_leaf(p.id, ".body", &leaf), body) || !review_equal(saved_bytes_digest(body), p.body_digest) {return {}, false}
	restored, st := restore_saved(prepared, body, a)
	if st != .Ok || !review_equal(saved_request_digest(&restored), p.frozen) {return {}, false}
	return restored, true
}

@(private)
review_discard_body :: proc(s: ^Review_Store, p: ^Review_Plan) -> bool {
	if !review_disk_matches(s, p) {return false}
	leaf: Review_Leaf
	removed := posix.unlinkat(s.dir, review_leaf(p.id, ".body", &leaf), {}) == .OK || posix.errno() == .ENOENT
	return removed && posix.fsync(s.dir) == .OK
}

@(private)
review_physical_valid :: proc(p: review.Physical) -> bool {
	return p.policy != {} && p.inode != 0 && p.run != 0 && p.serial != 0 && p.wave == 0 && p.item == 0
}

@(private)
review_claim_tag :: proc(s: ^Review_Store, p: ^Review_Plan, physical: ^review.Physical) -> review.Digest {
	return review_mac(s, "claim", p.confirmation[:], (cast(^[size_of(review.Physical)]u8)physical)[:])
}

@(private)
review_claim_load :: proc(s: ^Review_Store, p: ^Review_Plan) -> (Calendar_Claim, bool) {
	leaf: Review_Leaf
	claim: Calendar_Claim
	if !review_disk_matches(s, p) ||
	   !files.read(s.dir, review_leaf(p.id, ".claim", &leaf), (cast(^[size_of(claim)]u8)&claim)[:]) ||
	   !review_physical_valid(claim.physical) || !review_equal(claim.tag, review_claim_tag(s, p, &claim.physical)) {
		return {}, false
	}
	return claim, true
}

review_dispatch_matches :: proc(s: ^Review_Store, p: ^Review_Plan, physical: review.Physical) -> bool {
	claim, valid := review_claim_load(s, p)
	return valid && claim.physical == physical
}

review_consume :: proc(s: ^Review_Store, p: ^Review_Plan, physical: review.Physical, frozen: ^Prepared_Saved, now: i64) -> bool {
	record, valid := review_load(s, p.id)
	if !valid || record != p^ || !review_current(p, now) || !review_unused(s, p) ||
	   !review_physical_valid(physical) || !review_equal(saved_request_digest(frozen), p.frozen) {return false}
	body: [spec.MAX_BODY]u8
	defer mem.zero_explicit(&body, size_of(body))
	leaf: Review_Leaf
	bytes := body[:int(p.body_size)]
	if !files.read(s.dir, review_leaf(p.id, ".body", &leaf), bytes) ||
	   string(bytes) != string(frozen.plan.body) {return false}
	claim := Calendar_Claim{physical = physical}
	claim.tag = review_claim_tag(s, p, &claim.physical)
	return files.create_once(s.dir, review_leaf(p.id, ".claim", &leaf), (cast(^[size_of(claim)]u8)&claim)[:]) == .Durable &&
	       review_discard_body(s, p) && review_dispatch_matches(s, p, physical)
}

@(private)
review_receipt_tag :: proc(s: ^Review_Store, claim: ^Calendar_Claim, data: ^review.Receipt) -> review.Digest {
	return review_mac(s, "receipt", claim.tag[:], (cast(^[size_of(review.Receipt)]u8)data)[:])
}

@(private)
review_receipt_valid :: proc(r: review.Receipt) -> bool {
	switch r.state {
	case .Applied:
		if r.result == {} || r.bytes == 0 || r.bytes > CHANGE_LIMIT || r.count != 1 {return false}
		padding := false
		for c in r.id {
			if c == 0 {
				padding = true
				continue
			}
			if padding || !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') {
				return false
			}
		}
		return true
	case .Rejected, .Not_Sent, .Unknown: return r.result == {} && r.bytes == 0 && r.count == 0 && r.id == {}
	case .Accepted_Unread: return r.result == {} && r.bytes == 0 && r.count == 1 && r.id == {}
	case .Unavailable, .Ready, .Expired, .Pending, .Partial: return false
	}
	return false
}

@(private)
review_read_receipt :: proc(s: ^Review_Store, p: ^Review_Plan, claim: ^Calendar_Claim) -> (review.Receipt, bool) {
	leaf: Review_Leaf
	record: Calendar_Receipt
	if !files.read(s.dir, review_leaf(p.id, ".receipt", &leaf), (cast(^[size_of(record)]u8)&record)[:]) ||
	   !review_receipt_valid(record.data) || !review_equal(record.tag, review_receipt_tag(s, claim, &record.data)) {
		return {}, false
	}
	return record.data, true
}

// Check only a result the host already has. The receipt cannot supply the
// result bytes or authorize a new submission.
review_result_matches :: proc(s: ^Review_Store, p: ^Review_Plan, physical: review.Physical, output: []u8) -> bool {
	claim, ok := review_claim_load(s, p)
	if !ok || claim.physical != physical {return false}
	receipt, authenticated := review_read_receipt(s, p, &claim)
	return authenticated && receipt.state == .Applied && u64(receipt.bytes) == u64(len(output)) &&
	       review_equal(receipt.result, saved_bytes_digest(output))
}

review_finish :: proc(s: ^Review_Store, p: ^Review_Plan, physical: review.Physical, data: review.Receipt) -> bool {
	claim, ok := review_claim_load(s, p)
	if !ok || claim.physical != physical || !review_receipt_valid(data) {return false}
	record := Calendar_Receipt{data = data}
	record.tag = review_receipt_tag(s, &claim, &record.data)
	leaf: Review_Leaf
	if !files.publish(s.dir, review_leaf(p.id, ".receipt", &leaf), (cast(^[size_of(record)]u8)&record)[:]) {return false}
	checked, authenticated := review_read_receipt(s, p, &claim)
	return authenticated && checked == data
}

review_status :: proc(s: ^Review_Store, p: ^Review_Plan, now: i64) -> (review.State, review.Receipt) {
	if !review_disk_matches(s, p) {return .Unavailable, {}}
	if !review_unused(s, p) {
		claim, valid := review_claim_load(s, p)
		if !valid || !review_discard_body(s, p) {return .Unknown, {}}
		record, authenticated := review_read_receipt(s, p, &claim)
		if !authenticated {return .Unknown, {}}
		return record.state, record
	}
	if now >= i64(p.expires) && review_discard_body(s, p) {return .Expired, {}}
	if review_current(p, now) {
		storage: [spec.MAX_BODY]u8
		defer mem.zero_explicit(&storage, size_of(storage))
		body := storage[:int(p.body_size)]
		leaf: Review_Leaf
		if files.read(s.dir, review_leaf(p.id, ".body", &leaf), body) && review_equal(saved_bytes_digest(body), p.body_digest) {
			return .Ready, {}
		}
	}
	return .Unavailable, {}
}

// Reopen may compare spent evidence. A truncated or substituted claim or
// receipt cannot authorize it. The host journal still owns result recovery.
review_recovery_valid :: proc(s: ^Review_Store, p: ^Review_Plan) -> bool {
	if review_unused(s, p) {return review_disk_matches(s, p)}
	claim, valid := review_claim_load(s, p)
	if !valid {return false}
	leaf: Review_Leaf
	name := review_leaf(p.id, ".receipt", &leaf)
	if review_absent(s.dir, name) {return true}
	_, authenticated := review_read_receipt(s, p, &claim)
	return authenticated
}
