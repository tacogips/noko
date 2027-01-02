package runhost

// Canonical commitment of the typed HTTP inputs of a durable run
// (docs/migration/noko-grant-durable-host.md). The digest goes into the
// existing binding fingerprint slot under the reserved domain NOKOHTP1. It is a
// pure function of reviewed, nonsecret host data. It never hashes struct
// memory, pointers, callbacks or map order, and it carries no prompt,
// credential, usable handle or raw configuration. Every field and every row is
// framed by a big-endian u32 byte length. Integers are fixed width big endian,
// and enums, masks and booleans have explicit values.

import fr "../flowrun"
import policy "../agentpolicy"
import "../turnprofile"
import "core:mem"

// Reserved exclusively for HTTP. NOKOHST1 to 3 and NOKOPLN1 to 3 are other
// domains. NOKOHST4, NOKODRV1, NOKOHSR1 and NOKOPLN* of later checkouts are
// never reinterpreted as this one.
BINDING_MAGIC_HTTP :: "NOKOHTP1"

HTTP_MANIFEST_SCHEMA :: 1

// Longest accepted string. All reviewed strings are far shorter.
@(private)
HTTP_FIELD_MAX :: 256
// 24 strings and 64 integers per row, each with a four byte frame.
@(private)
HTTP_ROW_MAX :: 24 * (HTTP_FIELD_MAX + 4) + 64 * 12
// Domain, schema, count and five framed header integers.
@(private)
HTTP_HEAD_MAX :: 8 + 4 + 4 + 5 * 12
@(private)
HTTP_MANIFEST_CAP :: HTTP_HEAD_MAX + fr.MAX_TURN_NODES * (4 + HTTP_ROW_MAX)

@(private)
Mw :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private)
mw_raw :: proc(w: ^Mw, b: []u8) {
	if !w.ok || len(b) > len(w.buf) - w.n {
		w.ok = false
		return
	}
	copy(w.buf[w.n:], b)
	w.n += len(b)
}

@(private)
mw_u32 :: proc(w: ^Mw, v: u32) {
	b := [4]u8{u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)}
	mw_raw(w, b[:])
}

@(private)
mw_u64_raw :: proc(w: ^Mw, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {
		b[i] = u8(v >> u64(56 - 8 * i))
	}
	mw_raw(w, b[:])
}

// A framed byte field. The bound is checked before any copy.
@(private)
mw_str :: proc(w: ^Mw, s: string) {
	if len(s) > HTTP_FIELD_MAX {
		w.ok = false
		return
	}
	mw_u32(w, u32(len(s)))
	mw_raw(w, transmute([]u8)s)
}

@(private)
mw_u64 :: proc(w: ^Mw, v: u64) {
	mw_u32(w, 8)
	mw_u64_raw(w, v)
}

@(private)
mw_u8 :: proc(w: ^Mw, v: u8) {
	mw_u32(w, 1)
	b := [1]u8{v}
	mw_raw(w, b[:])
}

@(private)
mw_bool :: proc(w: ^Mw, v: bool) {
	mw_u8(w, 1 if v else 0)
}

@(private)
mw_limits :: proc(w: ^Mw, l: policy.Limits) {
	mw_u64(w, l.deadline_ms)
	mw_u64(w, l.stream_bytes)
	mw_u64(w, l.result_bytes)
	mw_u64(w, u64(l.events))
}

// Masks accept only the bits that exist today. An unknown bit is noncanonical.
@(private)
mw_ops :: proc(w: ^Mw, v: policy.Operations) {
	m := transmute(u8)v
	if m & ~u8(0x0f) != 0 {
		w.ok = false
		return
	}
	mw_u8(w, m)
}

@(private)
mw_outs :: proc(w: ^Mw, v: policy.Outputs) {
	m := transmute(u8)v
	if m & ~u8(0x07) != 0 {
		w.ok = false
		return
	}
	mw_u8(w, m)
}

@(private)
mw_permit :: proc(w: ^Mw, p: policy.Http_Permit) {
	mw_bool(w, p.allow)
	mw_str(w, p.endpoint)
}

@(private)
mw_request :: proc(w: ^Mw, q: policy.Request) {
	// The attempt and prompt exist only at dispatch. They must be empty here.
	if q.attempt != (policy.Attempt{}) || len(q.prompt) != 0 {
		w.ok = false
		return
	}
	if u8(q.operation) > u8(policy.Operation.Decision) || u8(q.output) > u8(policy.Output_Mode.Approved) ||
	   u8(q.decision) > u8(policy.Decision_Provider.OpenRouter) || u8(q.tools) > 2 || u8(q.permission) > u8(policy.Permission.Deny_All) {
		w.ok = false
		return
	}
	mw_str(w, q.vendor)
	mw_str(w, q.model)
	mw_str(w, q.endpoint)
	// The generated target is the exact public base of the profile.
	mw_str(w, turnprofile.base_of(turnprofile.profile_of(q.vendor)))
	mw_u64(w, q.workspace_id)
	mw_u8(w, u8(q.operation))
	mw_u8(w, u8(q.output))
	mw_u8(w, u8(q.decision))
	mw_u8(w, u8(q.tools))
	mw_u8(w, u8(q.permission))
	mw_u64(w, q.features)
}

