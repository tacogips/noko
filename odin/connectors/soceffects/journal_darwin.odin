package soc_effects

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:mem"
import "core:sys/posix"
import store "../intentstore"

@(private)
Record :: struct #packed {
	magic: [8]u8,
	kind: Kind,
	family: Family,
	operation: u16le,
	id, previous: Intent_ID,
	owner, rights, generation, resource, action, plan, launch, parent, wire, evidence: Digest,
	issued, expires, issued_tick: i64le,
	phases, ordinal: u32le,
	acknowledged: u64le,
	category: Category,
	correlation_len: u16le,
	correlation: [MAX_ID]u8,
	tag: Digest,
}

@(private)
Kind :: enum u8 {Invalid, Preview, Consumed, Action, Claim, Receipt, Resolution, Submission_Lock, Processing_Poll}

@(private)
Read_Record :: enum u8 {Missing, Invalid, Verified}

@(private)
Leaf :: [128]u8

@(private)
hex_write :: proc(out, data: []u8) {
	digits := "0123456789abcdef"
	for byte, index in data {
		out[2*index] = digits[byte >> 4]
		out[2*index+1] = digits[byte & 15]
	}
}

@(private)
record_leaf :: proc(id: Intent_ID, kind: Kind, ordinal: u32 = 0) -> Leaf {
	name: Leaf
	n := copy(name[:], "social-v1-")
	id := id
	hex_write(name[n:], id[:])
	n += 2 * len(id)
	name[n], name[n+1] = '-', '0' + u8(kind)
	n += 2
	if ordinal != 0 {
		phase := u32be(ordinal)
		hex_write(name[n:], (cast(^[4]u8)&phase)[:])
	}
	return name
}

@(private)
action_leaf :: proc(record: ^Record) -> Leaf {
	h: hash.Context
	hash.init(&h, .SHA256)
	text_frame(&h, "noko.social.action.v1")
	number_frame(&h, u64(record.family))
	frame(&h, record.owner[:])
	frame(&h, record.resource[:])
	frame(&h, record.action[:])
	digest := finish(&h)
	name: Leaf
	n := copy(name[:], "social-action-v1-")
	hex_write(name[n:], digest[:])
	n += 2 * len(digest)
	hex_write(name[n:], record.previous[:])
	return name
}

@(private)
mac :: proc(record: ^Record, key: ^Digest) -> Digest {
	h: hmac.Context
	defer mem.zero_explicit(&h, size_of(h))
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, (cast(^[size_of(Record)]u8)record)[:offset_of(Record, tag)])
	out: Digest
	hmac.final(&h, out[:])
	return out
}

@(private)
equal_digest :: proc(a, b: Digest) -> bool {
	a, b := a, b
	return crypto.compare_constant_time(a[:], b[:]) == 1
}

@(private)
record_create :: proc(ctx: ^Context, leaf: Leaf, record: ^Record) -> store.Publication {
	if !journal_ready(ctx) {return .Uncertain}
	authenticate(ctx, record)
	name := leaf
	return store.create_once(ctx.dir, cstring(&name[0]), (cast(^[size_of(Record)]u8)record)[:])
}

