package main

// ITF replay of odin/workflowregister/model.qnt through the public decisions.
// Each row decodes its request from `req` and the expected workflow and reply
// from `w` and `reply`. The REGISTER_MUTANT builds must diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import reg "../../../odin/workflowregister"

MUTANT :: #config(REGISTER_MUTANT, "")

// The same constants as the model.
PROPOSED :: 7
BASE :: 1
OTHER_ACTOR_DIGEST :: 9

STATE_VARS := [?]string{"w", "req", "reply", "before"}
W_FIELDS := [?]string{"present", "live", "owned", "claimed", "active", "revision", "digest", "settled"}
REQ_FIELDS := [?]string{"op", "overwrite", "content", "dry", "session", "changeSet", "proposal", "expected", "reason"}
REPLY_FIELDS := [?]string{"outcome", "mutated"}

Op :: enum {Init, Register, Improve, Foreign, Delete, Intervene}

Workflow :: struct {
	present, live, owned, claimed, active: bool,
	revision, digest:                      i64,
	settled:                               bool,
}

Action :: struct {
	op:                                                     Op,
	overwrite, dry, session, change_set, proposal, reason: bool,
	content, expected:                                      i64,
}

Expected :: struct {
	w:       Workflow,
	outcome: string,
	mutated: bool,
}

State :: struct {
	initialized: bool,
	w:           Workflow,
	outcome:     string,
	mutated:     bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	req := q.expect_record(q.field_value(row, "req")) or_return
	q.require_exact_fields(req, REQ_FIELDS[:]) or_return
	op := q.expect_string(q.field_value(req, "op")) or_return
	switch op {
	case "init": act.op = .Init
	case "register": act.op = .Register
	case "improve": act.op = .Improve
	case "foreign": act.op = .Foreign
	case "delete": act.op = .Delete
	case "intervene": act.op = .Intervene
	case: return act, fault("unknown op")
	}
	act.overwrite = q.expect_bool(q.field_value(req, "overwrite")) or_return
	act.dry = q.expect_bool(q.field_value(req, "dry")) or_return
	act.session = q.expect_bool(q.field_value(req, "session")) or_return
	act.change_set = q.expect_bool(q.field_value(req, "changeSet")) or_return
	act.proposal = q.expect_bool(q.field_value(req, "proposal")) or_return
	act.reason = q.expect_bool(q.field_value(req, "reason")) or_return
	act.content = q.expect_int(q.field_value(req, "content"), i64) or_return
	act.expected = q.expect_int(q.field_value(req, "expected"), i64) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	w := q.expect_record(q.field_value(row, "w")) or_return
	q.require_exact_fields(w, W_FIELDS[:]) or_return
	e.w.present = q.expect_bool(q.field_value(w, "present")) or_return
	e.w.live = q.expect_bool(q.field_value(w, "live")) or_return
	e.w.owned = q.expect_bool(q.field_value(w, "owned")) or_return
	e.w.claimed = q.expect_bool(q.field_value(w, "claimed")) or_return
	e.w.active = q.expect_bool(q.field_value(w, "active")) or_return
	e.w.revision = q.expect_int(q.field_value(w, "revision"), i64) or_return
	e.w.digest = q.expect_int(q.field_value(w, "digest"), i64) or_return
	e.w.settled = q.expect_bool(q.field_value(w, "settled")) or_return
	reply := q.expect_record(q.field_value(row, "reply")) or_return
	q.require_exact_fields(reply, REPLY_FIELDS[:]) or_return
	e.outcome = q.expect_string(q.field_value(reply, "outcome")) or_return
	e.mutated = q.expect_bool(q.field_value(reply, "mutated")) or_return
	// Static spellings only are retained past the row.
	for name in OUTCOMES {
		if name == e.outcome {
			e.outcome = name
			return
		}
	}
	return e, fault("unknown outcome")
}

