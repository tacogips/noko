package runstate

import "core:crypto/sha2"
import fc "../flowcore"

// Version two contract. A run created with pause_uncertain never freezes an
// open dispatch into Ambiguous on takeover. The open dispatch stays pending
// until one explicit operator failure decision names it. Version one
// workspaces keep the old behavior. Nothing here performs IO.

OPERATION_TAG :: "noko-operation-v2"

Operation_Id :: [32]u8

Pending :: struct {
	key: Key,
	id: Operation_Id,
	dispatch_revision: u64,
	lost: bool,
}

Projection :: enum u8 {Running, Paused_Uncertain, Terminal}

// Evidence names the selected dispatch. The caller proves the header digest
// and the dispatch revision from the verified chain prefix. A hash alone is
// never enough because the ID is recomputed here.
Evidence :: struct {
	header_digest: [32]u8,
	id: Operation_Id,
	key: Key,
	dispatch_revision: u64,
}

Verdict :: enum u8 {
	Accepted, Not_Paused_Contract, Not_Dispatched, Wrong_Id,
	Wrong_Dispatch_Revision, Multiple_Pending, Frozen, Bad_Digest,
}

@(private)
put_le64 :: proc "contextless" (dst: []u8, v: u64) {
	for i in 0..<8 {dst[i] = u8(v >> (8*u64(i)))}
}

@(private)
put_key :: proc "contextless" (dst: []u8, k: Key) {
	put_le64(dst[0:8], k.identity.run_id)
	for b, i in k.identity.definition {dst[8+i] = b}
	for b, i in k.identity.policy {dst[40+i] = b}
	put_le64(dst[72:80], k.ticket.run_id)
	fields := [4]u32{k.ticket.serial, k.ticket.step, k.ticket.wave, k.ticket.item}
	for v, i in fields {
		for j in 0..<4 {dst[80+4*i+j] = u8(v >> (8*u32(j)))}
	}
	put_le64(dst[96:104], k.attempt)
}

// SHA-256 of the fixed tag, the initial header digest and the full key in
// canonical store field order and widths. Owner, process and revision never
// enter it, so it survives takeover.
operation_id :: proc(header_digest: [32]u8, key: Key) -> (id: Operation_Id) {
	buf: [104]u8
	digest := header_digest
	put_key(buf[:], key)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(OPERATION_TAG))
	sha2.update(&ctx, digest[:])
	sha2.update(&ctx, buf[:])
	sha2.final(&ctx, id[:])
	return
}

// Select the version two contract at creation only.
create_v2 :: proc(out: ^Workspace, plan: ^fc.Plan, header: Header) -> bool {
	if header.monitored || header.commands {return false}
	if !create(out, plan, header) {return false}
	out.pause_uncertain = true
	return true
}

// Same as rebuild but replays under the version two contract.
rebuild_v2 :: proc(
	a, b: ^Workspace, plan: ^fc.Plan, header: Header, expected: Identity,
	expected_revision: u64, read: Read_Record, ctx: rawptr,
) -> (head: ^Workspace, ok: bool) {
	return rebuild_mode(a, b, plan, header, expected, expected_revision, read, ctx, true)
}

@(private)
has_dispatched :: proc "contextless" (entries: []Active) -> bool {
	for e in entries {if e.phase == .Dispatched {return true}}
	return false
}

@(private)
dispatched_count :: proc "contextless" (entries: []Active) -> (n: int) {
	for e in entries {if e.phase == .Dispatched {n += 1}}
	return
}

// Status is a pure projection of the journal and writes nothing.
project :: proc(s: ^Workspace) -> Projection {
	if s == nil || s.revision == 0 {return .Running}
	if s.terminal.cause != .None {return .Terminal}
	if s.pause_uncertain && has_dispatched(s.active[:s.active_n]) {return .Paused_Uncertain}
	return .Running
}

