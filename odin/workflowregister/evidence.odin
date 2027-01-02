package workflowregister

// The evidence a succeeded source session publishes as its root output, the
// root identifier of a workflow source and the deterministic identifiers.

import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

EVIDENCE_MAX_BYTES :: 64 * 1024

PROPOSAL_DOMAIN :: "noko-self-improve-proposal-1"
CHANGE_SET_DOMAIN :: "noko-self-improve-cs-1"
REGISTER_DOMAIN :: "noko-register-request-1"
SELF_IMPROVE_DOMAIN :: "noko-self-improve-request-1"

PROPOSAL_PREFIX :: "prop-"
CHANGE_SET_PREFIX :: "cs-"
PROPOSAL_ID_BYTES :: len(PROPOSAL_PREFIX) + 16
CHANGE_SET_ID_BYTES :: len(CHANGE_SET_PREFIX) + 32

// All strings are owned by the evidence. Release with release_evidence.
Evidence :: struct {
	workflow_id, base_digest, replacement_text, node_id: string,
	allocator:                                           mem.Allocator,
}

release_evidence :: proc(e: ^Evidence) {
	if e == nil {return}
	for value in ([4]string{e.workflow_id, e.base_digest, e.replacement_text, e.node_id}) {
		if len(value) > 0 {delete(value, e.allocator)}
	}
	e^ = {}
}

// Exactly one JSON object and only white space after it. The JSON parser stops
// after the first value, so trailing bytes are checked here.
@(private)
one_object :: proc(data: []u8) -> bool {
	depth := 0
	quoted, escaped, closed: bool
	for c in data {
		if closed {
			switch c {
			case ' ', '\t', '\r', '\n':
				continue
			}
			return false
		}
		if quoted {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				quoted = false
			}
			continue
		}
		switch c {
		case '"':
			if depth == 0 {return false}
			quoted = true
		case '{', '[':
			if depth == 0 && c != '{' {return false}
			depth += 1
		case '}', ']':
			depth -= 1
			if depth < 0 {return false}
			closed = depth == 0
		case ' ', '\t', '\r', '\n':
		case:
			if depth == 0 {return false}
		}
	}
	return closed
}

@(private)
parse_object :: proc(data: []u8, limit: int, a: mem.Allocator) -> (json.Value, json.Object, bool) {
	if len(data) == 0 || len(data) > limit || !utf8.valid_string(string(data)) || !one_object(data) {return nil, nil, false}
	value, err := json.parse(data, .JSON, true, a)
	if err != .None {
		json.destroy_value(value, a)
		return nil, nil, false
	}
	object, ok := value.(json.Object)
	if !ok {
		json.destroy_value(value, a)
		return nil, nil, false
	}
	return value, object, true
}

// The root string "id" of a workflow source. The caller owns the result.
document_id :: proc(source: []u8, a: mem.Allocator) -> (string, bool) {
	value, object, ok := parse_object(source, 1024 * 1024, a)
	if !ok {return "", false}
	defer json.destroy_value(value, a)
	text, is_text := object["id"].(json.String)
	if !is_text || !valid_id(text) {return "", false}
	out, err := strings.clone(text, a)
	return out, err == nil
}

// Strict shape. workflowId, baseDigest and replacementText are required and
// nodeId is optional. Any other key refuses.
parse_evidence :: proc(data: []u8, a: mem.Allocator) -> (out: Evidence, ok: bool) {
	value, object, parsed := parse_object(data, EVIDENCE_MAX_BYTES, a)
	if !parsed {return {}, false}
	defer json.destroy_value(value, a)
	workflow_id, base_digest, text, node: string
	for key, field in object {
		content, is_text := field.(json.String)
		if !is_text {return {}, false}
		switch key {
		case "workflowId":
			workflow_id = content
		case "baseDigest":
			base_digest = content
		case "replacementText":
			text = content
		case "nodeId":
			node = content
		case:
			return {}, false
		}
	}
	if !valid_id(workflow_id) || !valid_hex_digest(base_digest) {return {}, false}
	if len(strings.trim_space(text)) == 0 || len(text) > TEXT_MAX_BYTES {return {}, false}
	if node != "" && !valid_id(node) {return {}, false}
	out.allocator = a
	out.workflow_id, _ = strings.clone(workflow_id, a)
	out.base_digest, _ = strings.clone(base_digest, a)
	out.replacement_text, _ = strings.clone(text, a)
	if node != "" {out.node_id, _ = strings.clone(node, a)}
	return out, true
}

