package productivity_review

import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import files "../intentstore"

DIRECTORY :: "productivity-reviews"
@(private)
KEY_LEAF :: cstring("review-v1.key")

// Caller holds the verified app directory until close. Store owns dir and key.
Store :: struct {
	app, dir: posix.FD,
	open: bool,
	identity: Storage,
	key: Key,
	validator: Validator,
}

Claim :: struct {
	id: ID,
	physical: Physical,
	tag: Digest,
}

open_at :: proc(app: posix.FD, create: bool, validator: Validator = nil) -> (Store, bool) {
	if !files.private_directory(app) {return {}, false}
	dir := posix.openat(app, DIRECTORY, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 && create && posix.errno() == .ENOENT {
		made := posix.mkdirat(app, DIRECTORY, {.IRUSR, .IWUSR, .IXUSR})
		if made != .OK && posix.errno() != .EEXIST {return {}, false}
		dir = posix.openat(app, DIRECTORY, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if dir < 0 {return {}, false}
	store := Store{app = app, dir = dir, open = true, identity = storage_at(dir), validator = validator}
	published := false
	defer {
		if !published {_ = close(&store)}
		mem.zero_explicit(&store.key, size_of(Key))
	}
	if !linked(&store) || posix.fsync(app) != .OK {return {}, false}
	if create && absent(dir, KEY_LEAF) {
		key: Key
		defer mem.zero_explicit(&key, size_of(key))
		crypto.rand_bytes(key[:])
		if key == {} {return {}, false}
		// A concurrent planner can publish the key first. Use only the
		// authenticated directory's reopened, synced file.
		_ = files.publish(dir, KEY_LEAF, key[:])
	}
	if !files.read(dir, KEY_LEAF, store.key[:]) || store.key == {} || !linked(&store) {return {}, false}
	published = true
	return store, true
}

close :: proc(s: ^Store) -> bool {
	if s == nil {return true}
	closed := !s.open || posix.close(s.dir) == .OK
	mem.zero_explicit(&s.key, size_of(Key))
	s^ = {}
	return closed
}

@(private)
storage_at :: proc(dir: posix.FD) -> Storage {
	stat: posix.stat_t
	if !files.private_directory(dir) || posix.fstat(dir, &stat) != .OK {return {}}
	return {u64be(stat.st_dev), u64be(stat.st_ino), u64be(stat.st_uid)}
}

linked :: proc(s: ^Store) -> bool {
	node: posix.stat_t
	return s != nil && s.open && s.identity.inode != 0 && files.private_directory(s.app) &&
	       storage_at(s.dir) == s.identity &&
	       posix.fstatat(s.app, DIRECTORY, &node, {.SYMLINK_NOFOLLOW}) == .OK &&
	       posix.S_ISDIR(node.st_mode) && u64be(node.st_dev) == s.identity.device &&
	       u64be(node.st_ino) == s.identity.inode && u64be(node.st_uid) == s.identity.owner
}

@(private)
Leaf :: [80]u8

@(private)
leaf :: proc(id: ID, suffix: string, out: ^Leaf) -> cstring {
	out^ = {}
	local := id
	_ = hex_encode(local[:], out[:32])
	copy(out[32:], suffix)
	return cstring(&out[0])
}

@(private)
absent :: proc(dir: posix.FD, name: cstring) -> bool {
	info: posix.stat_t
	return posix.fstatat(dir, name, &info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private)
remove :: proc(dir: posix.FD, name: cstring) -> bool {
	removed := posix.unlinkat(dir, name, {})
	return removed == .OK || posix.errno() == .ENOENT
}

save :: proc(s: ^Store, subject: Subject, frozen: Frozen, now: i64) -> (Approval, bool) {
	if !linked(s) || now <= 0 || now > max(i64) - TTL ||
	   len(frozen.body) > BODY_LIMIT || len(frozen.upload) > UPLOAD_LIMIT {return {}, false}
	expected, valid := subject_record(subject, s.validator, true)
	if !valid {return {}, false}
	plan := Plan{
		version = 1, storage = s.identity, subject = expected, issued = i64be(now), expires = i64be(now + TTL),
		body = {u64be(len(frozen.body)), digest(frozen.body)}, upload = {u64be(len(frozen.upload)), digest(frozen.upload)},
	}
	crypto.rand_bytes(plan.id[:])
	if plan.id == {} {return {}, false}
	plan.tag = plan_tag(&s.key, &plan)
	name: Leaf
	if !files.publish(s.dir, leaf(plan.id, ".review-v1", &name), record_bytes(&plan)) {return {}, false}
	body := files.create_once(s.dir, leaf(plan.id, ".body-v1", &name), frozen.body)
	if body != .Durable {return {}, false}
	upload := files.create_once(s.dir, leaf(plan.id, ".upload-v1", &name), frozen.upload)
	if upload != .Durable {
		_ = remove(s.dir, leaf(plan.id, ".body-v1", &name))
		_ = posix.fsync(s.dir)
		return {}, false
	}
	if !linked(s) {return {}, false}
	return approval(&s.key, &plan), true
}

@(private)
load_authenticated :: proc(s: ^Store, id: ID, principal: Status_Subject) -> (Plan, bool) {
	if id == {} || !linked(s) {return {}, false}
	operation, valid := checked_operation(principal, s.validator, true)
	if !valid {return {}, false}
	name: Leaf
	plan: Plan
	if !files.read(s.dir, leaf(id, ".review-v1", &name), record_bytes(&plan)) ||
	   plan.version != 1 || plan.id != id || plan.storage != s.identity ||
	   plan.subject.family != principal.family || plan.subject.operation != operation ||
	   !equal(plan.subject.principal, principal.principal) ||
	   plan.issued <= 0 || i64(plan.issued) > max(i64) - TTL || i64(plan.expires) != i64(plan.issued) + TTL ||
	   plan.body.length > BODY_LIMIT || plan.upload.length > UPLOAD_LIMIT ||
	   !equal(plan.tag, plan_tag(&s.key, &plan)) || !linked(s) {return {}, false}
	return plan, true
}

@(private)
load_plan :: proc(s: ^Store, id: ID, subject: Subject) -> (Plan, bool) {
	plan, ok := load_authenticated(s, id, {subject.family, subject.operation, subject.principal})
	if !ok || !equal(plan.subject.binding, subject.binding) ||
	   !equal(plan.subject.preview, subject.preview) || !equal(plan.subject.request, subject.request) {
		return {}, false
	}
	return plan, true
}

@(private)
unused :: proc(s: ^Store, id: ID) -> bool {
	name: Leaf
	return absent(s.dir, leaf(id, ".claim-v1", &name)) && absent(s.dir, leaf(id, ".receipt-v1", &name))
}

@(private)
current :: proc(plan: ^Plan, now: i64) -> bool {
	return i64(plan.issued) <= now && now < i64(plan.expires)
}

// Check private storage and linkage on both ends of a bounded exact read.
// dst, when supplied, receives those same verified bytes.
@(private)
payload :: proc(dir: posix.FD, name: cstring, expected: Payload_Record, dst: Maybe([]u8) = nil) -> bool {
	fd := posix.openat(dir, name, {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {return false}
	before, after: posix.stat_t
	valid := posix.fstat(fd, &before) == .OK &&
	         files.private_regular(fd, int(expected.length))
	hash: sha2.Context_256
	sha2.init_256(&hash)
	scratch: [32768]u8
	defer mem.zero_explicit(&scratch, size_of(scratch))
	total := int(expected.length)
	destination, copying := dst.?
	valid &&= !copying || len(destination) == total
	offset := 0
	for valid && offset < total {
		n := posix.read(fd, &scratch[0], uint(min(len(scratch), total - offset)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > total - offset || n > len(scratch) {valid = false; break}
		bytes := scratch[:int(n)]
		sha2.update(&hash, bytes)
		if copying {copy(destination[offset:], bytes)}
		offset += int(n)
	}
	got: Digest
	sha2.final(&hash, got[:])
	valid &&= equal(expected.hash, got) && files.private_regular(fd, total) &&
	          posix.fstatat(dir, name, &after, {.SYMLINK_NOFOLLOW}) == .OK &&
	          before.st_dev == after.st_dev && before.st_ino == after.st_ino
	closed := posix.close(fd) == .OK
	if (!valid || !closed) && copying {mem.zero_explicit(raw_data(destination), len(destination))}
	return valid && closed
}

inspect :: proc(s: ^Store, id: ID, expected: Subject, fresh: bool, now: i64) -> (Approval, bool) {
	plan, ok := load_plan(s, id, expected)
	if !ok || now < i64(plan.issued) {return {}, false}
	name: Leaf
	if fresh && (!current(&plan, now) || !unused(s, id) ||
	   !payload(s.dir, leaf(id, ".body-v1", &name), plan.body) ||
	   !payload(s.dir, leaf(id, ".upload-v1", &name), plan.upload) || !unused(s, id)) {return {}, false}
	if !linked(s) {return {}, false}
	return approval(&s.key, &plan), true
}

// To use reviewed generated bytes, allocate exactly these sizes, load them,
// then validate them against the typed builder and call consume.
sizes :: proc(s: ^Store, id: ID, expected: Subject, now: i64) -> (int, int, bool) {
	plan, ok := load_plan(s, id, expected)
	if !ok || !current(&plan, now) || !unused(s, id) {return 0, 0, false}
	return int(plan.body.length), int(plan.upload.length), true
}

read_frozen :: proc(s: ^Store, id: ID, expected: Subject, now: i64, into: Frozen) -> bool {
	plan, ok := load_plan(s, id, expected)
	if !ok || !current(&plan, now) || !unused(s, id) {return false}
	name: Leaf
	good := payload(s.dir, leaf(id, ".body-v1", &name), plan.body, into.body) &&
	        payload(s.dir, leaf(id, ".upload-v1", &name), plan.upload, into.upload) &&
	        unused(s, id) && linked(s)
	if !good {
		mem.zero_explicit(raw_data(into.body), len(into.body))
		mem.zero_explicit(raw_data(into.upload), len(into.upload))
	}
	return good
}

@(private)
discard :: proc(s: ^Store, id: ID) -> bool {
	name: Leaf
	if !linked(s) {return false}
	body := remove(s.dir, leaf(id, ".body-v1", &name))
	upload := remove(s.dir, leaf(id, ".upload-v1", &name))
	return body && upload && posix.fsync(s.dir) == .OK && linked(s)
}

discard_body :: proc(s: ^Store, id: ID, expected: Subject, now: i64) -> bool {
	plan, ok := load_plan(s, id, expected)
	return ok && (now >= i64(plan.expires) || !unused(s, id)) && discard(s, id)
}

consume :: proc(s: ^Store, id: ID, confirm: Digest, expected: Subject, physical: Physical, frozen: Frozen, gate: Claim_Gate) -> (Claim, bool) {
	if gate.now == nil || gate.active == nil || !gate.active(gate.ctx) {return {}, false}
	now := gate.now(gate.ctx)
	plan, ok := load_plan(s, id, expected)
	if !ok || !physical_valid(physical) || !current(&plan, now) || !equal(confirm, plan.tag) ||
	   !unused(s, id) || u64be(len(frozen.body)) != plan.body.length ||
	   u64be(len(frozen.upload)) != plan.upload.length ||
	   !equal(digest(frozen.body), plan.body.hash) || !equal(digest(frozen.upload), plan.upload.hash) {return {}, false}
	name: Leaf
	if !payload(s.dir, leaf(id, ".body-v1", &name), plan.body) ||
	   !payload(s.dir, leaf(id, ".upload-v1", &name), plan.upload) || !linked(s) ||
	   !gate.active(gate.ctx) || !current(&plan, gate.now(gate.ctx)) {return {}, false}
	record := Dispatch{physical = physical}
	record.tag = dispatch_tag(&s.key, &plan, &record.physical)
	if files.create_once(s.dir, leaf(id, ".claim-v1", &name), record_bytes(&record)) != .Durable {return {}, false}
	if !discard(s, id) || !gate.active(gate.ctx) || !current(&plan, gate.now(gate.ctx)) {return {}, false}
	claim := Claim{id, physical, record.tag}
	if !dispatch_matches(s, expected, claim, physical) || !gate.active(gate.ctx) ||
	   !current(&plan, gate.now(gate.ctx)) {return {}, false}
	return claim, true
}

@(private)
load_dispatch :: proc(s: ^Store, plan: ^Plan) -> (Dispatch, bool) {
	name: Leaf
	record: Dispatch
	if !files.read(s.dir, leaf(plan.id, ".claim-v1", &name), record_bytes(&record)) ||
	   !physical_valid(record.physical) || !equal(record.tag, dispatch_tag(&s.key, plan, &record.physical)) ||
	   !linked(s) {return {}, false}
	return record, true
}

dispatch_matches :: proc(s: ^Store, expected: Subject, claim: Claim, physical: Physical) -> bool {
	plan, ok := load_plan(s, claim.id, expected)
	if !ok || claim.physical != physical {return false}
	record, verified := load_dispatch(s, &plan)
	return verified && record.physical == physical && equal(record.tag, claim.tag)
}

@(private)
load_receipt :: proc(s: ^Store, plan: ^Plan, record: ^Dispatch) -> (Receipt_Record, bool) {
	name: Leaf
	out: Receipt_Record
	if !files.read(s.dir, leaf(plan.id, ".receipt-v1", &name), record_bytes(&out)) ||
	   !receipt_valid(out.receipt) || !equal(out.tag, receipt_tag(&s.key, plan, record, &out.receipt)) ||
	   !linked(s) {return {}, false}
	return out, true
}

finish :: proc(s: ^Store, expected: Subject, claim: Claim, receipt: Receipt) -> bool {
	if !receipt_valid(receipt) {return false}
	plan, ok := load_plan(s, claim.id, expected)
	if !ok {return false}
	record, matches := load_dispatch(s, &plan)
	if !matches || record.physical != claim.physical || !equal(record.tag, claim.tag) {return false}
	out := Receipt_Record{receipt = receipt}
	out.tag = receipt_tag(&s.key, &plan, &record, &out.receipt)
	name: Leaf
	_ = files.publish(s.dir, leaf(plan.id, ".receipt-v1", &name), record_bytes(&out))
	found, durable := load_receipt(s, &plan, &record)
	return durable && out == found
}

status :: proc(s: ^Store, id: ID, expected: Status_Subject, now: i64) -> (Receipt, State) {
	plan, ok := load_authenticated(s, id, expected)
	if !ok || now < i64(plan.issued) {return {}, .Unavailable}
	if !unused(s, id) {
		if !discard(s, id) {return {}, .Unknown}
		record, consumed := load_dispatch(s, &plan)
		if !consumed {return {}, .Unknown}
		receipt, verified := load_receipt(s, &plan, &record)
		if !verified {return {}, .Unknown}
		return receipt.receipt, receipt.receipt.state
	}
	if !current(&plan, now) {
		return {}, .Expired if discard(s, id) else .Unavailable
	}
	name: Leaf
	ready := payload(s.dir, leaf(id, ".body-v1", &name), plan.body) &&
	         payload(s.dir, leaf(id, ".upload-v1", &name), plan.upload) && unused(s, id) && linked(s)
	return {}, .Ready if ready else .Unavailable
}

// Authenticated identity-only lookup for a terminal reopen. It requires the
// original compiled preview and authority, and never loads or spends bytes.
inspect_reopen :: proc(s: ^Store, id: ID, expected: Status_Subject, binding, preview: Digest,
                       now: i64) -> (Approval, Digest, bool) {
	plan, ok := load_authenticated(s, id, expected)
	if !ok || now < i64(plan.issued) || !equal(binding, plan.subject.binding) ||
	   !equal(preview, plan.subject.preview) {return {}, {}, false}
	return approval(&s.key, &plan), plan.subject.request, true
}