OUTCOMES := [?]string {
	"none", "environment", "create", "overwrite", "duplicate_refused", "ownership_conflict", "deleted_refused",
	"propose", "apply_commit", "replayed_applied", "definition_conflict", "change_set_mismatch",
	"proposal_mismatch", "digest_mismatch", "missing_apply_arguments", "session_evidence_missing",
	"workflow_unavailable",
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = {initialized = true, outcome = "none"}
	return true
}

apply_register :: proc(s: ^State, act: Action) {
	facts := reg.Register_Facts {
		exists = s.w.present, live = s.w.live, user_owned = s.w.owned,
		claimed = s.w.claimed, overwrite = act.overwrite,
	}
	// allow_duplicate_without_overwrite
	if MUTANT == "allow_duplicate_without_overwrite" {facts.overwrite = true}
	decision := reg.decide_register(facts)
	names := [reg.Register_Decision]string {
		.Create = "create", .Overwrite = "overwrite", .Duplicate_Refused = "duplicate_refused",
		.Ownership_Conflict = "ownership_conflict", .Deleted_Refused = "deleted_refused",
	}
	s.outcome = names[decision]
	s.mutated = reg.register_mutates(decision)
	if !s.mutated {return}
	if decision == .Create {s.w.present, s.w.live, s.w.owned, s.w.active = true, true, true, true}
	s.w.revision += 1
	s.w.digest = act.content
}

apply_improve :: proc(s: ^State, act: Action) {
	session := act.session
	if MUTANT == "skip_session_evidence_check" {session = true}
	pinned := act.expected == PROPOSED
	facts := reg.Self_Improve_Facts {
		mode = .Dry_Run if act.dry else .Apply,
		session_confirmed = session,
		session_succeeded = session,
		evidence_matches = session,
		workflow_available = s.w.present && s.w.live && s.w.owned && s.w.active,
		proposal_matches = act.proposal,
		change_set_present = true,
		expected_present = act.expected != 0,
		reason_present = act.reason,
		change_set_matches = act.change_set,
		expected_matches = pinned || MUTANT == "skip_digest_pin_check",
		prior_settled = s.w.settled && pinned,
		base_revision_matches = s.w.revision == BASE,
	}
	decision := reg.decide_self_improve(facts)
	names := [reg.Self_Improve_Decision]string {
		.Propose = "propose", .Apply_Commit = "apply_commit", .Replayed_Applied = "replayed_applied",
		.Definition_Conflict = "definition_conflict", .Change_Set_Mismatch = "change_set_mismatch",
		.Proposal_Mismatch = "proposal_mismatch", .Digest_Mismatch = "digest_mismatch",
		.Missing_Apply_Arguments = "missing_apply_arguments",
		.Session_Evidence_Missing = "session_evidence_missing", .Workflow_Unavailable = "workflow_unavailable",
	}
	s.outcome = names[decision]
	s.mutated = reg.self_improve_mutates(decision)
	if MUTANT == "mutate_on_dry_run" && decision == .Propose {s.w.revision += 1}
	if !s.mutated {return}
	s.w.revision += 1
	s.w.digest = act.expected
	s.w.settled = true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	switch act.op {
	case .Init:
		return false
	case .Register:
		apply_register(s, act)
		return true
	case .Improve:
		apply_improve(s, act)
		return true
	case .Foreign:
		s.w.owned = false
	case .Delete:
		s.w.live = false
	case .Intervene:
		s.w.revision += 1
		s.w.digest = OTHER_ACTOR_DIGEST
	}
	s.outcome, s.mutated = "environment", false
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "mutated", e.mutated, s.mutated) && ok
	ok = q.check_field(diffs, "revision", e.w.revision, s.w.revision) && ok
	ok = q.check_field(diffs, "digest", e.w.digest, s.w.digest) && ok
	ok = q.check_field(diffs, "workflow", e.w, s.w) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	names := [Op]string {
		.Init = "init", .Register = "register", .Improve = "improve", .Foreign = "foreign",
		.Delete = "delete", .Intervene = "intervene",
	}
	return names[a.op]
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "workflowregister",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
