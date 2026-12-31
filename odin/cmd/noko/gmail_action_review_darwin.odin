#+build darwin
package main

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import "core:sys/posix"
import ga "../../connectors/gmail/spec"
import gw "../../connectors/gmailwrite"
import hex "../../connectors/gmailwrite/intent"
import files "../../connectors/intentstore"
import review "../../connectors/productivityreview"

@(private)
Gmail_Action_Key :: [32]u8
@(private)
GMAIL_ACTION_REVIEW_DIR :: cstring("gmail-action-reviews")
@(private)
GMAIL_ACTION_REVIEW_KEY :: cstring("gmail-action-v1.key")

@(private)
Gmail_Action_Review :: struct #packed {
	id: review.ID,
	operation: u8,
	account, binding, preview, request, original: review.Digest,
	storage: [2]u64be,
	body_bytes, upload_bytes: u32be,
	body_hash, upload_hash: review.Digest,
	issue, end: i64be,
	tag: review.Digest,
}

@(private)
Gmail_Action_Claim :: struct #packed {
	physical: review.Physical,
	tag: review.Digest,
}

@(private)
Gmail_Action_Evidence :: struct #packed {
	receipt: review.Receipt,
	tag: review.Digest,
}

@(private)
gmail_action_mac :: proc(key: ^Gmail_Action_Key, purpose: string, parts: ..[]u8) -> (d: review.Digest) {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	defer mem.zero_explicit(&ctx, size_of(ctx))
	gmail_action_mac_frame(&ctx, transmute([]u8)string("noko/productivity/gmail-action/v1"))
	gmail_action_mac_frame(&ctx, transmute([]u8)purpose)
	for p in parts {gmail_action_mac_frame(&ctx, p)}
	hmac.final(&ctx, d[:])
	return
}

@(private)
gmail_action_mac_frame :: proc(ctx: ^hmac.Context, data: []u8) {
	n := u64be(len(data))
	hmac.update(ctx, (cast(^[8]u8)&n)[:])
	hmac.update(ctx, data)
}

@(private)
gmail_action_equal :: proc(a, b: review.Digest) -> bool {
	left, right := a, b
	return crypto.compare_constant_time(left[:], right[:]) == 1
}

