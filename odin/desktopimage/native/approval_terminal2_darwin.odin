#+build darwin
package imagenative

import dd "../../desktopdelivery"

@(private)
APPROVAL_TERMINAL2_MAGIC :: "NOKOIMT2"
@(private)
APPROVAL_TERMINAL2_MAX :: 21687

@(private = "file")
TERMINAL2_INNER_MIN :: 105
@(private = "file")
TERMINAL2_INNER_MAX :: 3020
@(private = "file")
TERMINAL2_HEADER_BYTES :: len(APPROVAL_TERMINAL2_MAGIC) + size_of(u32)

@(private)
Approval_Terminal2_Incomplete :: struct {}

@(private)
Approval_Terminal2_Production :: struct {
	parents: Approval_Parent_Chain,
	candidate: Approval_Snapshot,
	images: [3]Approval_Revision,
}

@(private)
Approval_Terminal2_Verification :: struct {
	parents: Approval_Parent_Chain,
}

@(private)
Approval_Terminal2_Transfer :: struct {
	parents: Approval_Parent_Chain,
	sealed, durable: Approval_Snapshot,
}

@(private)
Approval_Terminal2_Evidence :: union {
	Approval_Terminal2_Incomplete,
	Approval_Terminal2_Production,
	Approval_Terminal2_Verification,
	Approval_Terminal2_Transfer,
}

@(private)
Approval_Terminal2 :: struct {
	call: Approval_Call,
	evidence: Approval_Terminal2_Evidence,
}

// The inner call has already passed the exact v1 validator. The completion
// fixes the evidence grammar and, for successful calls, supplies its grant.
@(private = "file")
terminal2_widths :: proc(call: ^Approval_Call, inner: int) -> (grant: Engine_Grant, evidence: int, ok: bool) {
	if call.opcode != .Terminal do return
	r := &call.result
	switch r.completion {
	case .Incomplete:
		return {}, 0, TERMINAL2_INNER_MIN <= inner && inner <= 367
	case .Candidate_Closed:
		return r.produced.record.grant, approval_parents_width(.Produce) + APPROVAL_SNAPSHOT_BASE_BYTES + 3 * APPROVAL_REVISION_BYTES, inner == 1174
	case .Observations_Complete:
		return r.verified.record.grant, approval_parents_width(.Verify), inner == 1439
	case .Handoff_Complete:
		m := &r.moved.record
		d := len(m.grant.destination.leaf)
		// The leaf occurs once in G and once in Approval.
		return m.grant, approval_parents_width(.Handoff) + 2 * (APPROVAL_SNAPSHOT_BASE_BYTES + d),
		       inner == 2356 + len(m.approval.binding.asset) + 2 * d && inner <= TERMINAL2_INNER_MAX
	case .Help_Written:
	}
	return
}

@(private = "file")
terminal2_evidence_fields :: proc(c: ^Approval_Cursor, v: ^Approval_Terminal2, grant: Engine_Grant) {
	if c.bad do return
	r := &v.call.result
	switch r.completion {
	case .Incomplete:
		if !c.reading {
			if _, ok := v.evidence.(Approval_Terminal2_Incomplete); !ok do c.bad = true
		} else {
			v.evidence = Approval_Terminal2_Incomplete{}
		}
	case .Candidate_Closed:
		p, ok := v.evidence.(Approval_Terminal2_Production)
		if !c.reading && !ok {
			c.bad = true
			return
		}
		p.parents = approval_parents_fields(c, p.parents, grant)
		p.candidate = approval_snapshot_fields(c, p.candidate)
		for &revision in p.images do revision = approval_revision_fields(c, revision)
		if c.bad || !terminal2_production_matches(r, &p) {
			c.bad = true
			return
		}
		if c.reading do v.evidence = p
	case .Observations_Complete:
		p, ok := v.evidence.(Approval_Terminal2_Verification)
		if !c.reading && !ok {
			c.bad = true
			return
		}
		p.parents = approval_parents_fields(c, p.parents, grant)
		if c.bad || terminal2_set_contains(r.verified.record.set, p.parents.deltas[0].subject.identity.id) {
			c.bad = true
			return
		}
		if c.reading do v.evidence = p
	case .Handoff_Complete:
		p, ok := v.evidence.(Approval_Terminal2_Transfer)
		if !c.reading && !ok {
			c.bad = true
			return
		}
		p.parents = approval_parents_fields(c, p.parents, grant)
		p.sealed = approval_snapshot_fields(c, p.sealed)
		p.durable = approval_snapshot_fields(c, p.durable)
		if c.bad || !terminal2_transfer_matches(&r.moved, &p) {
			c.bad = true
			return
		}
		if c.reading do v.evidence = p
	case .Help_Written:
		c.bad = true
	}
}

// The returned value's grant destinations and approval asset borrow bytes.
// Keep the input immutable and alive through every use of the value.
@(private)
decode_terminal2 :: proc(bytes: []u8) -> (Approval_Terminal2, dd.Error) {
	if len(bytes) > APPROVAL_TERMINAL2_MAX do return {}, .Bounds
	c := Approval_Cursor{input = bytes, reading = true, limit = len(bytes)}
	approval_literal(&c, APPROVAL_TERMINAL2_MAGIC)
	inner := approval_uint(&c, u32(0))
	if c.bad || inner < TERMINAL2_INNER_MIN || inner > TERMINAL2_INNER_MAX do return {}, .Record
	body := approval_take(&c, int(inner))
	if c.bad do return {}, .Record
	call, err := approval_decode(Approval_Call, body)
	if err != .None do return {}, err
	grant, width, ok := terminal2_widths(&call, int(inner))
	if !ok || width != c.limit - c.at do return {}, .Record

	value := Approval_Terminal2{call = call}
	start := c.at
	terminal2_evidence_fields(&c, &value, grant)
	if c.bad || c.at != c.limit do return {}, .Record
	// The literal and fixed-width inner length have unique encodings. v1
	// already re-encoded body byte-for-byte. Compare the remaining evidence.
	c = {input = bytes, comparing = true, at = start, limit = len(bytes)}
	terminal2_evidence_fields(&c, &value, grant)
	if c.bad || c.at != c.limit do return {}, .Record
	return value, .None
}

// Measure with nil. The destination must be disjoint from any borrowed
// fields. Validate the entire value and destination size before writing.
@(private)
encode_terminal2 :: proc(buffer: []u8, value: ^Approval_Terminal2) -> (int, dd.Error) {
	if value == nil || value.call.opcode != .Terminal do return 0, .Record
	inner, err := approval_encode(nil, value.call)
	if err != .None do return 0, err
	grant, width, ok := terminal2_widths(&value.call, inner)
	if !ok do return 0, .Record
	start := TERMINAL2_HEADER_BYTES + inner
	size := start + width
	if size > APPROVAL_TERMINAL2_MAX do return 0, .Bounds
	count := Approval_Cursor{limit = width}
	terminal2_evidence_fields(&count, value, grant)
	if count.bad || count.at != width do return 0, .Record
	if buffer == nil do return size, .None
	if len(buffer) < size do return 0, .Bounds

	c := Approval_Cursor{output = buffer, limit = size}
	approval_literal(&c, APPROVAL_TERMINAL2_MAGIC)
	approval_uint(&c, u32(inner))
	approval_fields(&c, value.call)
	if c.bad || c.at != start do return 0, .Record
	terminal2_evidence_fields(&c, value, grant)
	if c.bad || c.at != size do return 0, .Record
	return size, .None
}
