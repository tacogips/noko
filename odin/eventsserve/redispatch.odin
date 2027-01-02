package eventsserve

import "base:runtime"
import "core:crypto/sha2"

Digest :: [32]u8
Lineage_Nodes :: 2
UNRECORDED_AGENT :: "agent run was not recorded"

digest_bytes :: proc(bytes: []u8) -> (digest: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, bytes)
	sha2.final(&ctx, digest[:])
	return
}

digest_field :: proc(ctx: ^sha2.Context_256, value: string) {
	length := u64be(u64(len(value)))
	sha2.update(ctx, length[:])
	sha2.update(ctx, transmute([]u8)value)
}

digest_fields :: proc(fields: []string) -> (digest: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for field in fields {
		digest_field(&ctx, field)
	}
	sha2.final(&ctx, digest[:])
	return
}

u64be :: proc "contextless" (value: u64) -> (out: [8]u8) {
	for i in 0 ..< len(out) {
		out[i] = u8(value >> uint(56 - 8 * i))
	}
	return
}

read_u64be :: proc "contextless" (bytes: [8]u8) -> (value: u64) {
	for b in bytes {
		value = (value << 8) | u64(b)
	}
	return
}

digest_text :: proc "contextless" (digest: Digest) -> (out: [64]u8) {
	hex := "0123456789abcdef"
	for b, i in digest {
		out[2 * i] = hex[b >> 4]
		out[2 * i + 1] = hex[b & 15]
	}
	return
}

@(private)
digest_text_valid :: proc "contextless" (text: string) -> bool {
	if len(text) != 64 {
		return false
	}
	for i in 0 ..< len(text) {
		b := text[i]
		if !(b >= '0' && b <= '9') && !(b >= 'a' && b <= 'f') {
			return false
		}
	}
	return true
}

@(private)
digest_from_text :: proc "contextless" (text: string) -> (digest: Digest) {
	for i in 0 ..< len(text) {
		b := text[i]
		digest[i / 2] = (digest[i / 2] << 4) | (b - '0' if b <= '9' else b - 'a' + 10)
	}
	return
}

redispatch_request :: proc(key, binding: ^Digest) -> Digest {
	return digest_fields({"noko/redispatch/request/v1", string(key[:]), string(binding[:])})
}

redispatch_id :: proc(request: ^Digest) -> (out: [RECEIPT_ID_BYTES]u8) {
	digest := digest_fields({"noko/redispatch/id/v1", string(request[:])})
	hex := digest_text(digest)
	copy(out[:], "rdy-")
	copy(out[4:], hex[:32])
	return
}

@(private)
retry_key_valid :: proc "contextless" (key: string) -> bool {
	if len(key) < 1 || len(key) > 128 {
		return false
	}
	for i in 0 ..< len(key) {
		b := key[i]
		if !(b >= 'a' && b <= 'z') && !(b >= 'A' && b <= 'Z') && !(b >= '0' && b <= '9') &&
		   b != '.' && b != '_' && b != '-' {
			return false
		}
	}
	return true
}

@(private)
equal_event :: proc "contextless" (a, b: Receipt) -> bool {
	return a.source_id == b.source_id && a.event_id == b.event_id && a.rule_id == b.rule_id &&
	       a.envelope == b.envelope
}

@(private)
Lineage_Identity :: struct {
	first: int,
	drifted, parent: bool,
}

// Validates ordered ancestry and ensures both child and request identities
// are unique. Ordinary identities without children retain legacy semantics.
@(private)
lineage_valid :: proc(rows: []Receipt, allocator: runtime.Allocator) -> bool {
	if !has_lineage(rows) {
		return true
	}
	ids := make(map[string]Lineage_Identity, allocator)
	defer delete(ids)
	requests := make(map[string]bool, allocator)
	defer delete(requests)
	for row, i in rows {
		prior, repeated := ids[row.receipt_id]
		if row.original_receipt_id != "" {
			parent, exists := ids[row.original_receipt_id]
			if !exists || parent.drifted || rows[parent.first].original_receipt_id != "" ||
			   !rows[parent.first].envelope_matches || !equal_event(rows[parent.first], row) ||
			   repeated || row.request_digest in requests {
				return false
			}
			linked := &ids[row.original_receipt_id]
			linked.parent = true
			if _, err := map_insert(&requests, row.request_digest, true); err != nil {
				return false
			}
		}
		if repeated {
			if rows[prior.first].original_receipt_id != "" {
				return false
			}
			if !row.envelope_matches || !equal_event(rows[prior.first], row) {
				if prior.parent do return false
				stored := &ids[row.receipt_id]
				stored.drifted = true
			}
		} else if _, err := map_insert(&ids, row.receipt_id, Lineage_Identity{first = i}); err != nil {
			return false
		}
	}
	return true
}

has_lineage :: proc(rows: []Receipt) -> bool {
	for row in rows {
		if row.original_receipt_id != "" {
			return true
		}
	}
	return false
}

Original_Status :: enum u8 {
	Missing,
	Conflict,
	Eligible,
}

// Called after the complete log parsed. Returns the last exact ordinary row,
// with the stricter stability requirements for execution.
select_original :: proc(rows: []Receipt, id, source: string) -> (int, Original_Status) {
	last := -1
	for row, i in rows {
		if row.receipt_id != id {
			continue
		}
		if id == "" || row.original_receipt_id != "" || !row.envelope_matches || row.source_id != source ||
		   source == "" || row.event_id == "" || row.rule_id == "" {
			return -1, .Conflict
		}
		if last >= 0 {
			before := rows[last]
			repeated := before.outcome == row.outcome && before.detail == row.detail && before.agent_access == row.agent_access
			correction := before.outcome == .Dispatched && before.agent_access > .None &&
			              row.outcome == .Failed && row.detail == UNRECORDED_AGENT && row.agent_access == .None
			if !equal_event(before, row) || !(repeated || correction) {
				return -1, .Conflict
			}
		}
		last = i
	}
	if last < 0 {
		return -1, .Missing
	}
	key := receipt_key(rows[last])
	for row in rows {
		if row.original_receipt_id == "" && row.receipt_id != id && receipt_key(row) == key {
			return -1, .Conflict
		}
	}
	return last, .Eligible
}

Redispatch_Phase :: enum u8 { Absent, Bound, Issued, Confirmed, Published }
Redispatch_Action :: enum u8 { Deny, Bind, Uncertain, Recover, Return }

REDISPATCH_MUTANT :: #config(EVENTSSERVE_REDISPATCH_MUTANT, "")
#assert(REDISPATCH_MUTANT == "" || REDISPATCH_MUTANT == "skip_authorization" || REDISPATCH_MUTANT == "reissue")

redispatch_decide :: proc(phase: Redispatch_Phase, current, matching, room: bool) -> Redispatch_Action {
	if (!current && REDISPATCH_MUTANT != "skip_authorization") || !matching {
		return .Deny
	}
	switch phase {
	case .Absent: return .Bind if room else .Deny
	case .Bound: return .Uncertain
	case .Issued:
		when REDISPATCH_MUTANT == "reissue" { return .Bind }
		return .Uncertain
	case .Confirmed: return .Recover
	case .Published: return .Return
	}
	return .Deny
}

// Only the creator of this Bound frame can take the issue transition. The
// caller consumes the right by returning from its one synchronous start call.
redispatch_may_issue :: proc(phase: Redispatch_Phase, creator, authorized, stopped: bool) -> bool {
	return phase == .Bound && creator && authorized && !stopped
}
