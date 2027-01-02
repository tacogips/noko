// Pure bounded decisions of the local loop baseline and gate regression
// commands (docs/migration/noko-loop-baseline.md). Value types only. No IO,
// no native handle, no host import. The Lean proof and the Quint model beside
// this package state the same rules. The gate applies its mutants to private
// copies of this file, so keep the marked lines exact.
package loopbaseline

import "core:unicode/utf8"
import lv "../loopviews"

MAX_GRANTS :: lv.MAX_RUNS
MAX_GATES :: lv.MAX_GATES
MAX_NOTE :: 4096
MAX_REVISION :: 4096
MAX_GENERATION :: u64(max(i64))

Reason :: enum u8 {
	None,
	Invalid_Input,
	No_Baseline,
	No_Gates,
	Exists,
	Stale_State,
	Stale_Grant,
	Stale_Evidence,
	Contract_Mismatch,
	Not_Confirmed,
	Generation_Exhausted,
	No_Match,
	Grant_Missing,
	Grant_Unused,
	No_Candidate,
	Ambiguous,
}

// The committed facts of one run that a baseline pins, in closure order.
Evidence :: struct {
	id, revision: u64,
	contract:     lv.Contract,
	gates:        [MAX_GATES]lv.Gate_Row,
	n_gates:      int,
}

Note :: struct {
	present: bool,
	n:       int,
	bytes:   [MAX_NOTE]u8,
}

// The baseline of one definition. The generation survives clear.
Row :: struct {
	present:    bool,
	generation: u64,
	evidence:   Evidence,
	note:       Note,
}

Op :: enum u8 {Set, Clear}

Comparison :: struct {
	compared:  int,
	regressed: bool,
}

evidence_valid :: proc(e: ^Evidence) -> bool {
	if e == nil || e.id == 0 || e.revision < 1 || e.revision > MAX_REVISION { return false }
	if e.n_gates < 0 || e.n_gates > MAX_GATES { return false }
	for gate in e.gates[:e.n_gates] {
		if u8(gate.decision) > u8(lv.Decision.Accepted) || gate.execution == 0 { return false }
	}
	return true
}

// A false answer leaves the whole value zero.
evidence_from :: proc(out: ^Evidence, s: ^lv.Session) -> bool {
	if out == nil { return false }
	out^ = {}
	if s == nil || s.n_gates < 0 || s.n_gates > MAX_GATES { return false }
	out.id, out.revision, out.contract, out.n_gates = s.id, s.revision, s.contract, s.n_gates
	copy(out.gates[:s.n_gates], s.gates[:s.n_gates])
	if !evidence_valid(out) {
		out^ = {}
		return false
	}
	return true
}

note_set :: proc(note: ^Note, text: string) -> bool {
	if note == nil { return false }
	note^ = {}
	if len(text) > MAX_NOTE || !utf8.valid_string(text) { return false }
	for i in 0 ..< len(text) {
		if text[i] == 0 { return false }
	}
	note.present = true
	note.n = copy(note.bytes[:], text)
	return true
}

note_text :: proc(note: ^Note) -> string {
	if note == nil || !note.present || note.n < 0 || note.n > MAX_NOTE { return "" }
	return string(note.bytes[:note.n])
}

// A stored baseline is still what its live granted run says.
evidence_current :: proc(stored, live: ^Evidence) -> Reason {
	if !evidence_valid(stored) || !evidence_valid(live) { return .Invalid_Input }
	if stored.id != live.id || stored.revision != live.revision { return .Stale_Grant } // stale
	if stored.contract != live.contract { return .Contract_Mismatch } // contract
	if stored.n_gates != live.n_gates { return .Stale_Evidence }
	for gate, i in stored.gates[:stored.n_gates] {
		if gate != live.gates[i] { return .Stale_Evidence }
	}
	return .None
}

// Decide one write against the row the caller read at expected generation.
// live is the granted projection of the stored session and is required when a
// row exists. proposed is required for Set. next is zero unless the reason is
// None. changed is false for the idempotent clear of an absent row.
plan_write :: proc(
	op: Op, force: bool, expected: u64, row: ^Row, live, proposed: ^Evidence, note: ^Note, next: ^Row,
) -> (changed: bool, reason: Reason) {
	if row == nil || next == nil { return false, .Invalid_Input }
	next^ = {}
	if row.generation > MAX_GENERATION { return false, .Invalid_Input }
	if expected != row.generation { return false, .Stale_State } // generation
	if op == .Set {
		if !evidence_valid(proposed) || note == nil { return false, .Invalid_Input }
		if proposed.n_gates == 0 { return false, .No_Gates }
		if row.present && !force { return false, .Exists } // force
	}
	if row.present {
		if live == nil { return false, .Grant_Missing }
		if current := evidence_current(&row.evidence, live); current != .None { return false, current }
	}
	if op == .Clear && !row.present {
		next^ = row^
		return false, .None
	}
	if row.generation >= MAX_GENERATION { return false, .Generation_Exhausted }
	next.generation = row.generation + 1
	if op == .Set {
		next.present = true
		next.evidence = proposed^
		next.note = note^
	}
	return true, .None
}

