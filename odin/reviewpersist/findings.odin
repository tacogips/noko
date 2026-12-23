package reviewpersist

import "base:runtime"
import "core:bytes"
import "core:slice"

MAX_FINDINGS :: 64
MAX_RULE_BYTES :: 128
MAX_LOCATION_BYTES :: 256
MAX_DEFECT_BYTES :: 128

Severity :: enum u8 {Invalid, Low, Medium, High, Critical}

Finding :: struct {
	rule, location: string,
	severity: Severity,
	defect: string,
}

Finding_Error :: enum u8 {
	None, Empty, Too_Many, Bad_Rule, Bad_Location, Bad_Severity, Bad_Defect, Out_Of_Memory,
}

@(private)
text_ok :: proc(s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit {return false}
	for c in transmute([]u8)s {
		if c < 33 || c == 127 {return false}
	}
	return true
}

@(private)
location_ok :: proc(s: string) -> bool {
	return rel_path_ok(s, MAX_LOCATION_BYTES)
}

// Shared traversal and text validation. Only the byte ceiling differs by caller.
@(private)
rel_path_ok :: proc(s: string, limit: int) -> bool {
	if !text_ok(s, limit) || s[0] == '/' {return false}
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			seg := s[start:i]
			if seg == "" || seg == "." || seg == ".." {return false}
			start = i + 1
		}
	}
	for c in transmute([]u8)s {
		if c == '\\' {return false}
	}
	return true
}

@(private)
put32 :: proc(dst: []u8, v: int) {
	for i in 0 ..< 4 {
		dst[i] = u8((v >> uint(8 * i)) & 255)
	}
}

@(private)
encode_finding :: proc(f: Finding, allocator: runtime.Allocator) -> []u8 {
	n := 4 + len(f.rule) + 4 + len(f.location) + 1 + 4 + len(f.defect)
	out := make([]u8, n, allocator)
	if out == nil {return nil}
	pos := 0
	put32(out[pos:], len(f.rule)); pos += 4
	copy(out[pos:], f.rule); pos += len(f.rule)
	put32(out[pos:], len(f.location)); pos += 4
	copy(out[pos:], f.location); pos += len(f.location)
	out[pos] = u8(f.severity); pos += 1
	put32(out[pos:], len(f.defect)); pos += 4
	copy(out[pos:], f.defect)
	return out
}

// canonical_set validates every tuple, sorts the encodings bytewise and
// collapses identical ones. Display order and prose never reach the bytes.
// The caller owns the returned bytes. The digest binds them to a domain tag.
canonical_set :: proc(findings: []Finding, allocator := context.allocator) -> (set: []u8, digest: Digest, err: Finding_Error) {
	if len(findings) == 0 {return nil, {}, .Empty}
	if len(findings) > MAX_FINDINGS {return nil, {}, .Too_Many}
	for f in findings {
		if !text_ok(f.rule, MAX_RULE_BYTES) {return nil, {}, .Bad_Rule}
		if !location_ok(f.location) {return nil, {}, .Bad_Location}
		if f.severity == .Invalid || f.severity > .Critical {return nil, {}, .Bad_Severity}
		if !text_ok(f.defect, MAX_DEFECT_BYTES) {return nil, {}, .Bad_Defect}
	}
	records := make([dynamic][]u8, 0, len(findings), allocator)
	defer {
		for r in records {delete(r, allocator)}
		delete(records)
	}
	for f in findings {
		enc := encode_finding(f, allocator)
		if enc == nil {return nil, {}, .Out_Of_Memory}
		append(&records, enc)
	}
	slice.sort_by(records[:], proc(a, b: []u8) -> bool {return bytes.compare(a, b) < 0})
	// Swap survivors to the front so every allocation stays in the array
	// exactly once and the deferred release frees duplicates too.
	unique := 0
	total := 4
	for i in 0 ..< len(records) {
		if i > 0 && bytes.equal(records[i], records[unique - 1]) {continue}
		records[unique], records[i] = records[i], records[unique]
		total += 4 + len(records[unique])
		unique += 1
	}
	out := make([]u8, total, allocator)
	if out == nil {return nil, {}, .Out_Of_Memory}
	put32(out, unique)
	pos := 4
	for r in records[:unique] {
		put32(out[pos:], len(r)); pos += 4
		copy(out[pos:], r); pos += len(r)
	}
	return out, set_digest(out), .None
}

// A canonical set is a count and at most MAX_FINDINGS length prefixed tuples.
// Each tuple holds a rule, location, severity byte and defect.
MAX_TUPLE_BYTES :: 4 + MAX_RULE_BYTES + 4 + MAX_LOCATION_BYTES + 1 + 4 + MAX_DEFECT_BYTES
MAX_SET_BYTES :: 4 + MAX_FINDINGS * (4 + MAX_TUPLE_BYTES)

@(private)
get32 :: proc(src: []u8) -> int {
	v := 0
	for i in 0 ..< 4 {
		v |= int(src[i]) << uint(8 * i)
	}
	return v
}

// take_field reads one length prefixed field inside a tuple.
@(private)
take_field :: proc(tuple: []u8, pos: ^int, limit: int) -> (field: []u8, ok: bool) {
	if len(tuple) - pos^ < 4 {return nil, false}
	n := get32(tuple[pos^:])
	pos^ += 4
	if n < 1 || n > limit || n > len(tuple) - pos^ {return nil, false}
	field = tuple[pos^:pos^ + n]
	pos^ += n
	return field, true
}

@(private)
tuple_valid :: proc(tuple: []u8) -> bool {
	pos := 0
	rule, rok := take_field(tuple, &pos, MAX_RULE_BYTES)
	location, lok := take_field(tuple, &pos, MAX_LOCATION_BYTES)
	if !rok || !lok || pos >= len(tuple) {return false}
	severity := Severity(tuple[pos])
	pos += 1
	defect, dok := take_field(tuple, &pos, MAX_DEFECT_BYTES)
	if !dok || pos != len(tuple) {return false}
	if severity == .Invalid || severity > .Critical {return false}
	return text_ok(string(rule), MAX_RULE_BYTES) && location_ok(string(location)) &&
	       text_ok(string(defect), MAX_DEFECT_BYTES)
}

// set_digest binds canonical bytes to the findings domain tag.
set_digest :: proc(set: []u8) -> Digest {
	h: Hasher
	hasher_start(&h, "noko-review-findings-1")
	hash_bytes(&h, set)
	return hasher_finish(&h)
}

// set_valid accepts only the exact bytes canonical_set would have produced.
// Tuples must be valid and strictly increasing so duplicates and any display
// order are rejected. It allocates nothing and returns the set digest.
set_valid :: proc(set: []u8) -> (digest: Digest, ok: bool) {
	if len(set) < 4 || len(set) > MAX_SET_BYTES {return {}, false}
	count := get32(set)
	if count < 1 || count > MAX_FINDINGS {return {}, false}
	pos := 4
	previous: []u8
	for _ in 0 ..< count {
		if len(set) - pos < 4 {return {}, false}
		n := get32(set[pos:])
		pos += 4
		if n < 1 || n > MAX_TUPLE_BYTES || n > len(set) - pos {return {}, false}
		tuple := set[pos:pos + n]
		pos += n
		if !tuple_valid(tuple) {return {}, false}
		if previous != nil && bytes.compare(previous, tuple) >= 0 {return {}, false}
		previous = tuple
	}
	if pos != len(set) {return {}, false}
	return set_digest(set), true
}