// List every open dispatch in ticket serial order. Returns the full count
// even when out is shorter, so the caller can fail closed on truncation.
pending :: proc(s: ^Workspace, header_digest: [32]u8, out: []Pending) -> (count: int) {
	if s == nil || s.revision == 0 || s.terminal.cause != .None || s.active_n < 0 || s.active_n > len(s.active) {return 0}
	last := u32(0)
	for _ in 0..<s.active_n {
		best := -1
		for e, i in s.active[:s.active_n] {
			if e.phase != .Dispatched || e.key.ticket.serial <= last {continue}
			if best < 0 || e.key.ticket.serial < s.active[best].key.ticket.serial {best = i}
		}
		if best < 0 {break}
		e := s.active[best]
		if count < len(out) {
			out[count] = {key = e.key, id = operation_id(header_digest, e.key), dispatch_revision = e.dispatch_revision, lost = e.lost}
		}
		count += 1
		last = e.key.ticket.serial
	}
	return
}

// Pure evidence check. It never mutates the workspace.
check_evidence :: proc(s: ^Workspace, ev: Evidence) -> Verdict {
	if s == nil || s.revision == 0 || ev.header_digest == ([32]u8{}) {return .Bad_Digest}
	if !s.pause_uncertain {return .Not_Paused_Contract}
	if s.terminal.cause != .None {return .Frozen}
	entries := s.active[:s.active_n]
	index := -1
	for e, i in entries {
		if e.key == ev.key && e.phase == .Dispatched {index = i}
	}
	if index < 0 {return .Not_Dispatched}
	if ev.id != operation_id(ev.header_digest, ev.key) {return .Wrong_Id}
	if ev.dispatch_revision != entries[index].dispatch_revision {return .Wrong_Dispatch_Revision}
	if dispatched_count(entries) != 1 {return .Multiple_Pending}
	return .Accepted
}

// Prepare the one operator failure decision. Cancellation, timeout and
// clock loss in the sample still win and freeze their own cause. A rejected
// verdict leaves both workspaces and the journal untouched.
reconcile_failure :: proc(
	current: ^Workspace, plan: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, ev: Evidence, scratch: ^Workspace,
) -> (Decision, Verdict) {
	verdict := check_evidence(current, ev)
	if verdict != .Accepted {return {}, verdict}
	command := Command{event = {op = .Reconcile, key = ev.key, outcome = .Failed}}
	return propose(current, plan, expected, revision, sample, command, scratch, false), .Accepted
}

// Prepare the explicit live loss decision for one open dispatch of a version
// two run. It closes nothing, supplies no output and grants no right. A stop
// in the sample still wins and freezes its own cause. A rejected command
// leaves both workspaces and the journal untouched.
record_loss :: proc(
	current: ^Workspace, plan: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, key: Key, scratch: ^Workspace,
) -> Decision {
	command := Command{event = {op = .Loss, key = key, outcome = .Lost}}
	return propose(current, plan, expected, revision, sample, command, scratch, false)
}

@(private)
check_loss :: proc(s: ^Workspace, c: Command) -> (index: int, status: Status) {
	if !s.pause_uncertain || c.outcome != .Lost || c.reason != .None || len(c.payload) != 0 {return 0, .Invalid}
	i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], c.key, .Dispatched)
	// A second loss for the same dispatch is stale, never a second fact.
	if !ok || s.active[i].lost {return 0, .Stale}
	return i, .Prepared
}

@(private)
check_reconcile :: proc(s: ^Workspace, c: Command) -> (index: int, status: Status) {
	if !s.pause_uncertain || c.outcome != .Failed || c.reason != .None || len(c.payload) != 0 {return 0, .Invalid}
	i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], c.key, .Dispatched)
	if !ok {return 0, .Stale}
	// Several unresolved dispatches fail closed. No sibling is guessed.
	if dispatched_count(s.active[:s.active_n]) != 1 {return 0, .Invalid}
	return i, .Prepared
}
