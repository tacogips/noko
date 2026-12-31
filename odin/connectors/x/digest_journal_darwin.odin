package x

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import "core:sys/posix"
import "core:time"
import clock "../../taskreconcile"
import fs "../../darwinfs"
import journal "../intentstore"
import soc "../soceffects"
import "spec"

@(private)
Digest_Record_Kind :: enum u8 {Invalid, Preview, Claim, Stage, Receipt}

@(private)
Digest_Record :: struct #packed {
	magic: [8]u8,
	kind: Digest_Record_Kind,
	result: soc.Category,
	id: soc.Intent_ID,
	binding, input, resource, preview, launch: soc.Digest,
	prior_parent, next_parent: Digest_Identity,
	prior, next: Digest_Image,
	staging_name: [128]u8,
	issued, expires, issued_tick, stamp: i64le,
	tag: soc.Digest,
}

@(private)
DIGEST_MAGIC :: [8]u8{'X','D','I','G','E','S','T',1}

@(private)
digest_record_bytes :: proc(r: ^Digest_Record) -> []u8 {
	return (cast(^[size_of(Digest_Record)]u8)r)[:]
}

@(private)
digest_record_tag :: proc(r: ^Digest_Record, key: ^soc.Digest) -> soc.Digest {
	h: hmac.Context
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, digest_record_bytes(r)[:offset_of(Digest_Record, tag)])
	tag: soc.Digest
	hmac.final(&h, tag[:])
	return tag
}

@(private)
digest_digest_equal :: proc(a, b: soc.Digest) -> bool {
	left, right := a, b
	return crypto.compare_constant_time(left[:], right[:]) == 1
}

@(private)
digest_record_name :: proc(kind: Digest_Record_Kind, rec: ^Digest_Record) -> [128]u8 {
	switch kind {
	case .Preview: return digest_nonce_name(DIGEST_RESERVED + "plan-", rec.id[:])
	case .Claim: return digest_nonce_name(DIGEST_RESERVED + "claim-", rec.resource[:])
	case .Stage: return digest_nonce_name(DIGEST_RESERVED + "staged-", rec.id[:])
	case .Receipt: return digest_nonce_name(DIGEST_RESERVED + "receipt-", rec.id[:])
	case .Invalid: return {}
	}
	return {}
}

@(private)
digest_record_read :: proc(call: ^Digest_Call, kind: Digest_Record_Kind,
                            id: soc.Intent_ID) -> (Digest_Record, Digest_Disk_Result) {
	key := Digest_Record{id = id, resource = call.resource}
	name := digest_record_name(kind, &key)
	path := cstring(&name[0])
	fd := posix.openat(call.storage.root.root, path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, .Missing if posix.errno() == .ENOENT else .Unsafe}
	r: Digest_Record
	st, check: posix.stat_t
	valid := journal.private_input_stat(fd, &st) && journal.read_open(fd, digest_record_bytes(&r)) &&
	         r.magic == DIGEST_MAGIC && r.kind == kind && r.resource == call.resource &&
	         (kind == .Claim || r.id == id) && r.id != {} &&
	         digest_digest_equal(r.tag, digest_record_tag(&r, call.ctx.key)) &&
	         posix.fstatat(call.storage.root.root, path, &check, {.SYMLINK_NOFOLLOW}) == .OK &&
	         digest_same_stat(st, check) && journal.sync_payload(fd)
	closed := posix.close(fd) == .OK
	if !closed || !valid || posix.fsync(call.storage.root.root) != .OK {return {}, .Unsafe}
	return r, .Found
}

@(private)
digest_record_write :: proc(call: ^Digest_Call, r: ^Digest_Record, kind: Digest_Record_Kind) -> bool {
	r.kind = kind
	r.tag = digest_record_tag(r, call.ctx.key)
	name := digest_record_name(kind, r)
	dir := call.storage.root.root
	parent := Digest_Parent{fd = dir}
	stage, staged := digest_stage(&parent, string(digest_record_bytes(r)))
	if !staged {return false}
	if !fs.rename_exclusive(i32(dir), cstring(&stage.name[0]), i32(dir), cstring(&name[0])) {
		digest_unstage(dir, &stage)
		return false
	}
	return posix.fsync(dir) == .OK
}