@(private)
mw_row :: proc(w: ^Mw, r: fr.Turn_Request, handle_issuer, handle_id, handle_gen: u64) {
	mw_str(w, r.node_id)
	mw_request(w, r.request)
	a := r.authority
	mw_bool(w, a.consent)
	mw_u64(w, a.revision)
	mw_request(w, a.request)
	mw_u64(w, a.launcher_id)
	mw_u64(w, a.launcher_revision)
	mw_u64(w, a.workspace_revision)
	mw_str(w, a.executable)
	mw_str(w, a.cwd)
	mw_str(w, a.home)
	mw_str(w, a.codex_home)
	mw_ops(w, a.operations)
	mw_outs(w, a.outputs)
	mw_limits(w, a.ceilings)
	mw_permit(w, a.http)
	l := r.launcher
	mw_u64(w, l.id)
	mw_u64(w, l.revision)
	mw_str(w, l.vendor)
	mw_str(w, l.model)
	mw_str(w, l.executable)
	mw_bool(w, l.restricted_profile)
	mw_ops(w, l.operations)
	mw_outs(w, l.outputs)
	mw_limits(w, l.ceilings)
	mw_permit(w, l.http)
	k := r.workspace
	mw_u64(w, k.id)
	mw_u64(w, k.revision)
	mw_u64(w, k.launcher_id)
	mw_str(w, k.cwd)
	mw_str(w, k.home)
	mw_str(w, k.codex_home)
	mw_bool(w, k.isolated)
	mw_bool(w, k.allow_launch)
	mw_bool(w, k.allow_read)
	mw_ops(w, k.operations)
	mw_outs(w, k.outputs)
	mw_limits(w, k.ceilings)
	mw_permit(w, k.http)
	mw_limits(w, r.limits)
	mw_u64(w, handle_issuer)
	mw_u64(w, handle_id)
	mw_u64(w, handle_gen)
}

// SHA-256 over the domain, schema, count, run, plan, execution, clock and
// broker issuer, then every row in canonical node ID byte order. The owner
// epoch, probe, lease and actual prompt are bound separately at dispatch.
// False for any overflow, unknown value, missing or duplicate offer, or a
// count outside 1 to MAX_TURN_NODES. Allocates and wipes one scratch buffer.
@(private)
http_manifest_digest :: proc(run_id: u64, turns: []fr.Turn_Request, c: fr.Turn_Context, a: mem.Allocator) -> (digest: [32]u8, ok: bool) {
	n := len(turns)
	if n < 1 || n > fr.MAX_TURN_NODES || len(c.offers) != n || run_id == 0 {
		return {}, false
	}
	// Canonical order by node ID bytes. Duplicate IDs are refused.
	order: [fr.MAX_TURN_NODES]int
	for i in 0 ..< n {
		order[i] = i
	}
	for i in 1 ..< n {
		j := i
		for j > 0 && turns[order[j - 1]].node_id > turns[order[j]].node_id {
			order[j - 1], order[j] = order[j], order[j - 1]
			j -= 1
		}
	}
	for i in 1 ..< n {
		if turns[order[i - 1]].node_id == turns[order[i]].node_id {
			return {}, false
		}
	}
	buf, err := make([]u8, HTTP_MANIFEST_CAP, a)
	if err != nil {
		return {}, false
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
	}
	w := Mw{buf = buf, ok = true}
	mw_raw(&w, transmute([]u8)string(BINDING_MAGIC_HTTP))
	mw_u32(&w, HTTP_MANIFEST_SCHEMA)
	mw_u32(&w, u32(n))
	mw_u64(&w, run_id)
	mw_u64(&w, c.plan)
	mw_u64(&w, c.execution)
	mw_u64(&w, c.clock_id)
	mw_u64(&w, c.broker.issuer)
	row := make([]u8, HTTP_ROW_MAX, a)
	if row == nil {
		return {}, false
	}
	defer {
		mem.zero_explicit(raw_data(row), len(row))
		delete(row, a)
	}
	for i in 0 ..< n {
		r := turns[order[i]]
		found := false
		offer: fr.Turn_Offer
		for o in c.offers {
			if o.node_id == r.node_id {
				if found {
					return {}, false
				}
				found = true
				offer = o
			}
		}
		if !found {
			return {}, false
		}
		rw := Mw{buf = row, ok = true}
		mw_row(&rw, r, offer.handle.issuer, offer.handle.id, offer.handle.generation)
		if !rw.ok {
			return {}, false
		}
		mw_u32(&w, u32(rw.n))
		mw_raw(&w, row[:rw.n])
	}
	if !w.ok {
		return {}, false
	}
	return sha256(buf[:w.n]), true
}
