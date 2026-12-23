package noderun

// The two production decisions. Model: odin/noderun/model.qnt. Proof:
// odin/noderun/proofs/NodeRun.lean.

// Facts measured under the live store owner immediately before the create.
Facts :: struct {
	selection_supported: bool,
	bytes_unchanged:     bool,
	root_unchanged:      bool,
	no_grant:            bool,
	owner_live:          bool,
	run_absent:          bool,
	host_absent:         bool,
	cancelled:           bool,
}

// Zero value is an unspent permission of one invocation.
Gate :: struct {
	spent:   bool,
	creates: u32,
}

// Permission is spent before the attempt. A refusal never restores it.
admit_create :: proc "contextless" (g: ^Gate, f: Facts) -> bool {
	if g == nil || g.spent {
		return false
	}
	g.spent = true
	if !(f.selection_supported && f.bytes_unchanged && f.root_unchanged && f.no_grant &&
		   f.owner_live && f.run_absent && f.host_absent && !f.cancelled) {
		return false
	}
	g.creates += 1
	return true
}

Cause :: enum u8 {None, Succeeded, Failed, Cancelled}

// What the reload of the saved session showed.
Evidence :: struct {
	confirmed:       bool,
	same_run:        bool,
	same_definition: bool,
	same_revision:   bool,
	same_terminal:   bool,
	cause:           Cause,
	output_verified: bool,
}

Outcome :: enum u8 {Unconfirmed, Completed, Failed, Cancelled}

// Only a confirmed matching terminal is publishable. Success also needs the
// verified output of the selected sink. Other terminals publish null.
project :: proc "contextless" (e: Evidence) -> (outcome: Outcome, has_output: bool) {
	if !(e.confirmed && e.same_run && e.same_definition && e.same_revision && e.same_terminal) {
		return .Unconfirmed, false
	}
	switch e.cause {
	case .Succeeded:
		if e.output_verified {
			return .Completed, true
		}
	case .Failed:
		return .Failed, false
	case .Cancelled:
		return .Cancelled, false
	case .None:
	}
	return .Unconfirmed, false
}