@(private)
digest_remove_claim :: proc(call: ^Digest_Call, r: ^Digest_Record) -> bool {
	existing, found := digest_record_read(call, .Claim, {})
	if found == .Missing {return true}
	if found != .Found || existing.id != r.id {return false}
	name := digest_record_name(.Claim, r)
	return posix.unlinkat(call.storage.root.root, cstring(&name[0]), {}) == .OK &&
	       posix.fsync(call.storage.root.root) == .OK
}

@(private)
digest_lock :: proc(call: ^Digest_Call) -> posix.FD {
	return journal.lock_private(call.storage.root.root, DIGEST_RESERVED + "lock")
}

@(private)
digest_lock_current :: proc(call: ^Digest_Call, lock: posix.FD) -> bool {
	st, by_name: posix.stat_t
	return journal.private_regular(lock, 0) && posix.fstat(lock, &st) == .OK &&
	       posix.fstatat(call.storage.root.root, DIGEST_RESERVED + "lock", &by_name, {.SYMLINK_NOFOLLOW}) == .OK &&
	       digest_same_stat(st, by_name)
}

@(private)
digest_cut :: proc(call: ^Digest_Call, at: Digest_Cut) -> bool {
	return call.ctx.fault != nil && call.ctx.fault(call.ctx.fault_user, at)
}

@(private)
digest_journal_ready :: proc(call: ^Digest_Call) -> bool {
	return call.ctx.key != nil && call.ctx.key^ != {}
}

@(private)
digest_persist :: proc(call: ^Digest_Call, input: soc.Digest, now: clock.Instant,
                        b: ^Buffer, out: []u8) -> (int, soc.Outcome) {
	update, valid := digest_update(call.input.config)
	if !valid {return 0, {category = .Invalid}}
	digest_update_output(call, b, update)
	if b.failed {return 0, {category = .Invalid}}
	if update.cursor == "" {
		if call.cmd.verb != .Plan {return 0, {category = .Denied}}
		return digest_output(call, b, out, {category = .Complete})
	}
	if !digest_journal_ready(call) || call.ctx.wall_seconds == nil {return 0, {category = .Denied}}
	if call.cmd.verb == .Plan {return digest_plan(call, input, now.seconds, out)}
	lock := digest_lock(call)
	if lock < 0 {return 0, {category = .Unsent}}
	result := digest_apply(call, input, update, lock)
	if posix.close(lock) != .OK {return 0, {category = .Unknown, intent = result.intent}}
	if result.category != .Complete {return 0, result}
	return digest_output(call, b, out, result)
}

@(private)
digest_plan :: proc(call: ^Digest_Call, input: soc.Digest, stamp: i64, out: []u8) -> (int, soc.Outcome) {
	if !digest_allow(call, .Plan, call.storage.grant) || !digest_allow(call, .Read, call.storage.grant) {return 0, {category = .Denied}}
	snapshot, read := digest_snapshot(call)
	if !read {return 0, {category = .Unsent}}
	if _, valid := digest_previous(call, snapshot); !valid {return 0, {category = .Unsent}}
	issued := call.ctx.wall_seconds(call.ctx.user)
	if issued <= 0 || issued > max(i64) - soc.APPROVAL_SECONDS {return 0, {category = .Denied}}
	r := Digest_Record{magic = DIGEST_MAGIC, binding = call.binding, resource = call.resource,
		input = input, preview = call.ctx.preview, prior_parent = snapshot.parent, prior = snapshot.image,
		issued = i64le(issued), expires = i64le(issued + soc.APPROVAL_SECONDS),
		issued_tick = i64le(time.tick_now()._nsec), stamp = i64le(stamp)}
	crypto.rand_bytes(r.id[:])
	if r.id == {} {return 0, {category = .Unsent}}
	r.kind = .Preview
	r.tag = digest_record_tag(&r, call.ctx.key)
	approval := soc.Approval{r.id, r.tag, issued, i64(r.expires)}
	render: [512]u8
	n, rendered := soc.render_approval(render[:], approval)
	if !rendered || n > call.output_bytes {return 0, {category = .Invalid}}
	if !digest_allow(call, .Plan, call.storage.grant, r.id) {return 0, {category = .Denied}}
	if !digest_record_write(call, &r, .Preview) {return 0, {category = .Unsent}}
	if !digest_allow(call, .Publish, call.storage.grant, r.id) {return 0, {category = .Denied}}
	used := copy(out, render[:n])
	return used, {category = .Complete, intent = r.id, written = used, durable = true}
}

