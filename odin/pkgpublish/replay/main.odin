// Replays Quint traces of odin/pkgpublish/model.qnt through the production
// decide_commit. PUBLISH_MUTANT builds drop one observed fact, which the clean
// traces must reject.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import publish ".."

MUTANT :: #config(PUBLISH_MUTANT, "")

Action :: struct {
	op:                                                   string,
	create_pr, pr_base, dry_run, confirmed, valid_branch: bool,
	source_valid, id_match, valid_registry, has_path:     bool,
}

Expected :: struct {
	source, captured, writes:         int,
	staged, flushed, dirty, occupied: bool,
	outcome:                          string,
}

Replay_State :: struct {
	source, captured, writes:         int,
	staged, flushed, dirty, occupied: bool,
	outcome:                          string,
	started:                          bool,
}

steps, runs: int

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "res"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "createPr", "prBase", "dryRun", "confirmed", "validBranch", "sourceValid", "idMatch", "validRegistry", "hasPath"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.create_pr = q.expect_bool(q.field_value(r, "createPr")) or_return
	v.pr_base = q.expect_bool(q.field_value(r, "prBase")) or_return
	v.dry_run = q.expect_bool(q.field_value(r, "dryRun")) or_return
	v.confirmed = q.expect_bool(q.field_value(r, "confirmed")) or_return
	v.valid_branch = q.expect_bool(q.field_value(r, "validBranch")) or_return
	v.source_valid = q.expect_bool(q.field_value(r, "sourceValid")) or_return
	v.id_match = q.expect_bool(q.field_value(r, "idMatch")) or_return
	v.valid_registry = q.expect_bool(q.field_value(r, "validRegistry")) or_return
	v.has_path = q.expect_bool(q.field_value(r, "hasPath")) or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"source", "captured", "staged", "flushed", "dirty", "occupied", "writes"}) or_return
	e.source = q.expect_int(q.field_value(r, "source"), int) or_return
	e.captured = q.expect_int(q.field_value(r, "captured"), int) or_return
	e.writes = q.expect_int(q.field_value(r, "writes"), int) or_return
	e.staged = q.expect_bool(q.field_value(r, "staged")) or_return
	e.flushed = q.expect_bool(q.field_value(r, "flushed")) or_return
	e.dirty = q.expect_bool(q.field_value(r, "dirty")) or_return
	e.occupied = q.expect_bool(q.field_value(r, "occupied")) or_return
	result := q.expect_record(q.field_value(row, "res")) or_return
	e.outcome = q.expect_string(q.field_value(result, "outcome")) or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init_state" {return false}
	runs += 1
	s^ = {source = 1, outcome = "None", started = true}
	return true
}

decide :: proc(s: ^Replay_State, a: Action) -> publish.Decision {
	options := publish.Options{create_pr = a.create_pr, dry_run = a.dry_run, yes = a.confirmed, has_pr_base = a.pr_base}
	attempt := publish.pending_attempt(options)
	attempt.valid_branch = a.valid_branch
	attempt.source_valid = a.source_valid
	attempt.package_id_match = a.id_match
	attempt.valid_registry_id = a.valid_registry
	attempt.has_local_path = a.has_path
	attempt.captured_digest = fmt.tprintf("generation-%d", s.captured)
	attempt.current_digest = fmt.tprintf("generation-%d", s.source)
	attempt.dirty_checkout = s.dirty
	attempt.destination_exists = s.occupied
	attempt.staged = s.staged
	attempt.flushed = s.flushed
	when MUTANT == "dirty" {attempt.dirty_checkout = false}
	when MUTANT == "stale" {attempt.current_digest = attempt.captured_digest}
	return publish.decide_commit(attempt)
}

outcome_name :: proc(d: publish.Decision) -> string {
	switch d {
	case .Pr_Base_Without_Create_Pr: return "Pr_Base_Without_Create_Pr"
	case .Live_Pr_Deferred: return "Live_Pr_Deferred"
	case .Unconfirmed: return "Unconfirmed"
	case .Invalid_Branch: return "Invalid_Branch"
	case .Invalid_Source: return "Invalid_Source"
	case .Package_Id_Mismatch: return "Package_Id_Mismatch"
	case .Invalid_Registry: return "Invalid_Registry"
	case .No_Local_Path: return "No_Local_Path"
	case .Dry_Run: return "Dry_Run"
	case .Dirty_Checkout: return "Dirty_Checkout"
	case .Destination_Exists: return "Destination_Exists"
	case .Stale_Source: return "Stale_Source"
	case .Not_Staged: return "Not_Staged"
	case .Not_Flushed: return "Not_Flushed"
	case .Commit: return "Commit"
	}
	return "Other"
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.outcome = "None"
	switch a.op {
	case "capture":
		s.captured, s.staged, s.flushed = s.source, false, false
	case "stage": s.staged = true
	case "flush": s.flushed = true
	case "mutate_source": s.source += 1
	case "dirty_repo": s.dirty = true
	case "clean_repo": s.dirty = false
	case "occupy_dest": s.occupied = true
	case "publish":
		d := decide(s, a)
		s.outcome = outcome_name(d)
		if d == .Commit {
			s.occupied = true
			s.writes += 1
		}
		s.captured, s.staged, s.flushed = 0, false, false
	case: return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "source", e.source, s.source) && ok
	ok = q.check_field(diffs, "captured", e.captured, s.captured) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "staged", e.staged, s.staged) && ok
	ok = q.check_field(diffs, "flushed", e.flushed, s.flushed) && ok
	ok = q.check_field(diffs, "dirty", e.dirty, s.dirty) && ok
	ok = q.check_field(diffs, "occupied", e.occupied, s.occupied) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "pkgpublish", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {
		fmt.eprintln("no replayed steps")
		os.exit(1)
	}
}
