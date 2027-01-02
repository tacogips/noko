package productivity_review

import "core:crypto"
import "core:crypto/hmac"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import office "../googledocs/spec"

BODY_LIMIT :: 8 * 1024 * 1024
UPLOAD_LIMIT :: 64 * 1024 * 1024

// Calendar and Gmail use their own typed operation validators. Office
// dispatch uses the shared exact identity table.
Validator :: #type proc(family: Family, operation: string) -> bool

@(private)
Key :: distinct [32]u8

@(private)
Storage :: struct #packed {device, inode, owner: u64be}

@(private)
Subject_Record :: struct #packed {
	family: Family,
	operation: [64]u8,
	principal, binding, preview, request: Digest,
}

@(private)
Payload_Record :: struct #packed {
	length: u64be,
	hash: Digest,
}

@(private)
Plan :: struct #packed {
	version: u8,
	id: ID,
	storage: Storage,
	subject: Subject_Record,
	issued, expires: i64be,
	body, upload: Payload_Record,
	tag: Digest,
}

@(private)
Dispatch :: struct #packed {
	physical: Physical,
	tag: Digest,
}

@(private)
Receipt_Record :: struct #packed {
	receipt: Receipt,
	tag: Digest,
}

@(private)
DOMAIN := [Family]string{
	.Invalid = "",
	.Docs = "noko/productivity/docs/v1",
	.Sheets = "noko/productivity/sheets/v1",
	.Drive = "noko/productivity/drive/v1",
	.Calendar = "noko/productivity/calendar/v1",
	.Gmail = "noko/productivity/gmail/v1",
}

@(private)
subject_record :: proc(subject: Subject, validator: Validator, mutation: bool) -> (Subject_Record, bool) {
	if subject.binding == {} || subject.preview == {} || subject.request == {} {return {}, false}
	name, valid := checked_operation({subject.family, subject.operation, subject.principal}, validator, mutation)
	if !valid {return {}, false}
	return {subject.family, name, subject.principal, subject.binding, subject.preview, subject.request}, true
}

@(private)
checked_operation :: proc(subject: Status_Subject, validator: Validator, mutation: bool) -> ([64]u8, bool) {
	if subject.family <= .Invalid || subject.family > max(Family) || subject.principal == {} ||
	   len(subject.operation) < 1 || len(subject.operation) >= 64 ||
	   strings.index_byte(subject.operation, 0) >= 0 {return {}, false}
	row := office.identity(office.lookup(subject.operation))
	switch subject.family {
	case .Invalid: return {}, false
	case .Docs, .Sheets, .Drive:
		wanted := office.Product.Docs
		if subject.family == .Sheets {wanted = .Sheets}
		if subject.family == .Drive {wanted = .Drive}
		if row.product != wanted || (row.effect == .Change) != mutation {return {}, false}
	case .Calendar, .Gmail:
		prefix := "calendar." if subject.family == .Calendar else "gmail."
		if !mutation || !strings.has_prefix(subject.operation, prefix) ||
		   validator == nil || !validator(subject.family, subject.operation) {return {}, false}
	}
	name: [64]u8
	copy(name[:], subject.operation)
	return name, true
}

@(private)
record_bytes :: proc(value: ^$T) -> []u8 {
	return mem.byte_slice(value, size_of(T))
}

digest :: proc(bytes: []u8) -> (out: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, bytes)
	sha2.final(&ctx, out[:])
	return
}

equal :: proc(left, right: Digest) -> bool {
	a, b := left, right
	return crypto.compare_constant_time(a[:], b[:]) == 1
}

@(private)
authenticate :: proc(key: ^Key, family: Family, purpose: string, fields: ..[]u8) -> (out: Digest) {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	defer mem.zero_explicit(&ctx, size_of(ctx))
	for label in ([]string{DOMAIN[family], purpose}) {
		frame(&ctx, transmute([]u8)label)
	}
	for bytes in fields {frame(&ctx, bytes)}
	hmac.final(&ctx, out[:])
	return
}

@(private)
frame :: proc(ctx: ^hmac.Context, bytes: []u8) {
	n := u64be(len(bytes))
	hmac.update(ctx, record_bytes(&n))
	hmac.update(ctx, bytes)
}

@(private)
plan_tag :: proc(k: ^Key, plan: ^Plan) -> Digest {
	return authenticate(k, plan.subject.family, "approval", record_bytes(plan)[:offset_of(Plan, tag)])
}

@(private)
approval :: proc(k: ^Key, plan: ^Plan) -> Approval {
	return {plan.id, plan.tag, authenticate(k, plan.subject.family, "commitment", plan.tag[:]),
	        i64(plan.issued), i64(plan.expires)}
}

physical_valid :: proc(p: Physical) -> bool {
	return p.policy != {} && p.inode != 0 && p.run != 0 && p.serial != 0 && p.wave == 0 && p.item == 0
}

@(private)
dispatch_tag :: proc(key: ^Key, plan: ^Plan, physical: ^Physical) -> Digest {
	return authenticate(key, plan.subject.family, "dispatch", plan.tag[:], record_bytes(physical))
}

@(private)
receipt_tag :: proc(key: ^Key, plan: ^Plan, dispatch: ^Dispatch, receipt: ^Receipt) -> Digest {
	return authenticate(key, plan.subject.family, "receipt", plan.tag[:], dispatch.tag[:], record_bytes(receipt))
}

@(private)
receipt_valid :: proc(r: Receipt) -> bool {
	if r.state < .Unknown || r.state > .Not_Sent || (r.state == .Applied) != (r.result != {}) {return false}
	ended := false
	for b in r.id {
		if b == 0 {ended = true; continue}
		if ended {return false}
		switch b {
		case '0'..='9', 'a'..='z', 'A'..='Z', '-', '_':
		case: return false
		}
	}
	return true
}

hex_encode :: proc(bytes, buffer: []u8) -> bool {
	if len(bytes) > max(int) / 2 || len(buffer) != 2 * len(bytes) {return false}
	hex := "0123456789abcdef"
	for b, i in bytes {
		buffer[2*i], buffer[2*i+1] = hex[b >> 4], hex[b & 15]
	}
	return true
}

hex_decode :: proc(text: string, bytes: []u8) -> bool {
	if len(text) % 2 != 0 || len(text)/2 != len(bytes) {return false}
	for b in transmute([]u8)text {
		if !('0' <= b && b <= '9' || 'a' <= b && b <= 'f') {return false}
	}
	for _, i in bytes {
		hi, lo := text[2*i], text[2*i+1]
		hi = hi - '0' if hi <= '9' else hi - 'a' + 10
		lo = lo - '0' if lo <= '9' else lo - 'a' + 10
		bytes[i] = (hi << 4) | lo
	}
	return true
}