@(private)
digest_apply_plan :: proc(call: ^Digest_Call, input: soc.Digest) -> (Digest_Record, bool) {
	approval := call.cmd.approval
	plan, found := digest_record_read(call, .Preview, approval.id)
	now := call.ctx.wall_seconds(call.ctx.user)
	tick, start := time.tick_now()._nsec, i64(plan.issued_tick)
	if found != .Found || plan.binding != call.binding || plan.input != input ||
	   plan.preview != call.ctx.preview || plan.launch != {} ||
	   !digest_digest_equal(plan.tag, approval.confirm) ||
	   now < i64(plan.issued) || now >= i64(plan.expires) || start <= 0 || tick < start ||
	   tick - start >= soc.APPROVAL_SECONDS * i64(time.Second) ||
	   (approval.issued != 0 && approval.issued != i64(plan.issued)) ||
	   (approval.expires != 0 && approval.expires != i64(plan.expires)) {return {}, false}
	return plan, true
}

@(private)
digest_check_workflow :: proc(call: ^Digest_Call, input: soc.Digest) -> soc.Category {
	if !digest_journal_ready(call) || call.ctx.wall_seconds == nil ||
	   !digest_allow(call, .Claim, call.storage.grant, call.cmd.approval.id) {return .Denied}
	plan, admitted := digest_apply_plan(call, input)
	if !admitted {return .Denied}
	if _, received := digest_record_read(call, .Receipt, plan.id); received != .Missing {return .Denied}
	if _, claimed := digest_record_read(call, .Claim, {}); claimed != .Missing {return .Unknown}
	if !digest_allow(call, .Read, call.storage.grant, plan.id) {return .Denied}
	snapshot, read := digest_snapshot(call)
	if !read {return .Unsent}
	if plan.prior != snapshot.image || plan.prior_parent != {} && plan.prior_parent != snapshot.parent {return .Denied}
	return .Complete
}

@(private)
digest_apply :: proc(call: ^Digest_Call, input: soc.Digest, update: Digest_Update,
                      lock: posix.FD) -> soc.Outcome {
	id := call.cmd.approval.id
	denied := soc.Outcome{category = .Denied, intent = id}
	uncertain := soc.Outcome{category = .Unknown, intent = id}
	if !digest_allow(call, .Claim, call.storage.grant, id) {return denied}
	plan, admitted := digest_apply_plan(call, input)
	if !admitted {return denied}
	if _, receipt := digest_record_read(call, .Receipt, id); receipt != .Missing {return denied}
	if _, claim := digest_record_read(call, .Claim, {}); claim != .Missing {return uncertain}
	if !digest_allow(call, .Read, call.storage.grant, id) {return denied}
	before, read := digest_snapshot(call)
	if !read {return {category = .Unsent, intent = id}}
	if plan.prior != before.image || plan.prior_parent != {} && plan.prior_parent != before.parent {return denied}
	plan.launch = call.ctx.launch
	image, built := digest_next_bytes(call, before, update, i64(plan.stamp))
	if !built {return {category = .Unsent, intent = id}}
	plan.next.digest = digest_sha(image)
	if !digest_lock_current(call, lock) || !digest_pin_current(call) ||
	   !digest_allow(call, .Claim, call.storage.grant, plan.id) {return denied}
	if !digest_record_write(call, &plan, .Claim) || digest_cut(call, .After_Claim) {return uncertain}
	committed := digest_replace(call, plan, image, lock)
	if committed.category != .Complete {return committed}
	if digest_cut(call, .Before_Publish) {return uncertain}
	return committed
}

