package runstate

import "core:crypto/sha2"
import fc "../flowcore"

Ref :: struct {
	size: u32,
	hash: [32]u8,
}

Cause :: enum u8 {
	None, Succeeded, Failed, Step_Limit, Timeout, Cancelled, Stalled,
	Ambiguous, Exhausted, Internal, Out_Of_Memory,
}

Disposition :: enum u8 {Absent, Success, Failure, Unlaunched, Uncertain}

Receipt :: struct {
	ticket: fc.Ticket,
	attempt, revision: u64,
	disposition: Disposition,
	output: Ref,
	failure: Cause,
}

Terminal :: struct {
	identity: Identity,
	revision: u64,
	cause: Cause,
	decisive: Key,
	used: u32,
	highest_attempt: u64,
	sink: Ref,
	uncertain: [fc.MAX_CONCURRENCY]Key,
	uncertain_count: u32,
}

// Park and the two answers are wire tags 7, 8 and 9 (see wait.odin). Reconcile
// and Loss are tags 10 and 11.
// Reconcile and Loss exist only in version two histories. Version one codecs
// reject them. Loss records that this coordinator lost the result of one
// dispatched effect while its issuance cannot be excluded. It carries the Lost
// outcome, closes nothing and grants nothing. A definite failure stays Complete
// with Failed and a proven nonlaunch stays Complete with Internal.
// Replace_Reserve (12) is the monitored-only edge from a Dispatched entry to a
// Reserved successor of the same logical ticket. The key names the old
// attempt and the record issues the new one. Legacy headers reject it.
// Prompt_Reject (13) and Prompt_Retry (14) exist only under a prompt_retry
// header (see prompt_retry.odin). No store admits them until it defines a new
// binding version.
Operation :: enum u8 {
	Reserve, Dispatch, Progress, Complete, Stop, Poll, Recover, Park, Answer_True, Answer_False,
	Reconcile = 10, Loss = 11, Replace_Reserve = 12,
	Prompt_Reject = 13,
	Prompt_Retry = 14,
	// Keyed observation without a scheduler effect. Only a watch journal
	// may select it, with its accompanying evidence commitment.
	Watch_Meta = 15,
}
Outcome :: enum u8 {None, Success, Failed, Internal, Out_Of_Memory, Cancelled, Timeout, Lost}
Stop_Reason :: enum u8 {None, Cancel, Clock_Lost, Internal, Out_Of_Memory, Exhausted, Watch_Budget}

// Exhausted is an internal journal tag only. Zero values in unused fields
// keep records canonical. The payload never becomes part of the record.
Event :: struct {
	op: Operation,
	key: Key,
	outcome: Outcome,
	reason: Stop_Reason,
}

Command :: struct {
	using event: Event,
	payload: []u8,
}

Record :: struct {
	identity: Identity,
	expected, revision, now_ms: u64,
	event: Event,
	issued: [fc.MAX_CONCURRENCY]Key,
	issued_count: u32,
	closed: [fc.MAX_CONCURRENCY]Receipt,
	closed_count: u32,
	has_route: bool,
	route: fc.Route,
	terminal: Terminal,
}

Status :: enum u8 {Invalid, Prepared, Rejected_Identity, Rejected_Revision, Frozen, Stale, Idle}
Decision :: struct {
	status: Status,
	record: Record,
}

// Opaque caller-owned cache. Never serialize a Workspace. The caller supplies
// the same immutable, digest-verified Plan throughout a run and validates
// the definition and policy against Header on every open.
Workspace :: struct {
	header: Header,
	revision, last_ms, highest_attempt: u64,
	scheduler: fc.Sched,
	active: [fc.MAX_CONCURRENCY]Active,
	active_n: int,
	receipts: [fc.MAX_BUDGET]Receipt,
	terminal: Terminal,
	pause_uncertain: bool, // version two contract, fixed at creation, never inferred
	source_step: u32,
	wait: Wait,
	prompt: Prompt_State,
	input: Ref,
	slots: [fc.MAX_ITEMS]Ref,
	text: [fc.MAX_JOINED_BYTES]u8,
	items: [fc.MAX_ITEMS][fc.MAX_TEXT_BYTES]u8,
	// A dynamic fan-out keeps its items in text and its results here (dynamic.odin).
	dyn: Dynamic_Wave,
	mixed: Mixed_Wave,
	arena: [fc.MAX_JOINED_BYTES]u8,
}

#assert(size_of(Workspace) <= 512*1024)
#assert(size_of(Record) <= 2048)