// The last gate before a staged change may commit. changed_rows is the count
// the storage reported and confirmed is the final evidence and ownership fence.
commit_gate :: proc(changed_rows: int, confirmed: bool) -> Reason {
	if changed_rows != 1 { return .Stale_State }
	if !confirmed { return .Not_Confirmed } // publish
	return .None
}

// Favorable local decisions rank 0 and a rejected review ranks 3. No severity
// count, skipped or needs-work decision exists in the local evidence.
rank :: proc "contextless" (decision: lv.Decision) -> (u8, bool) {
	switch decision {
	case .Passed, .Accepted: return 0, true
	case .Rejected: return 3, true
	}
	return 0, false
}

// Compare every matched candidate gate with the last baseline occurrence of
// its step. A later improvement never cancels an earlier regression. out is
// zero unless the reason is None.
compare :: proc(baseline, candidate: ^Evidence, out: ^Comparison) -> Reason {
	if out == nil { return .Invalid_Input }
	out^ = {}
	if !evidence_valid(baseline) || !evidence_valid(candidate) { return .Invalid_Input }
	if baseline.contract != candidate.contract { return .Contract_Mismatch } // compare-contract
	result: Comparison
	for gate in candidate.gates[:candidate.n_gates] {
		previous: lv.Gate_Row
		found := false
		#reverse for old in baseline.gates[:baseline.n_gates] { // last
			if old.step == gate.step {
				previous, found = old, true
				break
			}
		}
		if !found { continue }
		before, before_ok := rank(previous.decision)
		after, after_ok := rank(gate.decision)
		if !before_ok || !after_ok { return .Invalid_Input }
		result.compared += 1
		if after > before { result.regressed = true } // order
	}
	if result.compared == 0 { return .No_Match } // zero
	out^ = result
	return .None
}

// The whole regression decision over the stored row. live is the granted
// projection of the stored session and candidate that of the selected grant.
// out is zero unless the reason is None.
regress :: proc(row: ^Row, granted: []u64, live, candidate: ^Evidence, out: ^Comparison) -> Reason {
	if row == nil || out == nil { return .Invalid_Input }
	out^ = {}
	stored := row.evidence.id if row.present else 0
	selected, selection := select_candidate(granted, stored)
	if selection != .None && selection != .No_Candidate { return selection }
	if live == nil { return .Grant_Missing }
	if current := evidence_current(&row.evidence, live); current != .None { return current }
	if selection == .No_Candidate { return .No_Candidate }
	if candidate == nil || candidate.id != selected { return .Grant_Missing }
	if !evidence_valid(candidate) { return .Invalid_Input }
	if candidate.n_gates == 0 { return .No_Candidate }
	return compare(&row.evidence, candidate, out)
}

// Exit status of a regression answer. Only missing baseline or candidate
// evidence is 4 and only a confirmed regression is 3.
regress_exit :: proc "contextless" (reason: Reason, regressed: bool) -> int {
	#partial switch reason {
	case .None: return 3 if regressed else 0
	case .No_Baseline, .No_Candidate: return 4
	}
	return 1
}

// The exact authority of one command. granted lists the launch grant IDs.
// stored is the session of the present row and requested the named session,
// with 0 meaning none. Every demanded run needs one grant and every grant one
// demand.
demand_exact :: proc(granted: []u64, stored, requested: u64) -> Reason {
	if len(granted) > MAX_GRANTS { return .Invalid_Input }
	have_stored, have_requested := stored == 0, requested == 0
	for id, i in granted {
		if id == 0 { return .Invalid_Input }
		for prior in granted[:i] {
			if prior == id { return .Invalid_Input }
		}
		if id != stored && id != requested { return .Grant_Unused }
		if id == stored { have_stored = true }
		if id == requested { have_requested = true }
	}
	if !have_stored || !have_requested { return .Grant_Missing }
	return .None
}

// A regression comparison names its candidate as the one grant besides the
// stored baseline session. Chronology is never inferred from any number.
select_candidate :: proc(granted: []u64, stored: u64) -> (candidate: u64, reason: Reason) {
	if len(granted) > MAX_GRANTS { return 0, .Invalid_Input }
	if stored == 0 { return 0, .Grant_Unused if len(granted) > 0 else .No_Baseline }
	others, have_stored := 0, false
	for id in granted {
		if id == stored {
			have_stored = true
			continue
		}
		others += 1
		candidate = id
	}
	if !have_stored { return 0, .Grant_Missing }
	if others == 0 { return 0, .No_Candidate }
	if others > 1 { return 0, .Ambiguous }
	return candidate, .None
}