@(private)
record_read :: proc(ctx: ^Context, leaf: Leaf, kind: Kind) -> (Record, Read_Record) {
	if !journal_ready(ctx) {return {}, .Invalid}
	name := leaf
	fd := posix.openat(ctx.dir, cstring(&name[0]), {.RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return {}, (.Missing if posix.errno() == .ENOENT else .Invalid)}
	record: Record
	read := store.read_open(fd, (cast(^[size_of(Record)]u8)&record)[:])
	verified := read && (record.magic == journal_magic(VERSION) ||
		(record.family == .X && processing_chain(&record))) &&
		record.kind == kind && record.id != {} && record.plan != {} &&
		record.correlation_len <= MAX_ID && safe_id(correlation(&record)) &&
		equal_digest(record.tag, mac(&record, ctx.key))
	synced := verified && store.sync_payload(fd)
	closed := posix.close(fd) == .OK
	if !synced || !closed || posix.fsync(ctx.dir) != .OK {return {}, .Invalid}
	return record, .Verified
}

@(private)
journal_ready :: proc(ctx: ^Context) -> bool {
	return ctx != nil && ctx.key != nil && ctx.key^ != {} && store.private_directory(ctx.dir)
}

@(private)
related :: proc(a, b: ^Record) -> bool {
	return a.magic == b.magic && a.id == b.id && a.family == b.family && a.operation == b.operation &&
		a.owner == b.owner && a.rights == b.rights && a.generation == b.generation &&
		a.resource == b.resource && a.action == b.action && a.plan == b.plan && a.phases == b.phases &&
		a.previous == b.previous && a.issued == b.issued && a.expires == b.expires && a.issued_tick == b.issued_tick
}

@(private)
belongs :: proc(record: ^Record, access: Access) -> bool {
	return record.family == access.family && u16(record.operation) == access.operation && record.owner == access.owner
}

@(private)
correlation :: proc(record: ^Record) -> string {
	return string(record.correlation[:record.correlation_len])
}

@(private)
child :: proc(base: ^Record, kind: Kind, ordinal: u32, parent: Digest) -> Record {
	return {
		magic = base.magic, kind = kind, id = base.id, previous = base.previous, family = base.family, operation = base.operation,
		owner = base.owner, rights = base.rights, generation = base.generation, resource = base.resource, action = base.action,
		plan = base.plan, issued = base.issued, expires = base.expires, issued_tick = base.issued_tick, phases = base.phases,
		launch = base.launch, ordinal = u32le(ordinal), parent = parent,
	}
}

@(private)
outcome :: proc(record: ^Record, confirmed: u32, durable: bool) -> Outcome {
	return {category = record.category, intent = record.id, phase = u32(record.ordinal),
		confirmed = confirmed, correlation = record.correlation, correlation_len = u16(record.correlation_len),
		evidence = record.evidence, acknowledged = u64(record.acknowledged), durable = durable}
}

@(private)
put_receipt :: proc(record: ^Record, receipt: Receipt) {
	record.category, record.evidence = receipt.category, receipt.evidence
	record.acknowledged = u64le(receipt.acknowledged)
	record.correlation_len = u16le(len(receipt.correlation))
	copy(record.correlation[:], receipt.correlation)
}

@(private)
resource_leaf :: proc(record: ^Record) -> Leaf {
	h: hash.Context
	hash.init(&h, .SHA256)
	text_frame(&h, "noko.social.resource.v1")
	number_frame(&h, u64(record.family))
	frame(&h, record.owner[:])
	frame(&h, record.resource[:])
	digest := finish(&h)
	name: Leaf
	n := copy(name[:], "social-lock-v1-")
	hex_write(name[n:], digest[:])
	return name
}

@(private)
authenticate :: proc(ctx: ^Context, record: ^Record) {
	if record.magic == {} {record.magic = journal_magic(VERSION)}
	record.tag = mac(record, ctx.key)
}

@(private)
attempt_of :: proc(claim: ^Record) -> Attempt {
	return {claim.family, u16(claim.operation), claim.owner, claim.generation,
		claim.id, u32(claim.ordinal), claim.launch, claim.plan, claim.wire, claim.tag}
}

@(private)
meta_plan_apply :: proc(access: Access) -> bool {
	return access.family == .Meta_Marketing && access.operation == 24
}

@(private)
instagram_upload :: proc(access: Access) -> bool {
	return access.family == .Instagram && access.operation == 41
}

@(private)
claim_projection_required :: proc(access: Access) -> bool {
	return meta_plan_apply(access) || instagram_upload(access)
}

@(private)
PROCESSING_VERSION :: 2

@(private)
journal_magic :: proc(version: u8) -> [8]u8 {
	return {'N', 'O', 'K', 'O', 'S', 'O', 'C', version}
}

@(private)
processing_chain :: proc(record: ^Record) -> bool {
	return record.magic == journal_magic(PROCESSING_VERSION)
}