@(private)
digest_replace :: proc(call: ^Digest_Call, claim: Digest_Record, image: string, lock: posix.FD) -> soc.Outcome {
	r := claim
	uncertain := soc.Outcome{category = .Unknown, intent = r.id}
	if !digest_live(call) {return digest_receipt(call, &r, .Unsent)}
	parent, resolved := digest_parent(call.storage.root.root, call.storage.relative, true)
	if resolved != .Found {return uncertain}
	closed := false
	defer if !closed {posix.close(parent.fd)}
	if r.prior_parent != {} && parent.id != r.prior_parent {return uncertain}
	staging, staged := digest_stage(&parent, image)
	if !staged {return uncertain}
	// On an interrupted operation retain an authenticated staging name
	// until the recovery path has resolved the exact old/new image.
	r.next.id, r.next_parent = staging.id, parent.id
	r.staging_name = staging.name
	if !digest_record_write(call, &r, .Stage) {return uncertain}
	if digest_cut(call, .After_Stage) {return uncertain}
	if !digest_live(call) {
		if !digest_lock_current(call, lock) || !digest_unstage(parent.fd, &staging) ||
		   posix.fsync(parent.fd) != .OK {return uncertain}
		return digest_receipt(call, &r, .Unsent)
	}
	_, kv := call.storage.target.(KV_State)
	before, _, read := digest_read_image(&parent, kv, call.backing_bytes, call.a)
	if read == .Unsafe || before != r.prior || !digest_parent_current(call, parent.id) ||
	   !digest_lock_current(call, lock) {return uncertain}
	stage_stat: posix.stat_t
	from, to := cstring(&staging.name[0]), cstring(&parent.leaf[0])
	stage_parent := parent
	copy(stage_parent.leaf[:], staging.name[:])
	stage_image, _, staged_again := digest_read_image(&stage_parent, false, call.backing_bytes, call.a)
	if staged_again != .Found || stage_image != r.next ||
	   posix.fstatat(parent.fd, from, &stage_stat, {.SYMLINK_NOFOLLOW}) != .OK ||
	   digest_identity(stage_stat) != staging.id {return uncertain}
	if !digest_pin_current(call) || !digest_allow(call, .Replace, call.storage.grant, r.id) {
		if !digest_unstage(parent.fd, &staging) || posix.fsync(parent.fd) != .OK {return uncertain}
		refused := digest_receipt(call, &r, .Unsent)
		if refused.durable {refused.category = .Denied}
		return refused
	}
	replaced := fs.rename_exclusive(i32(parent.fd), from, i32(parent.fd), to) if read == .Missing else
	            posix.renameat(parent.fd, from, parent.fd, to) == .OK
	if !replaced || digest_cut(call, .After_Replace) || digest_cut(call, .Before_Directory_Sync) {return uncertain}
	after, _, observed := digest_read_image(&parent, kv, call.backing_bytes, call.a)
	durable := observed == .Found && after == r.next && posix.fsync(parent.fd) == .OK
	close_status := posix.close(parent.fd)
	closed = true
	if !durable || close_status != .OK || !digest_parent_current(call, r.next_parent) ||
	   !digest_lock_current(call, lock) || !digest_allow(call, .Receipt, call.storage.grant, r.id) {return uncertain}
	return digest_receipt(call, &r, .Complete)
}

@(private)
digest_receipt :: proc(call: ^Digest_Call, r: ^Digest_Record, result: soc.Category) -> soc.Outcome {
	r.result = result
	unknown := soc.Outcome{category = .Unknown, intent = r.id}
	if !digest_record_write(call, r, .Receipt) || digest_cut(call, .After_Receipt) ||
	   !digest_remove_claim(call, r) {return unknown}
	return digest_receipt_outcome(r)
}

@(private)
digest_receipt_outcome :: proc(r: ^Digest_Record) -> soc.Outcome {
	return {category = r.result, intent = r.id, evidence = r.tag, durable = true,
	        phase = 1, confirmed = 1 if r.result == .Complete else 0}
}

@(private)
digest_empty_status_operands :: proc(o: spec.Operands) -> bool {
	if o.id != .Invalid || o.timeout_ms != 0 || o.correlation != "" || o.local.mode != nil ||
	   o.local.source != nil || o.attachments != nil || o.select_fields != {} ||
	   o.projection.root_alias != "" || o.projection.fields != nil {return false}
	if o.args != nil {return false}
	return true
}

