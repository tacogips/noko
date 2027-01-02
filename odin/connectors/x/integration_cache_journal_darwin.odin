package x

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:fmt"
import "core:sys/posix"
import "core:time"
import journal "../intentstore"
import soc "../soceffects"
import "spec"

@(private)
Collect_Record_Kind :: enum u8 {Invalid, Preview, Consumed, Receipt}

@(private)
Collect_Record :: struct #packed {
	magic: [8]u8,
	kind: Collect_Record_Kind,
	category: soc.Category,
	intent: soc.Intent_ID,
	binding, input, preview, launch, paths: soc.Digest,
	before: [2]soc.Digest,
	issued, expires, tick: i64le,
	flags: u8,
	author, usage: Collect_Cache_Status,
	scope_len: u8,
	scope: [128]u8,
	parent, tag: soc.Digest,
}

@(private)
COLLECT_MAGIC :: [8]u8{'X','C','O','L','L','E','C',1}

@(private)
collection_record_bytes :: proc(record: ^Collect_Record) -> []u8 {
	return (cast(^[size_of(Collect_Record)]u8)record)[:]
}

@(private)
collection_record_tag :: proc(record: ^Collect_Record, key: ^soc.Digest) -> soc.Digest {
	h: hmac.Context
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, collection_record_bytes(record)[:offset_of(Collect_Record, tag)])
	out: soc.Digest
	hmac.final(&h, out[:])
	return out
}

@(private)
collection_record_name :: proc(kind: Collect_Record_Kind, id: soc.Intent_ID) -> [128]u8 {
	prefix := ".noko-x-collect-plan-" if kind == .Preview else
	          (".noko-x-collect-claim-" if kind == .Consumed else ".noko-x-collect-receipt-")
	bytes := id
	return digest_nonce_name(prefix, bytes[:])
}

@(private)
collection_record_load :: proc(turn: ^Collect_Invocation, kind: Collect_Record_Kind,
                                  id: soc.Intent_ID) -> (Collect_Record, Digest_Disk_Result) {
	e := turn.env.effects
	if e.key == nil || e.key^ == {} || !journal.private_directory(e.dir) {return {}, .Unsafe}
	name := collection_record_name(kind, id)
	fd := posix.openat(e.dir, cstring(&name[0]), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return {}, .Missing if posix.errno() == .ENOENT else .Unsafe}
	record: Collect_Record
	opened := journal.read_open(fd, collection_record_bytes(&record))
	synced := opened && journal.sync_payload(fd)
	closed := posix.close(fd) == .OK
	if !synced || !closed || posix.fsync(e.dir) != .OK || record.magic != COLLECT_MAGIC ||
	   record.kind != kind || record.intent != id || record.scope_len > len(record.scope) ||
	   !digest_digest_equal(collection_record_tag(&record, e.key), record.tag) {return {}, .Unsafe}
	return record, .Found
}

@(private)
collection_record_save :: proc(turn: ^Collect_Invocation, record: ^Collect_Record,
                                  kind: Collect_Record_Kind) -> journal.Publication {
	e := turn.env.effects
	if e.key == nil || e.key^ == {} || !collection_current(turn) {return .Uncertain}
	record.magic, record.kind = COLLECT_MAGIC, kind
	record.tag = collection_record_tag(record, e.key)
	name := collection_record_name(kind, record.intent)
	return journal.create_once(e.dir, cstring(&name[0]), collection_record_bytes(record))
}

