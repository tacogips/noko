package runstate

import fc "../flowcore"

// The store supplies a stable snapshot, followed by exactly one End.
// Payload is borrowed until the next read. It is present for the reference
// record_payload names (a recorded success under the matching header, or a
// failure that keeps evidence) and for the canonical window overflow closure,
// and absent from every other record.
Read_Status :: enum u8 {Failed, Next, End}
Read_Record :: #type proc(ctx: rawptr) -> (record: Record, payload: []u8, status: Read_Status)

// Both buffers are unpublished scratch. On failure revoke the partial head.
// Neither success nor an outstanding Dispatched record grants launch rights.
rebuild :: proc(
	a, b: ^Workspace, plan: ^fc.Plan, header: Header, expected: Identity,
	expected_revision: u64, read: Read_Record, ctx: rawptr,
) -> (head: ^Workspace, ok: bool) {
	return rebuild_mode(a, b, plan, header, expected, expected_revision, read, ctx, false)
}

// Same replay for a derived journal. The seed is checked and applied by
// create_derived, so a missing or changed seed never falls back to entry.
rebuild_derived :: proc(
	a, b: ^Workspace, plan: ^fc.Plan, header: Header, seed: Seed, expected: Identity,
	expected_revision: u64, read: Read_Record, ctx: rawptr,
) -> (head: ^Workspace, ok: bool) {
	checked := seed
	return rebuild_mode(a, b, plan, header, expected, expected_revision, read, ctx, false, &checked)
}

// The version two contract never mixes with a monitored header or a derived
// seed. Either mixture is refused and never reinterpreted.
@(private)
rebuild_mode :: proc(
	a, b: ^Workspace, plan: ^fc.Plan, header: Header, expected: Identity,
	expected_revision: u64, read: Read_Record, ctx: rawptr, pause_uncertain: bool,
	seed: ^Seed = nil,
) -> (head: ^Workspace, ok: bool) {
	if a == nil || b == nil || a == b {return nil, false}
	defer if !ok {
		a.revision = 0
		b.revision = 0
	}
	if header.identity != expected || expected_revision < 1 || expected_revision > MAX_REVISION || read == nil {
		return nil, false
	}
	if pause_uncertain && (header.monitored || seed != nil) {return nil, false}
	created := create(a, plan, header) if seed == nil else create_derived(a, plan, header, seed^)
	if !created {return nil, false}
	a.pause_uncertain = pause_uncertain
	current, scratch := a, b
	for current.revision < expected_revision {
		r, bytes, status := read(ctx)
		if status != .Next || !apply_record(current, plan, r, bytes, scratch) {return nil, false}
		current, scratch = scratch, current
	}
	_, extra, end := read(ctx)
	if end != .End || len(extra) != 0 {return nil, false}
	scratch.revision = 0
	return current, true
}

terminal_result :: proc(s: ^Workspace) -> (Terminal, string, bool) {
	if s == nil || s.revision == 0 || s.terminal.cause == .None || s.input.size > len(s.text) {return {}, "", false}
	if s.terminal.cause != .Succeeded {return s.terminal, "", true}
	return s.terminal, string(s.text[:s.input.size]), true
}
