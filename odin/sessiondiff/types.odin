package sessiondiff

// Pure comparison of two confirmed durable run projections. This package
// consumes runstate values only. It has no filesystem, host, CLI, provider or
// UI imports. The Darwin reader in odin/runhost feeds validated records to the
// fold and publishes only what the confirmation decision accepts.

import fr "../flowrun"
import rs "../runstate"

MAX_ROWS :: fr.MAX_BUDGET

// A worker wave child reserves serial 1 as an unissued wave context.
MAX_BASE_USED :: 1

State :: enum u8 {Absent, Reserved, Dispatched, Success, Failure, Unlaunched, Uncertain}

// One issued ticket. Coordinates are numeric. The occurrence number counts
// earlier tickets of the same step, wave and item in issuance order.
Row :: struct {
	step, wave, item, occurrence: u32,
	state:     State,
	failure:   rs.Cause,
	attempt:   u64,
	issuances: u32,
	output:    rs.Ref,
}

// Policy inputs without boot identity or start time. Kind is the binding
// version (1, 2, 3 or 4 for a derived child) and the fingerprint is the grant or manifest commitment.
Policy :: struct {
	kind:        u8,
	fingerprint: [32]u8,
	limit:       u32,
	deadline_ms: u64,
	stall_ms:    u64,
	// Version two (pause-uncertain) durable contract. Compared as policy.
	v2:          bool,
}

// A key with run identity removed and the ticket mapped to its row alignment.
Coord :: struct {
	present: bool,
	step, wave, item, occurrence: u32,
	attempt: u64,
}

Terminal_View :: struct {
	cause:           rs.Cause,
	used:            u32,
	highest_attempt: u64,
	decisive:        Coord,
	uncertain:       [fr.MAX_CONCURRENCY]Coord,
	uncertain_count: u32,
	sink:            rs.Ref,
}

// Everything equality may depend on, plus labeled context (id and revision).
// Rows are kept in issuance order and `order` lists them by sorted key.
Projection :: struct {
	run_id, revision: u64,
	base_used:        u32,
	definition:       [32]u8,
	policy:           Policy,
	terminal:         Terminal_View,
	row_count:        u32,
	rows:             [MAX_ROWS]Row,
	order:            [MAX_ROWS]u16,
}

Entry_Kind :: enum u8 {Added, Removed, Changed, Left_Row, Right_Row}

// Redacted row delta. Left_Row and Right_Row appear only for incompatible
// definitions, where no correspondence between sides is inferred.
Entry :: struct {
	kind: Entry_Kind,
	step, wave, item, occurrence: u32,
	left, right:                  State,
	left_failure, right_failure:  rs.Cause,
	left_attempt, right_attempt:  u64,
	left_issuances, right_issuances: u32,
	result_changed: bool,
}

Side :: struct {
	run_id, revision: u64,
	cause:            rs.Cause,
	rows:             u32,
}

Report :: struct {
	left, right:        Side,
	compatible, equal:  bool,
	definition_changed: bool,
	policy_changed:     bool,
	terminal_changed:   bool,
	added, removed, changed, unchanged: u32,
	entries:            []Entry,
}

state_name :: proc "contextless" (s: State) -> string {
	switch s {
	case .Absent: return "absent"
	case .Reserved: return "reserved"
	case .Dispatched: return "dispatched"
	case .Success: return "success"
	case .Failure: return "failure"
	case .Unlaunched: return "unlaunched"
	case .Uncertain: return "uncertain"
	}
	return "absent"
}

kind_name :: proc "contextless" (k: Entry_Kind) -> string {
	switch k {
	case .Added: return "added"
	case .Removed: return "removed"
	case .Changed: return "changed"
	case .Left_Row: return "left"
	case .Right_Row: return "right"
	}
	return "changed"
}