@(private)
collection_cache_identity :: proc(turn: ^Collect_Invocation) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.collect.anchor.v1")
	generation := generation_digest(&turn.primary, nil)
	owner := owner_digest(&turn.primary)
	if !turn.primary.valid {generation, owner = turn.local.generation, turn.local.owner}
	frame_bytes(&h, owner[:])
	frame_bytes(&h, generation[:])
	for &slot in turn.caches {
		frame_number(&h, u64(slot.file.root.root >= 0))
		if slot.file.root.root < 0 {continue}
		frame_number(&h, u64(slot.identity.device))
		frame_number(&h, u64(slot.identity.inode))
		frame(&h, slot.file.root.path)
		frame(&h, slot.file.leaf)
		frame(&h, slot.access.scope)
		for &bound in slot.bindings {
			frame(&h, bound.need.right.name)
			frame(&h, bound.need.target)
			frame(&h, bound.need.file_root)
		}
	}
	return finish(&h)
}

@(private)
collection_cache_paths :: proc(cmd: ^Command) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.collect.paths.v1")
	frame(&h, cmd.account)
	start := 0
	if _, pinned := cmd.operands.local.source.(spec.File_Ref); pinned {start = 1}
	for path in cmd.read_grants[start:] {frame(&h, path)}
	for grant in cmd.related {frame(&h, grant.right.name); frame(&h, grant.account)}
	return finish(&h)
}

@(private)
collection_cache_plan :: proc(turn: ^Collect_Invocation, cmd: ^Command, needs: Collect_Needs,
                                out: []u8) -> soc.Outcome {
	e := turn.env.effects
	if e.key == nil || e.key^ == {} || !journal.private_directory(e.dir) ||
	   len(needs.scope) > 128 || !collection_current(turn) {return {category = .Denied}}
	h: hash.Context
	digest_init(&h, "noko.x.collect.input.v1")
	input := needs.input_digest
	frame_bytes(&h, input[:])
	frame_bytes(&h, turn.pin.identity[:])
	frame(&h, cmd.operands.correlation)
	frame_number(&h, u64(cmd.operands.timeout_ms))
	r := Collect_Record{binding = collection_cache_identity(turn), input = finish(&h),
		preview = turn.preview, paths = collection_cache_paths(cmd), flags = u8(needs.author_cache)+2*u8(needs.usage_cache)+4*u8(!turn.primary.valid),
		scope_len = u8(len(needs.scope))}
	copy(r.scope[:], needs.scope)
	for slot, i in turn.caches {r.before[i] = slot.prior.version}
	if cmd.verb == .Plan {
		now := e.wall_seconds(e.user)
		if now <= 0 || now > max(i64)-soc.APPROVAL_SECONDS {return {category = .Denied}}
		r.issued, r.expires, r.tick = i64le(now), i64le(now+soc.APPROVAL_SECONDS), i64le(time.tick_now()._nsec)
		crypto.rand_bytes(r.intent[:])
		if r.intent == {} || collection_record_save(turn, &r, .Preview) != .Durable {return {category = .Unsent}}
		n, rendered := soc.render_approval(out, {r.intent, r.tag, now, now+soc.APPROVAL_SECONDS})
		if !rendered {return {category = .Unsent, intent = r.intent}}
		line := buffer_start(len(out)-n, turn.allocator)
		put(&line, `{"operation":"collect","maxReads":`)
		write_value(&line, u64(needs.max_reads))
		put(&line, `,"rights":[`)
		quoted(&line, "collect")
		for grant in cmd.related {
			put(&line, ",")
			quoted(&line, grant.right.name)
		}
		put(&line, `],"priorVersions":[`)
		for &fingerprint, i in r.before {
			if (r.flags & (u8(1)<<u8(i))) == 0 {continue}
			if i == 1 && (r.flags & 1) != 0 {put(&line, ",")}
			digest: [64]u8
			digest_hex(fingerprint, &digest)
			quoted(&line, string(digest[:]))
		}
		put(&line, "]}\n")
		if line.failed {return {category = .Unsent, intent = r.intent}}
		n += copy(out[n:], buffer_text(&line))
		return {category = .Complete, intent = r.intent, written = n, durable = true}
	}
	id := cmd.approval.id
	original, found := collection_record_load(turn, .Preview, id)
	if found != .Found || original.flags != r.flags || original.paths != r.paths ||
	   original.binding != r.binding || original.input != r.input || original.preview != r.preview ||
	   original.scope != r.scope || !digest_digest_equal(original.tag, cmd.approval.confirm) {
		return {category = .Denied}
	}
	if turn.binding_only && !turn.fresh {return {category = .Complete, intent = id}}
	now, tick := e.wall_seconds(e.user), time.tick_now()._nsec
	if original.before != r.before || i64(original.tick) <= 0 || tick < i64(original.tick) ||
	   tick-i64(original.tick) >= i64(time.Second)*soc.APPROVAL_SECONDS ||
	   now < i64(original.issued) || now >= i64(original.expires) {return {category = .Denied}}
	if _, claimed := collection_record_load(turn, .Consumed, id); claimed != .Missing {return {category = .Unknown, intent = id}}
	if turn.binding_only {return {category = .Complete, intent = id}}
	r.intent, r.parent, r.launch = id, original.tag, turn.launch
	switch collection_record_save(turn, &r, .Consumed) {
	case .Durable:
		turn.claim = r
		claimed := collection_cache_claim(turn, &r)
		closed := true
		for &slot in turn.caches {
			if slot.lock < 0 {continue}
			if posix.close(slot.lock) != .OK {closed = false}
			slot.lock = -1
		}
		if !claimed || !closed {return {category = .Unknown, intent = id}}
		return {category = .Complete, intent = id, durable = true}
	case .Uncertain, .Exists: return {category = .Unknown, intent = id}
	}
	return {category = .Unknown, intent = id}
}

