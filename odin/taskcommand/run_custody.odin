package taskcommand

// The host serializes these transitions. Zero is never a valid ticket.
RUN_CAPACITY :: 2

Custody_Phase :: enum u8 {
	Free,
	Preparing,
	Queued,
	Executing,
	Unresolved,
}

Custody_Slot :: struct {
	ticket: u64,
	phase: Custody_Phase,
}

Run_Custody :: struct {
	slots: [RUN_CAPACITY]Custody_Slot,
	last_ticket: u64,
	closed: bool,
}

Custody_Ticket :: struct {
	slot: int,
	id: u64,
}

custody_reserve :: proc(c: ^Run_Custody) -> (Custody_Ticket, bool) {
	if c.closed || c.last_ticket == max(u64) {return {}, false}
	for &slot, i in c.slots {
		if slot.phase != .Free {continue}
		c.last_ticket += 1
		slot = {c.last_ticket, .Preparing}
		return {i, slot.ticket}, true
	}
	return {}, false
}

custody_matches :: proc(c: ^Run_Custody, t: Custody_Ticket, phase: Custody_Phase) -> bool {
	if t.slot < 0 || t.slot >= len(c.slots) || t.id == 0 {return false}
	return c.slots[t.slot] == Custody_Slot{t.id, phase}
}

custody_can_commit :: proc(c: ^Run_Custody, t: Custody_Ticket) -> bool {
	return !c.closed && custody_matches(c, t, .Preparing)
}

custody_close :: proc(c: ^Run_Custody) {
	c.closed = true
}

Admission_Disposition :: enum u8 { Unknown, Rolled_Back, Committed }

// Called while holding the same admission gate used to linearize close.
custody_finish_admission :: proc(c: ^Run_Custody, t: Custody_Ticket, disposition: Admission_Disposition) -> bool {
	if !custody_matches(c, t, .Preparing) {return false}
	switch disposition {
	case .Unknown:
		c.slots[t.slot].phase = .Unresolved
	case .Rolled_Back:
		c.slots[t.slot] = {}
	case .Committed:
		if !custody_can_commit(c, t) {return false}
		c.slots[t.slot].phase = .Queued
	}
	return true
}

// One consumer, oldest confirmed admission ticket first.
custody_next :: proc(c: ^Run_Custody) -> (next: Custody_Ticket) {
	for slot, i in c.slots {
		if slot.phase == .Executing {return {}}
		if (slot.phase == .Preparing || slot.phase == .Queued) && (next.id == 0 || slot.ticket < next.id) {
			next = {i, slot.ticket}
		}
	}
	if next.id != 0 && c.slots[next.slot].phase != .Queued {return {}}
	return
}

custody_deliver :: proc(c: ^Run_Custody, t: Custody_Ticket) -> bool {
	if t.id == 0 || t != custody_next(c) {return false}
	c.slots[t.slot].phase = .Executing
	return true
}

custody_finish_execution :: proc(c: ^Run_Custody, t: Custody_Ticket, confirmed: bool) -> bool {
	if !custody_matches(c, t, .Executing) {return false}
	if confirmed {
		c.slots[t.slot] = {}
	} else {
		c.slots[t.slot].phase = .Unresolved
	}
	return true
}

Run_Registration :: enum u8 {
	Unknown,
	Queued,
	Delivered,
	Stopped,
	Unresolved,
	Pending_Report,
	Settled,
	Fenced,
	Cancelled,
}

Run_Host_Mode :: enum u8 { Unknown, Foreground, Composed }
Process_Observation :: enum u8 { Indeterminate, Present, Absent }

Orphan_Custody_Facts :: struct {
	registration: Run_Registration,
	mode: Run_Host_Mode,
	process: Process_Observation,
	exact_binding: bool,
	strictly_expired: bool,
	verified_root: bool,
	suspended: bool,
	publication_unknown: bool,
	outcome_present: bool,
	in_process_tree: bool,
	committed_prefix: bool,
}

custody_may_fence :: proc(f: Orphan_Custody_Facts) -> bool {
	if !f.exact_binding || !f.strictly_expired || !f.verified_root ||
	   f.suspended || f.publication_unknown || f.outcome_present {return false}
	if f.registration == .Stopped {return true}
	return f.registration == .Delivered && f.mode == .Foreground &&
		f.process == .Absent && f.in_process_tree && f.committed_prefix
}

Report_Disposition :: enum u8 { Unknown, Pending, Reported }
Report_Action :: enum u8 { Refuse, Publish, Observe }

Report_Facts :: struct {
	disposition: Report_Disposition,
	authenticated, exact_binding, published_matches: bool,
	live: Lease_Facts,
	version, fence: i64,
}

Report_Decision :: struct {
	action: Report_Action,
	version, fence: i64,
}

custody_report :: proc(f: Report_Facts) -> (decision: Report_Decision) {
	decision = {version = f.version, fence = f.fence}
	if !f.authenticated || !f.exact_binding {return}
	if f.disposition == .Reported {
		if f.published_matches {decision.action = .Observe}
		return
	}
	if f.disposition != .Pending || !lease_live(f.live) ||
	   f.version < 0 || f.fence < 0 || f.version >= MAX_COUNTER || f.fence >= MAX_COUNTER {return}
	return {action = .Publish, version = f.version + 1, fence = f.fence + 1}
}

custody_drained :: proc(c: ^Run_Custody) -> bool {
	if !c.closed {return false}
	for slot in c.slots {
		if slot.phase != .Free && slot.phase != .Unresolved {return false}
	}
	return true
}