sha256 :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}

// buf holds at least 2*len(data) bytes.
hex_text :: proc(buf: []u8, data: []u8) -> string {
	digits := "0123456789abcdef"
	for b, i in data {
		buf[2 * i] = digits[int(b >> 4)]
		buf[2 * i + 1] = digits[int(b & 15)]
	}
	return string(buf[:2 * len(data)])
}

@(private)
update_text :: proc(ctx: ^sha2.Context_256, text: string) {
	sha2.update(ctx, transmute([]u8)text)
}

@(private)
update_u64 :: proc(ctx: ^sha2.Context_256, v: u64) {
	bytes: [8]u8
	for i in 0 ..< 8 {bytes[i] = u8(v >> uint(56 - 8 * i))}
	sha2.update(ctx, bytes[:])
}

// Variable length parts are length prefixed.
@(private)
update_part :: proc(ctx: ^sha2.Context_256, text: string) {
	update_u64(ctx, u64(len(text)))
	update_text(ctx, text)
}

proposal_id :: proc(buf: ^[PROPOSAL_ID_BYTES]u8, session_text: string, chain: [32]u8, revision: u64) -> string {
	chain := chain
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	update_text(&ctx, PROPOSAL_DOMAIN)
	update_part(&ctx, session_text)
	sha2.update(&ctx, chain[:])
	update_u64(&ctx, revision)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	at := copy(buf[:], PROPOSAL_PREFIX)
	hex_text(buf[at:], digest[:8])
	return string(buf[:])
}

change_set_id :: proc(buf: ^[CHANGE_SET_ID_BYTES]u8, session_text, proposal: string, evidence_sha: [32]u8, base_digest: string) -> string {
	evidence_sha := evidence_sha
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	update_text(&ctx, CHANGE_SET_DOMAIN)
	update_part(&ctx, session_text)
	update_part(&ctx, proposal)
	sha2.update(&ctx, evidence_sha[:])
	update_part(&ctx, base_digest)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	at := copy(buf[:], CHANGE_SET_PREFIX)
	hex_text(buf[at:], digest[:16])
	return string(buf[:])
}

// A catalog request ID is never zero.
@(private)
request_bytes :: proc(ctx: ^sha2.Context_256) -> (out: [16]u8) {
	digest: [32]u8
	sha2.final(ctx, digest[:])
	copy(out[:], digest[:16])
	if out == ([16]u8{}) {out[0] = 1}
	return
}

register_request_id :: proc(authority: [16]u8, id: string, prior_sequence: i64, content: [32]u8, overwrite: bool) -> [16]u8 {
	authority, content := authority, content
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	update_text(&ctx, REGISTER_DOMAIN)
	sha2.update(&ctx, authority[:])
	update_part(&ctx, id)
	update_u64(&ctx, u64(prior_sequence))
	sha2.update(&ctx, content[:])
	update_u64(&ctx, 1 if overwrite else 0)
	return request_bytes(&ctx)
}

self_improve_request_id :: proc(authority: [16]u8, workflow, change_set, expected_digest: string) -> [16]u8 {
	authority := authority
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	update_text(&ctx, SELF_IMPROVE_DOMAIN)
	sha2.update(&ctx, authority[:])
	update_part(&ctx, workflow)
	update_part(&ctx, change_set)
	update_part(&ctx, expected_digest)
	return request_bytes(&ctx)
}