@(private)
gmail_action_review_open :: proc(app: posix.FD, create: bool) -> posix.FD {
	if !files.private_directory(app) {return -1}
	dir := posix.openat(app, GMAIL_ACTION_REVIEW_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 && create && posix.errno() == .ENOENT {
		if posix.mkdirat(app, GMAIL_ACTION_REVIEW_DIR, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return -1}
		dir = posix.openat(app, GMAIL_ACTION_REVIEW_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if dir < 0 {return -1}
	if !gmail_action_review_linked(app, dir) || create && posix.fsync(app) != .OK {
		_ = posix.close(dir)
		return -1
	}
	return dir
}

@(private)
gmail_action_review_linked :: proc(app, dir: posix.FD) -> bool {
	held, linked: posix.stat_t
	return files.private_directory(dir) && posix.fstat(dir, &held) == .OK &&
	       posix.fstatat(app, GMAIL_ACTION_REVIEW_DIR, &linked, {.SYMLINK_NOFOLLOW}) == .OK &&
	       held.st_dev == linked.st_dev && held.st_ino == linked.st_ino
}

@(private)
gmail_action_storage :: proc(dir: posix.FD) -> [2]u64be {
	info: posix.stat_t
	if !files.private_directory(dir) || posix.fstat(dir, &info) != .OK {return {}}
	return {u64be(info.st_dev), u64be(info.st_ino)}
}

@(private)
gmail_action_review_key :: proc(dir: posix.FD, create: bool, key: ^Gmail_Action_Key) -> bool {
	if !files.private_directory(dir) {return false}
	if create && gmail_action_absent(dir, GMAIL_ACTION_REVIEW_KEY) {
		candidate: Gmail_Action_Key
		defer mem.zero_explicit(&candidate, size_of(candidate))
		crypto.rand_bytes(candidate[:])
		if candidate == {} {return false}
		_ = files.publish(dir, GMAIL_ACTION_REVIEW_KEY, candidate[:])
	}
	return files.read(dir, GMAIL_ACTION_REVIEW_KEY, key[:]) && key^ != {}
}

@(private)
gmail_action_absent :: proc(dir: posix.FD, leaf: cstring) -> bool {
	info: posix.stat_t
	return posix.fstatat(dir, leaf, &info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private)
Gmail_Action_Leaf :: [64]u8

@(private)
gmail_action_leaf :: proc(id: review.ID, suffix: string, leaf: ^Gmail_Action_Leaf) -> cstring {
	value := id
	leaf^ = {}
	_ = hex.hex_encode(value[:], leaf[:32])
	copy(leaf[32:], suffix)
	return cstring(&leaf[0])
}

@(private)
gmail_action_plan_bytes :: proc(p: ^Gmail_Action_Review) -> []u8 {
	return (cast(^[size_of(Gmail_Action_Review)]u8)p)[:]
}

@(private)
gmail_action_review_save :: proc(dir: posix.FD, key: ^Gmail_Action_Key, plan: ^Gmail_Action_Review, frozen: ^gw.Saved_Plan) -> bool {
	plan.storage = gmail_action_storage(dir)
	if plan.storage == {} || len(frozen.body) > gw.SAVED_MAX_BODY || len(frozen.upload) > gw.MAX_MESSAGE ||
	   plan.issue <= 0 || i64(plan.issue) > max(i64) - review.TTL {return false}
	plan.end = plan.issue + review.TTL
	crypto.rand_bytes(plan.id[:])
	if plan.id == {} {return false}
	plan.body_bytes, plan.upload_bytes = u32be(len(frozen.body)), u32be(len(frozen.upload))
	plan.body_hash, plan.upload_hash = gw.saved_hash(frozen.body), gw.saved_hash(frozen.upload)
	plan.original = frozen.original
	plan.tag = gmail_action_mac(key, "preview", gmail_action_plan_bytes(plan)[:offset_of(Gmail_Action_Review, tag)])
	name: Gmail_Action_Leaf
	body_written, upload_written, success := false, false, false
	defer if !success {
		if body_written {_ = posix.unlinkat(dir, gmail_action_leaf(plan.id, ".body", &name), {})}
		if upload_written {_ = posix.unlinkat(dir, gmail_action_leaf(plan.id, ".upload", &name), {})}
		if body_written || upload_written {_ = posix.fsync(dir)}
	}
	if len(frozen.body) != 0 {
		if !files.publish(dir, gmail_action_leaf(plan.id, ".body", &name), frozen.body) {return false}
		body_written = true
	}
	if len(frozen.upload) != 0 {
		if !files.publish(dir, gmail_action_leaf(plan.id, ".upload", &name), frozen.upload) {return false}
		upload_written = true
	}
	success = files.publish(dir, gmail_action_leaf(plan.id, ".review", &name), gmail_action_plan_bytes(plan))
	return success
}

@(private)
gmail_action_review_load :: proc(dir: posix.FD, key: ^Gmail_Action_Key, id: review.ID) -> (Gmail_Action_Review, bool) {
	record: Gmail_Action_Review
	leaf: Gmail_Action_Leaf
	if id == {} || !files.read(dir, gmail_action_leaf(id, ".review", &leaf), gmail_action_plan_bytes(&record)) ||
	   record.id != id || record.storage == {} || record.storage != gmail_action_storage(dir) ||
	   ga.get(ga.ID(record.operation)).id == .Invalid || record.issue <= 0 ||
	   i64(record.issue) > max(i64) - review.TTL || record.end != record.issue + review.TTL ||
	   record.body_bytes > gw.SAVED_MAX_BODY || record.upload_bytes > gw.MAX_MESSAGE ||
	   !gmail_action_equal(record.tag, gmail_action_mac(key, "preview", gmail_action_plan_bytes(&record)[:offset_of(Gmail_Action_Review, tag)])) {
		return {}, false
	}
	return record, true
}

@(private)
gmail_action_review_unused :: proc(dir: posix.FD, id: review.ID) -> bool {
	leaf: Gmail_Action_Leaf
	return gmail_action_absent(dir, gmail_action_leaf(id, ".claim", &leaf)) &&
	       gmail_action_absent(dir, gmail_action_leaf(id, ".receipt", &leaf))
}

@(private)
gmail_action_review_current :: proc(record: ^Gmail_Action_Review, dir: posix.FD) -> bool {
	now := gmail_workflow_now(nil)
	return now >= i64(record.issue) && now < i64(record.end) && gmail_action_review_unused(dir, record.id)
}

@(private)
gmail_action_review_payload :: proc(dir: posix.FD, plan: ^Gmail_Action_Review, a: mem.Allocator) -> (gw.Saved_Plan, bool) {
	payload := gw.Saved_Plan{original = plan.original, allocator = a}
	ready := false
	defer if !ready {gw.saved_plan_destroy(&payload)}
	name: Gmail_Action_Leaf
	body, e1 := make([]u8, int(plan.body_bytes), a)
	if e1 != nil {return {}, false}
	payload.body = body
	upload, e2 := make([]u8, int(plan.upload_bytes), a)
	if e2 != nil {return {}, false}
	payload.upload = upload
	if len(body) != 0 && !files.read(dir, gmail_action_leaf(plan.id, ".body", &name), body) ||
	   len(upload) != 0 && !files.read(dir, gmail_action_leaf(plan.id, ".upload", &name), upload) ||
	   gw.saved_hash(body) != plan.body_hash || gw.saved_hash(upload) != plan.upload_hash {return {}, false}
	ready = true
	return payload, true
}

@(private)
gmail_action_review_discard :: proc(dir: posix.FD, p: ^Gmail_Action_Review) -> bool {
	leaf: Gmail_Action_Leaf
	a := posix.unlinkat(dir, gmail_action_leaf(p.id, ".body", &leaf), {}) == .OK || posix.errno() == .ENOENT
	b := posix.unlinkat(dir, gmail_action_leaf(p.id, ".upload", &leaf), {}) == .OK || posix.errno() == .ENOENT
	return a && b && posix.fsync(dir) == .OK
}

@(private)
gmail_action_claim_load :: proc(dir: posix.FD, key: ^Gmail_Action_Key, p: ^Gmail_Action_Review) -> (Gmail_Action_Claim, bool) {
	c: Gmail_Action_Claim
	leaf: Gmail_Action_Leaf
	if !files.read(dir, gmail_action_leaf(p.id, ".claim", &leaf), (cast(^[size_of(c)]u8)&c)[:]) ||
	   !gmail_action_equal(c.tag, gmail_action_mac(key, "claim", p.tag[:], (cast(^[size_of(review.Physical)]u8)&c.physical)[:])) {
		return {}, false
	}
	return c, true
}

@(private)
gmail_action_review_consume :: proc(dir: posix.FD, key: ^Gmail_Action_Key, p: ^Gmail_Action_Review, physical: review.Physical) -> bool {
	if physical.policy == {} || physical.inode == 0 || physical.run == 0 || physical.serial == 0 ||
	   physical.wave != 0 || physical.item != 0 || p.storage != gmail_action_storage(dir) ||
	   !gmail_action_review_current(p, dir) {return false}
	c := Gmail_Action_Claim{physical = physical}
	c.tag = gmail_action_mac(key, "claim", p.tag[:], (cast(^[size_of(review.Physical)]u8)&c.physical)[:])
	leaf: Gmail_Action_Leaf
	if files.create_once(dir, gmail_action_leaf(p.id, ".claim", &leaf), (cast(^[size_of(c)]u8)&c)[:]) != .Durable {return false}
	if !gmail_action_review_discard(dir, p) {return false}
	claimed, valid := gmail_action_claim_load(dir, key, p)
	return valid && claimed == c
}

@(private)
gmail_action_review_finish :: proc(dir: posix.FD, key: ^Gmail_Action_Key, p: ^Gmail_Action_Review,
                                  physical: review.Physical, receipt: review.Receipt) -> bool {
	claim, ok := gmail_action_claim_load(dir, key, p)
	if !ok || claim.physical != physical || p.storage != gmail_action_storage(dir) {return false}
	e := Gmail_Action_Evidence{receipt = receipt}
	e.tag = gmail_action_mac(key, "receipt", claim.tag[:], (cast(^[size_of(review.Receipt)]u8)&e.receipt)[:])
	leaf: Gmail_Action_Leaf
	return files.publish(dir, gmail_action_leaf(p.id, ".receipt", &leaf), (cast(^[size_of(e)]u8)&e)[:])
}

@(private)
gmail_action_review_status :: proc(dir: posix.FD, key: ^Gmail_Action_Key, p: ^Gmail_Action_Review) -> (review.Receipt, review.State) {
	if gmail_action_review_unused(dir, p.id) {
		if gmail_workflow_now(nil) >= i64(p.end) {
			return {}, .Expired if gmail_action_review_discard(dir, p) else .Unavailable
		}
		if !gmail_action_review_current(p, dir) {return {}, .Unavailable}
		payload, ok := gmail_action_review_payload(dir, p, context.allocator)
		defer gw.saved_plan_destroy(&payload)
		if gmail_action_review_unused(dir, p.id) {return {}, .Ready if ok else .Unavailable}
	}
	if !gmail_action_review_discard(dir, p) {return {}, .Unknown}
	claim, claimed := gmail_action_claim_load(dir, key, p)
	if !claimed {return {}, .Unknown}
	e: Gmail_Action_Evidence
	name: Gmail_Action_Leaf
	if !files.read(dir, gmail_action_leaf(p.id, ".receipt", &name), (cast(^[size_of(e)]u8)&e)[:]) ||
	   !gmail_action_equal(e.tag, gmail_action_mac(key, "receipt", claim.tag[:], (cast(^[size_of(review.Receipt)]u8)&e.receipt)[:])) {
		return {}, .Unknown
	}
	return e.receipt, e.receipt.state
}
