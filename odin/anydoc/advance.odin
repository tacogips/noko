package anydoc

// Ordered batch state machine. Replayed from Quint (model.qnt) against this exact code.
//
// Idle   waiting for the next poll. Cancellation is sampled only here: before the first
//        item and between items.
// Busy   an admitted item is in flight; it always finishes synchronously and commits once.
// Done, Stopped, Cancelled are terminal and absorb every event.
Phase :: enum u8 {
	Idle,
	Busy,
	Done,
	Stopped,
	Cancelled,
}

Event_Kind :: enum u8 {
	Poll, // `cancel` carries the probe result
	Commit_Ok,
	Commit_Failed,
}

Event :: struct {
	kind:   Event_Kind,
	cancel: bool,
}

Effect :: enum u8 {
	None, // event ignored, state unchanged
	Start_Item, // read and convert item index `completed`
	Committed, // the item was recorded in order
	Finished, // terminal reached
}

State :: struct {
	phase:     Phase,
	policy:    Policy,
	total:     u32,
	completed: u32, // committed prefix length
	succeeded: u32,
	failed:    u32,
}

state_init :: proc(policy: Policy, total: u32) -> State {
	return State{policy = policy, total = total}
}

terminal :: proc(p: Phase) -> bool {
	return p == .Done || p == .Stopped || p == .Cancelled
}

// Completion beats a later cancel, and a failure under Stop beats everything after it.
advance :: proc(s: State, e: Event) -> (State, Effect) {
	n := s
	switch s.phase {
	case .Done, .Stopped, .Cancelled:
		return s, .None
	case .Idle:
		if e.kind != .Poll {return s, .None}
		if MUTANT == "cancel_beats_done" && e.cancel {
			n.phase = .Cancelled
			return n, .Finished
		}
		if s.completed >= s.total {
			n.phase = .Done
			return n, .Finished
		}
		if e.cancel && MUTANT != "ignore_cancel" {
			n.phase = .Cancelled
			return n, .Finished
		}
		n.phase = .Busy
		return n, .Start_Item
	case .Busy:
		switch e.kind {
		case .Poll:
			return s, .None
		case .Commit_Ok:
			n.completed += 1
			n.succeeded += 1
		case .Commit_Failed:
			n.completed += 1
			n.failed += 1
			if s.policy == .Stop && MUTANT != "no_stop" {
				n.phase = .Stopped
				return n, .Finished
			}
		}
		if n.completed >= n.total {
			n.phase = .Done
			return n, .Finished
		}
		n.phase = .Idle
		return n, .Committed
	}
	return s, .None
}

phase_reason :: proc(p: Phase) -> Reason {
	switch p {
	case .Done:
		return .Complete
	case .Stopped:
		return .Stopped
	case .Cancelled:
		return .Cancelled
	case .Idle, .Busy:
		return .None
	}
	return .None
}
