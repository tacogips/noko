package documentocr_intent

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:mem"
import "../spec"
import "../../auth"

TTL :: 300
ID :: distinct [16]u8
Digest :: distinct [32]u8
Key :: distinct [32]u8

State :: enum u8 {Unknown, Pending, Succeeded, Rejected, Authentication, Not_Sent, Failed}
Text :: struct #packed {
	n: u16be,
	bytes: [4096]u8,
}

Reference :: struct #packed {
	login: auth.Login,
	generation: u64be,
	policy: Digest,
}

Plan :: struct #packed {
	schema: u8,
	id: ID,
	operation: spec.ID,
	api: spec.Version,
	issued, expires, protect_until: i64be,
	owner_uid, owner_device, owner_inode: u64be,
	writer, storage, reader: Reference,
	account: Text,
	path, origin: Text,
	input_size: u64be,
	count: u16be,
	content: Digest,
	request, observed: Digest,
	file_identity: [4]u64be,
	workflow: Digest,
	confirmation: Digest,
}

Consumption :: struct #packed {
	confirmation, execution, tag: Digest,
}

consumption_tag :: proc(record: ^Consumption, key: ^Key) -> Digest {
	return tag(key, "noko/document-ocr/consumption/v1", (cast(^[size_of(Consumption)]u8)record)[:offset_of(Consumption, tag)])
}

Receipt :: struct #packed {
	schema: u8,
	state: State,
	id: ID,
	confirmation: Digest,
	operation: Text,
	tag: Digest,
}

sha :: proc(data: string) -> Digest {
	d: Digest
	hash.hash_string_to_buffer(.SHA256, data, d[:])
	return d
}

text_set :: proc(text: ^Text, s: string) -> bool {
	if len(s) > len(text.bytes) {return false}
	text^ = {}
	text.n = u16be(copy(text.bytes[:], s))
	return true
}

text_view :: proc(text: ^Text) -> string {
	if int(text.n) > len(text.bytes) {return ""}
	return string(text.bytes[:int(text.n)])
}

ref :: proc(binding: auth.Policy_Binding) -> Reference {
	return {binding.login, u64be(binding.generation), sha(binding.policy)}
}

equal :: proc(a, b: Digest) -> bool {
	left, right := a, b
	return crypto.compare_constant_time(left[:], right[:]) == 1
}

@(private)
tag :: proc(key: ^Key, domain: string, bytes: []u8) -> Digest {
	if key == nil || key^ == {} {return {}}
	h: hmac.Context
	hmac.init(&h, .SHA256, key[:])
	defer mem.zero_explicit(&h, size_of(h))
	hmac.update(&h, transmute([]u8)domain)
	hmac.update(&h, bytes)
	out: Digest
	hmac.final(&h, out[:])
	return out
}

sign :: proc(p: ^Plan, key: ^Key) -> Digest {
	return tag(key, "noko/document-ocr/intent/v1", (cast(^[size_of(Plan)]u8)p)[:offset_of(Plan, confirmation)])
}

authentic :: proc(p: ^Plan, key: ^Key, id: ID) -> bool {
	return p.schema == 1 && p.id == id && id != {} && p.confirmation != {} &&
	       p.issued > 0 && p.issued <= i64be(max(i64) - TTL) &&
	       p.expires == p.issued + TTL && equal(p.confirmation, sign(p, key))
}

receipt_tag :: proc(r: ^Receipt, key: ^Key) -> Digest {
	return tag(key, "noko/document-ocr/receipt/v1", (cast(^[size_of(Receipt)]u8)r)[:offset_of(Receipt, tag)])
}

hex :: proc(data, output: []u8) -> string {
	if len(data) > len(output)/2 {return ""}
	digits := "0123456789abcdef"
	for byte, i in data {output[2*i], output[2*i+1] = digits[byte >> 4], digits[byte & 15]}
	return string(output[:2*len(data)])
}

unhex :: proc(s: string, output: []u8) -> bool {
	if len(s) % 2 != 0 || len(s)/2 != len(output) || !spec.hex_id(s, len(s)) {return false}
	for i in 0..<len(output) {
		hi, lo := s[2*i], s[2*i+1]
		hi = hi - '0' if hi <= '9' else hi - 'a' + 10
		lo = lo - '0' if lo <= '9' else lo - 'a' + 10
		output[i] = hi << 4 | lo
	}
	return true
}

state_text :: proc(s: State) -> string {
	switch s {
	case .Unknown: return "outcome_unknown"
	case .Pending: return "pending"
	case .Succeeded: return "succeeded"
	case .Rejected: return "rejected"
	case .Authentication: return "authentication_required"
	case .Not_Sent: return "not_sent"
	case .Failed: return "failed"
	}
	return ""
}