// Operand-free recovery. The caller binds the exact persist-state right
// and backing from private policy, then renders the result category. No
// payload, provider call, retry or second replacement is possible here.
digest_status :: proc(ctx: ^Digest_Context, cmd: Command, allocator: mem.Allocator) -> soc.Outcome {
	if ctx == nil || cmd.verb != .Status || cmd.approval.id == {} || cmd.approval.confirm != {} ||
	   cmd.approval.issued != 0 || cmd.approval.expires != 0 || !digest_empty_status_operands(cmd.operands) ||
	   !digest_action_matches(cmd, .Persist_State) {return {category = .Denied}}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	call := Digest_Call{ctx = ctx, cmd = cmd, a = a, deadline = ctx.deadline}
	target, resolved := digest_storage(ctx.root, ctx.capability.target, "", a)
	if !resolved || !digest_bind_state(&call, target, "") || !digest_journal_ready(&call) ||
	   !digest_allow(&call, .Status, target.grant, cmd.approval.id) {return {category = .Denied}}
	lock := digest_lock(&call)
	if lock < 0 {return {category = .Unknown, intent = cmd.approval.id}}
	result := digest_reopen(&call, lock)
	if posix.close(lock) != .OK {return {category = .Unknown, intent = cmd.approval.id}}
	return result
}

@(private)
digest_reopen :: proc(call: ^Digest_Call, lock: posix.FD) -> soc.Outcome {
	id := call.cmd.approval.id
	unknown := soc.Outcome{category = .Unknown, intent = id}
	if !digest_lock_current(call, lock) {return unknown}
	plan, known := digest_record_read(call, .Preview, id)
	if known != .Found || plan.binding != call.binding || plan.preview != call.ctx.preview {return {category = .Denied, intent = id}}
	receipt, received := digest_record_read(call, .Receipt, id)
	claim, claimed := digest_record_read(call, .Claim, {})
	if received == .Found {
		if receipt.binding != plan.binding || receipt.input != plan.input || receipt.launch != call.ctx.launch ||
		   (receipt.result != .Complete && receipt.result != .Unsent) ||
		   !digest_allow(call, .Status, call.storage.grant, id) {return unknown}
		if claimed == .Found && claim.id == id && !digest_remove_claim(call, &receipt) {return unknown}
		return digest_receipt_outcome(&receipt)
	}
	if received != .Missing {return unknown}
	if claimed == .Missing || claimed == .Found && claim.id != id {return {category = .Unsent, intent = id}}
	if claimed != .Found || claim.binding != plan.binding || claim.input != plan.input ||
	   claim.prior != plan.prior || claim.prior_parent != plan.prior_parent || claim.launch != call.ctx.launch {return unknown}
	stage, staged := digest_record_read(call, .Stage, id)
	if staged == .Unsafe || staged == .Found &&
	   (stage.binding != claim.binding || stage.input != claim.input || stage.prior != claim.prior ||
	    stage.next.digest != claim.next.digest || stage.launch != claim.launch || stage.next.id == {} || stage.next_parent == {}) {return unknown}
	if !digest_allow(call, .Read, call.storage.grant, id) {return unknown}
	live, read := digest_snapshot(call, true)
	if !read || !digest_allow(call, .Receipt, call.storage.grant, id) {return unknown}
	if staged == .Found && live.parent == stage.next_parent && live.image == stage.next {
		return digest_receipt(call, &stage, .Complete)
	}
	if live.image != claim.prior || claim.prior_parent != {} && live.parent != claim.prior_parent ||
	   staged == .Found && live.parent != {} && live.parent != stage.next_parent {return unknown}
	if staged == .Found && live.parent != {} {
		parent, resolved := digest_parent(call.storage.root.root, call.storage.relative, false)
		if resolved != .Found {return unknown}
		orphan := Digest_Stage{stage.staging_name, stage.next.id}
		removed := parent.id == stage.next_parent && digest_unstage(parent.fd, &orphan) && posix.fsync(parent.fd) == .OK
		closed := posix.close(parent.fd) == .OK
		if !removed || !closed {return unknown}
	}
	return digest_receipt(call, &claim, .Unsent)
}
