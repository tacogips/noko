// A Gmail approval retains the digest of the frozen request after the body
// has been removed. No Google Service operation or record is decoded here.
package gmail_draft_intent

import "core:crypto"
import "core:crypto/hmac"
import "core:crypto/sha2"
import "core:strings"

TTL :: 300
BODY_LIMIT :: 256 * 1024
ID :: distinct [16]u8
Digest :: distinct [32]u8
Key :: distinct [32]u8

DOMAIN :: "noko/gmail/reviewed-draft/v1"
TARGET :: "https://gmail.googleapis.com/gmail/v1/users/me/drafts"
RIGHT :: "gmail.draft_create"
SCOPES :: "https://www.googleapis.com/auth/gmail.compose https://www.googleapis.com/auth/gmail.readonly"

Subject :: struct #packed {
	account: [64]u8,
	snapshot_id, step: [128]u8,
	snapshot_authority, login: [16]u8,
	sequence: u64be,
	source, instance, mail: [32]u8,
	// App, credential and Google-scope directory device and inode.
	store: [6]u64be,
}

Storage :: struct #packed {
	device, inode: u64be,
}

Plan :: struct #packed {
	version: u8,
	id: ID,
	subject: Subject,
	storage: Storage,
	issued, expires: i64be,
	body_size: u32be,
	request, confirmation: Digest,
}

Physical :: struct #packed {
	policy: [32]u8,
	device, inode, run: u64be,
	serial, step, wave, item: u32be,
}

Dispatch :: struct #packed {
	physical: Physical,
	tag: Digest,
}

Status :: enum u8 {Unavailable, Ready, Expired, Outcome_Unknown, Rejected, Created}

Receipt :: struct #packed {
	status: Status,
	length: u8,
	id: [128]u8,
	tag: Digest,
}

digest :: proc(data: []u8) -> (out: Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, data)
	sha2.final(&hash, out[:])
	return
}

// Each field is length-framed, including the distinct domain and purpose.
@(private)
authenticate :: proc(key: ^Key, purpose: string, fields: ..[]u8) -> (out: Digest) {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	defer crypto.zero_explicit(&ctx, size_of(ctx))
	frame(&ctx, transmute([]u8)string(DOMAIN))
	frame(&ctx, transmute([]u8)purpose)
	for part in fields {frame(&ctx, part)}
	hmac.final(&ctx, out[:])
	return
}

@(private)
frame :: proc(ctx: ^hmac.Context, data: []u8) {
	size := u64be(len(data))
	hmac.update(ctx, (cast(^[8]u8)&size)[:])
	hmac.update(ctx, data)
}

@(private)
plan_tag :: proc(plan: ^Plan, key: ^Key) -> Digest {
	return authenticate(key, "preview", transmute([]u8)string("local"), transmute([]u8)string(RIGHT),
	                    transmute([]u8)string(SCOPES), transmute([]u8)string("POST"), transmute([]u8)string(TARGET),
	                    (cast(^[offset_of(Plan, confirmation)]u8)plan)[:])
}

sign :: proc(id: ID, subject: Subject, storage: Storage, body: []u8, now: i64, key: ^Key) -> (Plan, bool) {
	if key == nil || key^ == {} || id == {} || !subject_valid(subject) || storage.inode == 0 ||
	   now <= 0 || now > max(i64) - TTL || len(body) < 1 || len(body) > BODY_LIMIT {return {}, false}
	plan := Plan{version = 1, id = id, subject = subject, storage = storage, issued = i64be(now), expires = i64be(now + TTL),
	             body_size = u32be(len(body)), request = digest(body)}
	plan.confirmation = plan_tag(&plan, key)
	return plan, true
}

@(private)
subject_valid :: proc(s: Subject) -> bool {
	return s.account[0] != 0 && s.snapshot_id[0] != 0 && s.step[0] != 0 &&
	       s.snapshot_authority != {} && s.login != {} && s.sequence != 0 &&
	       s.source != {} && s.instance != {} && s.store[1] != 0 && s.store[3] != 0 && s.store[5] != 0
}

verify :: proc(plan: ^Plan, key: ^Key, id: ID) -> bool {
	if key == nil || key^ == {} || plan == nil || id == {} || plan.id != id || plan.version != 1 ||
	   !subject_valid(plan.subject) || plan.storage.inode == 0 || plan.issued <= 0 || i64(plan.issued) > max(i64) - TTL ||
	   i64(plan.expires) != i64(plan.issued) + TTL || plan.body_size == 0 || u32(plan.body_size) > BODY_LIMIT {
		return false
	}
	return equal(plan_tag(plan, key), plan.confirmation)
}

equal :: proc(a, b: Digest) -> bool {
	left, right := a, b
	return crypto.compare_constant_time(left[:], right[:]) == 1
}

current :: proc(plan: ^Plan, now: i64) -> bool {
	return now >= i64(plan.issued) && now < i64(plan.expires)
}

matches_body :: proc(plan: ^Plan, body: []u8) -> bool {
	return len(body) == int(plan.body_size) && equal(digest(body), plan.request)
}

@(private)
dispatch_tag :: proc(plan: ^Plan, physical: ^Physical, key: ^Key) -> Digest {
	return authenticate(key, "dispatch", plan.id[:], plan.confirmation[:],
	                    (cast(^[size_of(Physical)]u8)physical)[:])
}

@(private)
physical_valid :: proc(physical: Physical) -> bool {
	return physical.inode != 0 && physical.policy != {} && physical.run != 0 &&
	       physical.serial != 0 && physical.wave == 0 && physical.item == 0
}

@(private)
receipt_tag :: proc(plan: ^Plan, dispatch: ^Dispatch, receipt: ^Receipt, key: ^Key) -> Digest {
	return authenticate(key, "receipt", plan.id[:], plan.confirmation[:], dispatch.tag[:],
	                    (cast(^[offset_of(Receipt, tag)]u8)receipt)[:])
}

@(private)
receipt_valid :: proc(status: Status, id: string) -> bool {
	if status == .Rejected {return id == ""}
	if status != .Created || len(id) == 0 || len(id) > len(Receipt{}.id) {return false}
	for c in transmute([]u8)id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

hex_encode :: proc(data, dest: []u8) -> string {
	if len(data) > len(dest) / 2 {return ""}
	digits := "0123456789abcdef"
	for byte, i in data {
		dest[2*i], dest[2*i+1] = digits[byte >> 4], digits[byte & 15]
	}
	return string(dest[:2*len(data)])
}

hex_decode :: proc(src: string, dest: []u8) -> bool {
	if len(src) % 2 != 0 || len(src) / 2 != len(dest) {return false}
	for i in 0..<len(dest) {
		hi := strings.index_byte("0123456789abcdef", src[2*i])
		lo := strings.index_byte("0123456789abcdef", src[2*i+1])
		if hi < 0 || lo < 0 {return false}
		dest[i] = u8(hi*16 + lo)
	}
	return true
}
