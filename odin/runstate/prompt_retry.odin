package runstate

// One explicit prompt repair of a monitored run (RC3). Pure decisions only.
// The state is derived from the journal by prepare and rebuild.
//
// History of the single parked ticket:
//   Reserve < Dispatch < Prompt_Reject < Prompt_Retry < Dispatch < Complete
//
// Runstate does not know why the attempt was rejected. Before it commits
// Prompt_Reject the caller must hold the rejection evidence: the turn is a
// definitive local overflow or provider refusal, any worker is joined and no
// effect is unknown. Before Prompt_Retry it must hold the admission decision
// for the replacement, including fresh authority and the monitored charge.
// Neither record grants a launch right. Only an acknowledged Dispatch does.

import fc "../flowcore"

// Revisions a retry reservation needs: its own record, the successor Dispatch
// and the successor settlement.
PROMPT_SETTLE_REVISIONS :: 3

Prompt_Phase :: enum u8 {None, Parked, Retried}

// Both keys stay visible for the life of the run. parent is the fenced key of
// the rejected attempt. successor is zero until the one reservation.
Prompt_State :: struct {
	phase: Prompt_Phase,
	parent, successor: Key,
	parked_revision, retried_revision: u64,
}

prompt_view :: proc(s: ^Workspace) -> (p: Prompt_State, ok: bool) {
	if s == nil || s.revision == 0 || s.prompt.phase == .None {return {}, false}
	return s.prompt, true
}

// Only the sole dispatched root agent of a run parks, and only once. A
// successor that is rejected again settles through Complete.
@(private)
prompt_check :: proc(s: ^Workspace, plan: ^fc.Plan, op: Operation, key: Key) -> (index: int, status: Status) {
	want := Active_Phase.Dispatched if op == .Prompt_Reject else Active_Phase.Rejected
	i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], key, want)
	if !ok {return 0, .Stale}
	if op == .Prompt_Reject {
		if s.prompt.phase != .None || s.active_n != 1 || key.ticket.wave != 0 ||
		   fc.plan_node_kind(plan, key.ticket.step) != .Agent {return 0, .Stale}
	} else if s.prompt.phase != .Parked || s.prompt.parent != key {
		return 0, .Stale
	}
	return i, .Prepared
}

// A parked ticket never rotates, and a spent reservation stays blocked: a
// takeover must not mint another attempt for it.
@(private)
prompt_blocks_recover :: proc(s: ^Workspace) -> bool {
	switch s.prompt.phase {
	case .None: return false
	case .Parked: return s.active_n != 0
	case .Retried:
		for entry in s.active[:s.active_n] {
			if entry.key == s.prompt.successor {return entry.phase == .Reserved}
		}
	}
	return false
}

@(private)
prompt_park :: proc(s: ^Workspace, i: int, revision: u64) {
	entry := &s.active[i]
	entry.phase = .Rejected
	s.prompt = {phase = .Parked, parent = entry.key, parked_revision = revision}
}

// Same logical ticket and single scheduler claim, next attempt. False when a
// bound leaves no room to launch and settle the successor.
@(private)
prompt_reserve :: proc(s: ^Workspace, r: ^Record, i: int) -> bool {
	old := s.active[i].key
	high := s.highest_attempt + 1
	if high > u64(s.header.limit) + MAX_REPLACEMENTS ||
	   r.revision + PROMPT_SETTLE_REVISIONS - 1 > MAX_REVISION {return false}
	key := Key{old.identity, old.ticket, high}
	s.highest_attempt = high
	s.active[i] = {key = key, reservation_revision = r.revision}
	s.prompt.phase = .Retried
	s.prompt.successor = key
	s.prompt.retried_revision = r.revision
	r.issued[0] = key
	r.issued_count = 1
	return true
}
