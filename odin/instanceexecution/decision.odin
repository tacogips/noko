// Package instanceexecution is the pure decision of local instance execution
// (docs/migration/noko-local-instance-execution.md). It decides over one key.
// The store supplies the outstanding reservation and the addressed record and
// applies the returned record. Nothing here reads, writes or launches.
package instanceexecution

MAX_REVISION :: u64(max(i64))
MAX_SESSION :: u64(max(i64))

Phase :: enum u8 {
	Starting,
	Running,
	Cancelling,
	Completed,
	Failed,
	Cancelled,
}

// Starting, running and cancelling each hold the one reservation of a key.
active :: proc "contextless" (p: Phase) -> bool {
	return p == .Starting || p == .Running || p == .Cancelling
}

phase_names := [Phase]string {
	.Starting   = "starting",
	.Running    = "running",
	.Cancelling = "cancelling",
	.Completed  = "completed",
	.Failed     = "failed",
	.Cancelled  = "cancelled",
}

Digests :: struct {
	revision, instance: [32]u8,
}

// The selected definition and the row revision it was bound to.
Selection :: struct {
	present:  bool,
	revision: u64,
	digests:  Digests,
}

// session zero means absent.
Record :: struct {
	session:  u64,
	revision: u64, // row revision at admission
	selected: Digests,
	phase:    Phase,
}

// What the store knows about one key under its writer lock.
Context :: struct {
	authorized: bool,
	live:       bool,
	row:        u64,
	birth:      Digests,
	selection:  Selection,
	held:       Record, // the outstanding reservation
	target:     Record, // the record the request addresses
	next:       u64, // next unused session, zero when exhausted
}

Op :: enum u8 {
	Reload,
	Run,
	Start,
	Cancel,
	Settle,
	Abandon,
}

Request :: struct {
	op:        Op,
	expected:  u64,
	session:   u64,
	candidate: Digests, // Reload: the authored file, compared with birth
	applied:   Digests, // Reload: what the selection stores
	outcome:   Phase, // Settle
	journaled: bool, // Cancel and Abandon: the matching journal exists
}

Reason :: enum u8 {
	None,
	Denied,
	Not_Found,
	Stale,
	Busy,
	Mismatch,
	Unselected,
	Exhausted,
	Settled,
	Unavailable,
	Invalid,
}

Effect :: enum u8 {
	None,
	Select, // publish Decision.selection
	Reserve, // insert Decision.record
	Update, // replace the record of Decision.record.session
	Release, // delete the record of Decision.record.session
	Signal, // repeat of an accepted cancellation
}

Decision :: struct {
	reason:    Reason,
	effect:    Effect,
	record:    Record,
	selection: Selection,
	// The first accepted cancellation. Only then is its reason label stored.
	first:     bool,
}

@(private)
refuse :: proc "contextless" (reason: Reason) -> Decision {
	return {reason = reason}
}

// A denial has no effect, so the store has nothing to apply.
decide :: proc "contextless" (c: Context, r: Request) -> Decision {
	return decide_with_policy(c, r, false)
}

@(private)
decide_with_policy :: proc "contextless" (c: Context, r: Request, overlap: bool) -> Decision {
	if !c.authorized { return refuse(.Denied) }
	switch r.op {
	case .Reload:
		if !c.live { return refuse(.Not_Found) }
		if r.expected != c.row { return refuse(.Stale) }
		if !overlap && c.held.session != 0 { return refuse(.Busy) }
		if !c.selection.present && r.candidate != c.birth { return refuse(.Mismatch) }
		next := Selection{present = true, revision = c.row, digests = r.applied}
		if next == c.selection { return {selection = next} }
		return {effect = .Select, selection = next}
	case .Run:
		if !c.live { return refuse(.Not_Found) }
		if r.expected != c.row { return refuse(.Stale) }
		if !overlap && c.held.session != 0 { return refuse(.Busy) }
		if !c.selection.present || c.selection.revision != c.row { return refuse(.Unselected) }
		if c.next == 0 || c.next >= MAX_SESSION { return refuse(.Exhausted) }
		return {effect = .Reserve, record = {session = c.next, revision = c.row, selected = c.selection.digests, phase = .Starting}}
	case .Start:
		t := c.target
		if t.session == 0 || t.session != r.session { return refuse(.Not_Found) }
		if t.phase != .Starting { return refuse(.Stale) }
		if !c.live || c.row != t.revision || c.selection.digests != t.selected { return refuse(.Stale) }
		t.phase = .Running
		return {effect = .Update, record = t}
	case .Cancel:
		t := c.target
		if t.session == 0 || t.session != r.session { return refuse(.Not_Found) }
		if r.expected != t.revision { return refuse(.Stale) }
		if !active(t.phase) { return refuse(.Settled) }
		if !r.journaled { return refuse(.Unavailable) }
		if t.phase == .Cancelling { return {effect = .Signal, record = t} }
		t.phase = .Cancelling
		return {effect = .Update, record = t, first = true}
	case .Settle:
		t := c.target
		if t.session == 0 || t.session != r.session { return refuse(.Not_Found) }
		if active(r.outcome) { return refuse(.Invalid) }
		if !active(t.phase) {
			if t.phase == r.outcome { return {record = t} }
			return refuse(.Settled)
		}
		t.phase = r.outcome
		return {effect = .Update, record = t}
	case .Abandon:
		t := c.target
		if t.session == 0 || t.session != r.session { return refuse(.Not_Found) }
		if !active(t.phase) { return refuse(.Settled) }
		if r.journaled { return refuse(.Busy) }
		return {effect = .Release, record = t}
	}
	return refuse(.Invalid)
}
