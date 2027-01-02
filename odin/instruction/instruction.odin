// Pure decisions of the local instruction inbox. One row is one authorized
// instruction. Every transition of a row goes through `step`, which the Hako
// SQLite store, the Lean theorem and the Quint replay all describe. This
// package has no filesystem, clock, database, transport or host import.
package instruction

MAX_AFTER :: 8
MAX_TEXT :: 4096

// Compile-time seeded defects for negative controls. Empty in production.
MUTANT :: #config(INSTRUCTION_MUTANT, "")

ID :: [16]u8
Digest :: [32]u8

State :: enum u8 {
	Absent,
	Pending,
	Claimed,
	Started,
	Completed,
	Denied,
	Failed,
	Cancelled,
}

Reason :: enum u8 {
	None,
	Repeat, // the same binding is already recorded
	Conflict,
	Absent,
	Terminal,
	Indeterminate, // started without durable delivery evidence
	Not_Claimed,
	Stale_Owner,
	Consent,
	Policy,
	Cancelled,
	Binding,
	Order,
	Clock,
	Expired,
	Evidence,
	Overflow,
	Invalid,
}

Row :: struct {
	state:     State,
	owner:     u64, // claim owner, zero when unclaimed
	fence:     u64, // increases with every claim
	last_time: u64, // latest trusted second recorded for this row
}

// Live facts sampled under the host, topic and board guards.
Facts :: struct {
	consent, policy, cancelled, binding, order: bool,
	now, deadline:                              u64,
}

Op :: enum u8 {
	Intake,
	Claim,
	Start,
	Release,
	Complete,
	Deny,
	Fail,
	Cancel,
	Reconcile,
}

Event :: struct {
	op:        Op,
	owner:     u64,
	fence:     u64,
	facts:     Facts,
	same:      bool, // Intake: the recorded binding equals the offered one
	delivered: bool, // Complete and Reconcile: durable signed delivery exists
}

terminal :: proc "contextless" (s: State) -> bool {
	return s == .Completed || s == .Denied || s == .Failed || s == .Cancelled
}

// Every live condition of a start, in refusal priority.
start_guard :: proc(last_time: u64, f: Facts) -> Reason {
	if !f.consent {return .Consent}
	if !f.policy {return .Policy}
	if MUTANT != "no_cancel" && f.cancelled {return .Cancelled}
	if !f.binding {return .Binding}
	if MUTANT != "no_order" && !f.order {return .Order}
	if f.now < last_time {return .Clock}
	if MUTANT == "inclusive_expiry" {
		if f.now > f.deadline {return .Expired}
	} else {
		if f.now >= f.deadline {return .Expired}
	}
	return .None
}

// Exact ordered equality. Equal length with another order is a mismatch.
order_matches :: proc(signed, supplied: []ID) -> bool {
	if len(signed) != len(supplied) {return false}
	for id, i in signed {
		if supplied[i] != id {return false}
	}
	return true
}

@(private)
owned :: proc(r: Row, e: Event) -> bool {
	if MUTANT == "no_fence" {return true}
	return e.owner != 0 && r.owner == e.owner && r.fence == e.fence
}

// Apply one event. A reason other than None returns the row unchanged.
step :: proc(r: Row, e: Event) -> (next_row: Row, why: Reason) {
	next_row = r
	switch e.op {
	case .Intake:
		if r.state != .Absent {return r, e.same ? Reason.Repeat : Reason.Conflict}
		next_row = Row{state = .Pending, last_time = e.facts.now}
	case .Claim:
		// The caller holds the exclusive host lock, so a Claimed row has no
		// living owner. Age alone never moves a row.
		if e.owner == 0 {return r, .Invalid}
		#partial switch r.state {
		case .Pending, .Claimed:
		case .Started: return r, .Indeterminate
		case .Absent: return r, .Absent
		case: return r, .Terminal
		}
		if r.fence == max(u64) {return r, .Overflow}
		next_row.state = .Claimed
		next_row.owner = e.owner
		next_row.fence = r.fence + 1
	case .Start:
		if r.state != .Claimed && !(MUTANT == "no_started_guard" && r.state == .Started) {return r, .Not_Claimed}
		if !owned(r, e) {return r, .Stale_Owner}
		if refused := start_guard(r.last_time, e.facts); refused != .None {return r, refused}
		next_row.state = .Started
		next_row.last_time = e.facts.now
	case .Release:
		if r.state != .Claimed {return r, .Not_Claimed}
		if !owned(r, e) {return r, .Stale_Owner}
		next_row.state = .Pending
		next_row.owner = 0
	case .Complete:
		if r.state != .Started {return r, .Not_Claimed}
		if !owned(r, e) {return r, .Stale_Owner}
		if !e.delivered {return r, .Evidence}
		next_row.state = .Completed
	case .Deny, .Fail, .Cancel:
		if r.state != .Claimed && r.state != .Started {return r, terminal(r.state) ? Reason.Terminal : Reason.Not_Claimed}
		if !owned(r, e) {return r, .Stale_Owner}
		next_row.state = e.op == .Deny ? State.Denied : e.op == .Fail ? State.Failed : State.Cancelled
	case .Reconcile:
		#partial switch r.state {
		case .Started:
		case .Absent: return r, .Absent
		case .Pending, .Claimed: return r, .Not_Claimed
		case: return r, .Terminal
		}
		if !e.delivered {return r, .Indeterminate}
		next_row.state = .Completed
	}
	return next_row, .None
}

// UUIDv7 shape: version nibble 7 and the RFC variant.
id_valid :: proc(id: ID) -> bool {
	return id[6] >> 4 == 7 && id[8] >> 6 == 2
}

// Canonical lowercase 8-4-4-4-12 text.
id_parse :: proc(text: string) -> (id: ID, ok: bool) {
	if len(text) != 36 {return {}, false}
	nibble :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		}
		return 0, false
	}
	at := 0
	for i in 0 ..< 16 {
		if at == 8 || at == 13 || at == 18 || at == 23 {
			if text[at] != '-' {return {}, false}
			at += 1
		}
		hi := nibble(text[at]) or_return
		lo := nibble(text[at + 1]) or_return
		id[i] = hi << 4 | lo
		at += 2
	}
	return id, id_valid(id)
}

id_format :: proc(id: ID, out: ^[36]u8) -> string {
	digits := "0123456789abcdef"
	at := 0
	for b, i in id {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[at] = '-'
			at += 1
		}
		out[at] = digits[b >> 4]
		out[at + 1] = digits[b & 0xf]
		at += 2
	}
	return string(out[:at])
}