create :: proc(out: ^Workspace, plan: ^fc.Plan, header: Header) -> bool {
	if out == nil || !header_valid(header) {return false}
	if plan == nil || header.commands != fc.plan_versioned(plan) {return false}
	if header.dynamic_items != fc.plan_dynamic(plan) {return false}
	scheduler, ok := fc.sched_init(plan, header.identity.run_id, header.limit)
	if !ok {return false}
	scheduler.refill_static = header.watch == .Normal
	out^ = {header = header, revision = 1, last_ms = header.start_ms, scheduler = scheduler}
	return true
}

receipt :: proc(s: ^Workspace, ticket: fc.Ticket) -> (Receipt, bool) {
	if s == nil || s.revision == 0 || ticket.serial == 0 || ticket.serial > s.scheduler.used || ticket.serial > len(s.receipts) {return {}, false}
	r := s.receipts[ticket.serial-1]
	if r.ticket != ticket || r.disposition == .Absent {return {}, false}
	return r, true
}

@(private)
result_ref :: proc(data: []u8) -> (result: Ref) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, result.hash[:])
	result.size = u32(len(data))
	return
}

// Borrow only until workspace reuse. Never use a view as dispatch authority.
reservation_input :: proc(s: ^Workspace, plan: ^fc.Plan, key: Key) -> (kind: fc.Node_Kind, input: string, ok: bool) {
	if s == nil || s.revision == 0 || plan == nil || !plan.admitted || s.active_n < 0 || s.active_n > len(s.active) || s.input.size > len(s.text) {return {}, "", false}
	slot, live := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], key, .Reserved)
	if !live || !dependency_live(s, plan, key.ticket, s.active[slot].reservation_revision) || wait_blocks_dispatch(s, plan, key) {return {}, "", false}
	return fc.plan_node_kind(plan, key.ticket.step), input_for(s, plan, key.ticket), true
}

@(private)
input_for :: proc(s: ^Workspace, plan: ^fc.Plan, t: fc.Ticket) -> string {
	if t.wave != 0 {
		if answer, ok := answer_for(s, t); ok {return "true" if answer else "false"}
		if s.dyn.on {
			span := s.dyn.items[t.item]
			return string(s.text[span.off:][:span.len])
		}
		return fc.plan_item(plan, s.source_step, t.item)
	}
	return string(s.text[:s.input.size])
}

@(private)
join_items :: proc(s: ^Workspace, n: u32) -> bool {
	hex := "0123456789abcdef"
	if n == 0 || n > fc.MAX_ITEMS {return false}
	s.text[0] = '['
	pos := 1
	for i in 0..<n {
		size := s.slots[i].size
		if size == 0 || size > fc.MAX_TEXT_BYTES {return false}
		// Reserve the worst case for this item, both quotes, optional
		// separator and the final bracket before writing a single byte.
		need := 6*int(size) + 3 + int(i > 0)
		if need > len(s.text)-pos {return false}
		if i > 0 {s.text[pos] = ','; pos += 1}
		s.text[pos] = '"'
		pos += 1
		for b in s.items[i][:size] {
			if b == '"' || b == 92 {
				s.text[pos] = 92
				s.text[pos+1] = b
				pos += 2
			} else if b < 32 {
				s.text[pos], s.text[pos+1] = 92, 'u'
				s.text[pos+2], s.text[pos+3] = '0', '0'
				s.text[pos+4], s.text[pos+5] = hex[b >> 4], hex[b & 15]
				pos += 6
			} else {
				s.text[pos] = b
				pos += 1
			}
		}
		s.text[pos] = '"'
		pos += 1
	}
	s.text[pos] = ']'
	s.input = result_ref(s.text[:pos+1])
	return true
}

// Views borrow the workspace and expire when it is reused. They convey no
// dispatch authority; only a freshly committed Dispatch does that.
active_view :: proc(s: ^Workspace) -> []Active {
	if s == nil || s.revision == 0 || s.active_n < 0 || s.active_n > len(s.active) {return nil}
	return s.active[:s.active_n]
}

terminal_view :: proc(s: ^Workspace) -> (Terminal, bool) {
	if s == nil || s.revision == 0 || s.terminal.cause == .None {return {}, false}
	return s.terminal, true
}

head_revision :: proc(s: ^Workspace) -> u64 {
	if s == nil {return 0}
	return s.revision
}

input_view :: proc(s: ^Workspace) -> []u8 {
	if s == nil || s.revision == 0 || s.input.size > len(s.text) {return nil}
	return s.text[:s.input.size]
}
