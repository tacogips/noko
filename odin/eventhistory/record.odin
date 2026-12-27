package eventhistory

import policy "policy"

// Typed admission of one receipt record and its canonical output object.

@(private)
Receipt :: struct {
	receipt_id, event_id, rule_id:         i32,
	source_id, envelope_event, occurred:   i32,
	payload, detail, agent_access:                       i32,
	kind:                                  policy.Kind,
}

// A member that appears exactly once and has the wanted kind.
@(private)
one :: proc(d: ^Doc, object: i32, key: string, kind: Json_Kind) -> (i32, bool) {
	n, count := member(d, object, key)
	if count != 1 || d.nodes[n].kind != kind {
		return -1, false
	}
	return n, true
}

@(private)
fits_i64 :: proc(token: string) -> bool {
	if !exact_integer(token) {
		return false
	}
	if token[0] == '-' {
		return true
	}
	highest := "9223372036854775807"
	return len(token) < len(highest) || (len(token) == len(highest) && token <= highest)
}

@(private)
admit_receipt :: proc(d: ^Doc, exact: bool) -> (r: Receipt, ok: bool) {
	if d.nodes[0].kind != .Object {
		return
	}
	r.receipt_id = one(d, 0, "receipt_id", .String) or_return
	r.event_id = one(d, 0, "event_id", .String) or_return
	r.rule_id = one(d, 0, "rule_id", .String) or_return
	envelope := one(d, 0, "envelope", .Object) or_return
	outcome := one(d, 0, "outcome", .Object) or_return
	r.source_id = one(d, envelope, "source_id", .String) or_return
	r.envelope_event = one(d, envelope, "event_id", .String) or_return
	r.occurred = one(d, envelope, "occurred_at", .Number) or_return
	time := d.nodes[r.occurred]
	if !fits_i64(string(d.src[time.start:time.end])) {
		return r, false
	}
	payload, count := member(d, envelope, "payload")
	if count != 1 {
		return r, false
	}
	r.payload = payload
	tag := one(d, outcome, "kind", .String) or_return
	r.kind = policy.kind_of(node_string(d, tag)) or_return
	r.detail = one(d, outcome, r.kind == .Dispatched ? "session_id" : "reason", .String) or_return
	r.agent_access = -1
	if exact {
		access, access_count := member(d, 0, "agent_access")
		if access_count != 0 {
			if access_count != 1 || d.nodes[access].kind != .String {
				return r, false
			}
			switch node_string(d, access) {
			case "none", "read-only", "workspace-write", "danger-full-access":
				r.agent_access = access
			case:
				return r, false
			}
		}
	}
	return r, true
}

// Keys are emitted in sorted order. Unknown struct fields are not carried.
@(private)
render_receipt :: proc(d: ^Doc, r: Receipt, exact: bool, out: ^[dynamic]u8) -> bool {
	time := d.nodes[r.occurred]
	text :: proc(d: ^Doc, out: ^[dynamic]u8, label: string, n: i32) -> bool {
		return put(out, label) && render_string(out, node_string(d, n))
	}
	if !put(out, "{") ||
	   (r.agent_access >= 0 && (!text(d, out, `"agent_access":`, r.agent_access) || !put(out, ","))) ||
	   !text(d, out, `"envelope":{"event_id":`, r.envelope_event) ||
	   !put(out, `,"occurred_at":`) || !put(out, string(d.src[time.start:time.end])) ||
	   !put(out, `,"payload":`) || !render_node(d, r.payload, out) ||
	   !text(d, out, `,"source_id":`, r.source_id) ||
	   !text(d, out, `},"event_id":`, r.event_id) {
		return false
	}
	tag: string
	switch r.kind {
	case .Dispatched: tag = `,"outcome":{"kind":"dispatched","session_id":`
	case .Skipped: tag = `,"outcome":{"kind":"skipped","reason":`
	case .Failed: tag = `,"outcome":{"kind":"failed","reason":`
	}
	return text(d, out, tag, r.detail) &&
		text(d, out, `},"receipt_id":`, r.receipt_id) &&
		(!exact || put(out, `,"replayed":false`)) &&
		text(d, out, `,"rule_id":`, r.rule_id) &&
		put(out, "}")
}
