package main

// ITF replay of tests/session_commands/session_commands.qnt. Every step drives
// the public sessioncli decision from the decoded facts and the replayed world.
//
// -define:SESSION_COMMANDS_MUTANT=retirement ignores retired messages and
// =stale_revision skips the revision fence. The replay must reject retiredTest
// and staleRevisionTest under them.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sc "../../../odin/sessioncli"

MUTANT :: #config(SESSION_COMMANDS_MUTANT, "")

STATE_VARS := [?]string{"inp", "reply", "world"}
FACT_FIELDS := [?]string{"op", "verb", "found", "status", "owner", "retirement", "locked", "message", "cancel", "ack",
	"expected", "workflow", "claimed", "workOwned", "fanoutChild", "unknown", "ackMatch", "msg", "supported", "target", "preserve"}
WORLD_FIELDS := [?]string{"rev", "prevRev", "pending", "deliveries", "children"}

VERBS := [?]string{"cont", "progress", "rerun", "resume", "stepRuns"}
OWNERS := [?]string{"unrecorded", "local", "other"}
RETIREMENTS := [?]string{"live", "session", "messages"}
MESSAGES := [?]string{"absent", "empty", "nonempty"}
// In sc.Decision order. "" is the initial state.
REPLIES := [?]string{"unavailable", "progress", "stepRuns", "completed", "cancelled", "undelivered", "missing", "retired", "messagesRetired", "locked", "exclusive",
	"cancelRun", "resumeRun", "appendMessage", "dedupMessage", "rerunRun", "notInterrupted", "staleRevision", "ackRefused", "pending", "unsupported", "notSettled", "unknownStep", ""}

World :: struct {
	rev, prev_rev, pending, deliveries, children: i64,
}

Step :: struct {
	initial:       bool,
	facts:         sc.Facts,
	expected, msg: i64,
}

State :: struct {
	reply: int,
	world: World,
}

Expected :: struct {
	reply: int,
	world: World,
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

code_of :: proc(table: []string, text: string) -> int {
	for entry, i in table {
		if entry == text {
			return i
		}
	}
	return -1
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_code :: proc(r: q.Record, name: string, table: []string) -> (code: int, err: q.Decode_Error) {
	text := get_str(r, name) or_return
	code = code_of(table, text)
	if code < 0 {
		return 0, fault("unknown name")
	}
	return code, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (step: Step, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	rec, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return step, q.in_field(e, "inp")
	}
	q.require_exact_fields(rec, FACT_FIELDS[:]) or_return
	op := get_str(rec, "op") or_return
	if op != "init" && op != "reply" {
		return step, fault("unknown operation")
	}
	step.initial = op == "init"
	step.facts.action = sc.Action(get_code(rec, "verb", VERBS[:]) or_return)
	status, known := sc.status_of(get_str(rec, "status") or_return)
	if !known {
		return step, fault("unknown status")
	}
	step.facts.status = status
	step.facts.owner = sc.Owner(get_code(rec, "owner", OWNERS[:]) or_return)
	step.facts.retirement = sc.Retirement(get_code(rec, "retirement", RETIREMENTS[:]) or_return)
	step.facts.input = sc.Input(get_code(rec, "message", MESSAGES[:]) or_return)
	step.facts.found = get_bool(rec, "found") or_return
	step.facts.locked = get_bool(rec, "locked") or_return
	step.facts.cancel_interrupted = get_bool(rec, "cancel") or_return
	step.facts.acknowledged = get_bool(rec, "ack") or_return
	step.facts.has_workflow = get_bool(rec, "workflow") or_return
	step.facts.is_claimed = get_bool(rec, "claimed") or_return
	step.facts.is_work_owned = get_bool(rec, "workOwned") or_return
	step.facts.is_fanout_child = get_bool(rec, "fanoutChild") or_return
	step.facts.has_interrupted_unknown = get_bool(rec, "unknown") or_return
	step.facts.ack_matches = get_bool(rec, "ackMatch") or_return
	step.facts.continuation_supported = get_bool(rec, "supported") or_return
	step.facts.target_step_valid = get_bool(rec, "target") or_return
	_ = get_bool(rec, "preserve") or_return
	step.expected = get_int(rec, "expected") or_return
	step.msg = get_int(rec, "msg") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.reply = get_code(row, "reply", REPLIES[:]) or_return
	rec, fault_in := q.expect_record(q.field_value(row, "world"))
	if fault_in != nil {
		return e, q.in_field(fault_in, "world")
	}
	q.require_exact_fields(rec, WORLD_FIELDS[:]) or_return
	e.world.rev = get_int(rec, "rev") or_return
	e.world.prev_rev = get_int(rec, "prevRev") or_return
	e.world.pending = get_int(rec, "pending") or_return
	e.world.deliveries = get_int(rec, "deliveries") or_return
	e.world.children = get_int(rec, "children") or_return
	return
}

apply_init :: proc(s: ^State, step: Step) -> bool {
	if !step.initial {
		return false
	}
	s.reply = code_of(REPLIES[:], "")
	s.world = {rev = 1, prev_rev = 1}
	return true
}

apply_step :: proc(s: ^State, step: Step) -> bool {
	if step.initial {
		return false
	}
	facts := step.facts
	when MUTANT == "retirement" {
		facts.retirement = .Live
	}
	facts.revision_match = step.expected == s.world.rev
	when MUTANT == "stale_revision" {
		facts.revision_match = true
	}
	facts.same_continuation_present = s.world.pending == step.msg
	facts.has_pending_conflict = s.world.pending != 0 && s.world.pending != step.msg
	decision := sc.decide(facts)
	s.reply = int(decision)
	s.world.prev_rev = s.world.rev
	#partial switch decision {
	case .Cancel_Interrupted, .Resume_Session, .Continue_Deduplicated:
		s.world.rev += 1
	case .Continue_Append:
		s.world.rev += 1
		s.world.pending = step.msg
		s.world.deliveries += 1
	case .Rerun_Session:
		s.world.children += 1
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "reply", e.reply, s.reply)
	return q.check_field(diffs, "world", true, e.world == s.world) && ok
}

action_name :: proc(step: Step) -> string {
	return "init" if step.initial else "reply"
}

main :: proc() {
	driver := q.Driver(State, Expected, Step) {
		name            = "sessioncommands",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