@(private)
collection_cache_summary :: proc(out: []u8, result: soc.Outcome) -> soc.Outcome {
	r := result
	if len(out) < 128 {return {category = .Invalid}}
	text := fmt.bprintf(out, "{{\"category\":\"%v\",\"durable\":%v}}\n", r.category, r.durable)
	r.written = len(text)
	return r
}

@(private)
collection_file_claim_name :: proc(slot: ^Collection_Cache, prefix: string) -> [128]u8 {
	h: hash.Context
	digest_init(&h, "noko.x.collect.backing.v1")
	frame_number(&h, u64(slot.identity.device))
	frame_number(&h, u64(slot.identity.inode))
	frame(&h, slot.file.leaf)
	identity := finish(&h)
	return digest_nonce_name(prefix, identity[:])
}

// Keep one durable unresolved owner per backing. A fresh approval cannot
// overwrite a disputed write to that backing, even from a different turn
// or when a request enables a different combination of caches.
@(private)
collection_cache_claim :: proc(t: ^Collect_Invocation, record: ^Collect_Record) -> bool {
	dir := t.env.effects.dir
	for &slot in t.caches {
		if slot.file.root.root < 0 {continue}
		name := collection_file_claim_name(&slot, ".noko-x-collect-lock-")
		slot.lock = journal.lock_private(dir, cstring(&name[0]))
		if slot.lock < 0 {return false}
	}
	for &slot in t.caches {
		if slot.lock < 0 {continue}
		leaf := collection_file_claim_name(&slot, ".noko-x-collect-active-")
		previous: soc.Intent_ID
		known := journal.read(dir, cstring(&leaf[0]), previous[:])
		if known {
			claim, claimed := collection_record_load(t, .Consumed, previous)
			receipt, settled := collection_record_load(t, .Receipt, previous)
			if claimed != .Found || settled != .Found || receipt.parent != claim.tag ||
			   claim.intent != previous || previous == record.intent ||
			   (receipt.category != .Complete && receipt.category != .Partial) ||
			   posix.unlinkat(dir, cstring(&leaf[0]), {}) != .OK || posix.fsync(dir) != .OK {return false}
		}
		if !collection_current(t) {return false}
		if journal.create_once(dir, cstring(&leaf[0]), record.intent[:]) != .Durable {return false}
	}
	return true
}
