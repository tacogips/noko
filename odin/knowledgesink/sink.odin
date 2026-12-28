// Framing for one authorized local handover. All views borrow their input.
package knowledgesink

import kn "../knowledge"
import "core:strconv"
import "core:strings"

TAG :: "handover-v1"
GRANT_TAG :: "handover-write-v1"
INVOCATION_TAG :: "handover-call-v1/"
MAX_FRAME :: 1280

Selection :: struct {
	name: string,
	generation: u64,
}

Directory :: struct { device, inode: u64 }

Subject :: struct {
	research, knowledge: Directory,
	uid, owner: u64,
	ref, topic: string,
	selection: Selection,
}

Destination :: struct { library, notebook: string }

Consent :: struct {
	file: Directory,
	born_sec, born_nsec, changed_sec, changed_nsec: u64,
	digest: [32]u8,
}

Plan :: struct {
	subject: Subject,
	dest: Destination,
	consent: Consent,
	revision, note, version: u64,
	digest: [32]u8,
}

Frame :: struct {
	bytes: [MAX_FRAME]u8,
	n: int,
}

name_valid :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 64 || s[0] < 'a' || s[0] > 'z' {return false}
	for b in transmute([]u8)s {
		if !(b >= 'a' && b <= 'z' || b >= '0' && b <= '9' || b == '-' || b == '_') {return false}
	}
	return true
}

valid :: proc(s: Subject, d: Destination) -> bool {
	return s.uid <= u64(max(u32)) && s.owner > 0 && s.research.inode != 0 && s.knowledge.inode != 0 &&
		s.research.device != 0 && s.knowledge.device != 0 && s.research != s.knowledge &&
		len(s.ref) == 36 && strings.index_byte(s.ref, 0) < 0 &&
		kn.topic_check(s.topic) == .None && name_valid(s.selection.name) && s.selection.generation != 0 &&
		kn.name_valid(d.library) && kn.name_valid(d.notebook)
}

@(private)
put :: proc(f: ^Frame, s: string) -> bool {
	if len(s) > len(f.bytes) - f.n {return false}
	f.n += copy(f.bytes[f.n:], s)
	return true
}

view :: proc(f: ^Frame) -> string {return string(f.bytes[:f.n])}

grant_frame :: proc(s: Subject, d: Destination, f: ^Frame) -> bool {
	f.n = 0
	if !valid(s, d) || !put(f, GRANT_TAG) {return false}
	for value in ([]u64{s.uid, s.research.device, s.research.inode, s.knowledge.device, s.knowledge.inode, s.owner}) {
		digits: [20]u8
		if !put(f, "\x00") || !put(f, strconv.write_uint(digits[:], value, 10)) {return false}
	}
	for value in ([]string{s.ref, s.topic, s.selection.name}) {
		if !put(f, "\x00") || !put(f, value) {return false}
	}
	digits: [20]u8
	return put(f, "\x00") && put(f, strconv.write_uint(digits[:], s.selection.generation, 10)) &&
		put(f, "\x00") && put(f, d.library) && put(f, "\x00") && put(f, d.notebook)
}

@(private)
number :: proc(f: ^Frame, value: u64) -> bool {
	bits := u64be(value)
	return put(f, string((^[8]u8)(&bits)[:]))
}

@(private)
field :: proc(f: ^Frame, s: string) -> bool {return number(f, u64(len(s))) && put(f, s)}

plan_frame :: proc(p: Plan, f: ^Frame) -> bool {
	f.n = 0
	s, c := p.subject, p.consent
	if !valid(s, p.dest) || c.file.device != s.knowledge.device || c.file.inode == 0 ||
	   c.born_nsec >= 1_000_000_000 || c.changed_nsec >= 1_000_000_000 ||
	   p.note == 0 || p.note > u64(max(i64)) || p.revision > u64(max(i64))-2 ||
	   p.version == max(u64) || !put(f, TAG) {return false}
	for value in ([]u64{s.uid, s.research.device, s.research.inode, s.knowledge.device, s.knowledge.inode,
		s.owner, s.selection.generation, c.file.device, c.file.inode, c.born_sec, c.born_nsec,
		c.changed_sec, c.changed_nsec, p.revision, p.note, p.version}) {
		if !number(f, value) {return false}
	}
	for value in ([]string{s.ref, s.topic, s.selection.name, p.dest.library, p.dest.notebook}) {
		if !field(f, value) {return false}
	}
	digest := p.digest
	return put(f, string(c.digest[:])) && put(f, string(digest[:]))
}

@(private)
read_number :: proc(s: ^string, value: ^u64) -> bool {
	if len(s^) < 8 {return false}
	n: u64
	for b in transmute([]u8)s^[:8] {n = (n << 8) | u64(b)}
	value^, s^ = n, s^[8:]
	return true
}

// Returns a checked canonical view borrowing the input bytes.
plan_parse :: proc(input: string) -> (Plan, bool) {
	if len(input) > MAX_FRAME || !strings.has_prefix(input, TAG) {return {}, false}
	data := input[len(TAG):]
	p: Plan
	s, c := &p.subject, &p.consent
	for value in ([]^u64{&s.uid, &s.research.device, &s.research.inode, &s.knowledge.device, &s.knowledge.inode,
		&s.owner, &s.selection.generation, &c.file.device, &c.file.inode, &c.born_sec, &c.born_nsec,
		&c.changed_sec, &c.changed_nsec, &p.revision, &p.note, &p.version}) {
		if !read_number(&data, value) {return {}, false}
	}
	for value in ([]^string{&s.ref, &s.topic, &s.selection.name, &p.dest.library, &p.dest.notebook}) {
		n: u64
		if !read_number(&data, &n) || n > u64(len(data)) {return {}, false}
		value^, data = data[:int(n)], data[int(n):]
	}
	if len(data) != 64 {return {}, false}
	copy(c.digest[:], data[:32])
	copy(p.digest[:], data[32:])
	roundtrip: Frame
	if !plan_frame(p, &roundtrip) || view(&roundtrip) != input {return {}, false}
	return p, true
}

invocation_prefix :: proc(key: string, f: ^Frame) -> bool {
	f.n = 0
	return put(f, INVOCATION_TAG) && field(f, key)
}

invocation_frame :: proc(key, input: string, f: ^Frame) -> bool {
	return invocation_prefix(key, f) && field(f, input)
}

fingerprint :: proc(data: string) -> [32]u8 {
	return ([32]u8)(kn.content_id_of(transmute([]u8)data))
}

Phase :: enum u8 { Missing, Claimed, Sending, Done }
Image :: enum u8 { Unknown, Vacant_At_Version, Exact }
Decision :: enum u8 { Refuse, Arm, Record, Disclose }

// Exact means the immutable note, including publication tag and bytes, is
// present. Vacant requires both no tombstone and the originally planned version.
decide :: proc(phase: Phase, image: Image, authorized: bool) -> Decision {
	if !authorized {return .Refuse}
	switch phase {
	case .Missing: return .Refuse
	case .Claimed: return image == .Vacant_At_Version ? .Arm : .Refuse
	case .Sending: return image == .Exact ? .Record : .Refuse
	case .Done: return image == .Exact ? .Disclose : .Refuse
	}
	return .Refuse
}
