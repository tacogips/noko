// Replays Quint traces of odin/pkgstore/model.qnt through the public pkgstore
// decisions. Only action inputs drive it. PKGSTORE_MUTANT=stale_pin or
// unsynced_run compiles a broken decision that the clean traces must reject.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import store "../../pkgstore"
import q "../../../vendor/raven/quint-odin"

Action :: struct {
	op:                                                  string,
	overwrite, dry_run, deps, dependents, pin, rows: bool,
	fault:                                           string,
}

Expected :: struct {
	lock_valid, pending, installed:                                bool,
	lock_digest, synced, generation, writes:                       int,
	outcome, reason:                                               string,
	prior_generation, prior_digest, prior_synced, prior_writes:    int,
}

Replay_State :: struct {
	using seen: Expected,
	started:    bool,
}

steps, runs: int

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "res"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "overwrite", "dryRun", "deps", "dependents", "pin", "rows", "fault"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.overwrite = flag(r, "overwrite") or_return
	v.dry_run = flag(r, "dryRun") or_return
	v.deps = flag(r, "deps") or_return
	v.dependents = flag(r, "dependents") or_return
	v.pin = flag(r, "pin") or_return
	v.rows = flag(r, "rows") or_return
	v.fault = q.expect_string(q.field_value(r, "fault")) or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"lockValid", "pending", "installed", "lockDigest", "synced", "generation", "writes"}) or_return
	e.lock_valid = flag(r, "lockValid") or_return
	e.pending = flag(r, "pending") or_return
	e.installed = flag(r, "installed") or_return
	e.lock_digest = num(r, "lockDigest") or_return
	e.synced = num(r, "synced") or_return
	e.generation = num(r, "generation") or_return
	e.writes = num(r, "writes") or_return
	out := q.expect_record(q.field_value(row, "res")) or_return
	q.require_exact_fields(out, {"outcome", "reason", "priorGeneration", "priorDigest", "priorSynced", "priorWrites"}) or_return
	e.outcome = q.expect_string(q.field_value(out, "outcome")) or_return
	e.reason = q.expect_string(q.field_value(out, "reason")) or_return
	e.prior_generation = num(out, "priorGeneration") or_return
	e.prior_digest = num(out, "priorDigest") or_return
	e.prior_synced = num(out, "priorSynced") or_return
	e.prior_writes = num(out, "priorWrites") or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init_state" {return false}
	runs += 1
	s^ = {}
	s.lock_valid = true
	s.lock_digest, s.prior_digest = 1, 1
	s.outcome, s.reason = "None", "None"
	s.started = true
	return true
}

verb_of :: proc(op: string) -> (store.Verb, bool) {
	switch op {
	case "install": return .Install, true
	case "ci": return .Ci, true
	case "update": return .Update, true
	case "remove": return .Remove, true
	case "checkout": return .Checkout, true
	case "sync": return .Sync, true
	case "run": return .Run, true
	case "tempRun": return .Temp_Run, true
	}
	return .Install, false
}

digest_text :: proc(n: int) -> string {
	return fmt.tprintf("digest-%d", n)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.prior_generation, s.prior_digest, s.prior_synced, s.prior_writes = s.generation, s.lock_digest, s.synced, s.writes
	s.outcome, s.reason = "None", "None"
	switch a.op {
	case "corrupt":
		s.lock_valid = false
		return true
	case "interrupt":
		s.pending = true
		return true
	case "repair":
		s.lock_valid, s.pending = true, false
		return true
	}
	verb, known := verb_of(a.op)
	if !known {return false}
	lock_digest := digest_text(s.lock_digest)
	state := store.Sync_State{s.synced != 0, digest_text(s.synced), i64(s.generation)}
	locked := store.Pin{"name", "1", lock_digest, "Source", "/source", ""}
	observed := locked
	if !a.pin {observed.digest = "other"}
	outcome, reason := store.decide({
		verb = verb,
		lock_valid = s.lock_valid,
		pending = s.pending,
		installed = s.installed,
		overwrite = a.overwrite,
		dry_run = a.dry_run,
		dependencies_present = a.deps,
		has_dependents = a.dependents,
		pin_matches = store.pin_matches(locked, observed),
		synced = store.is_synced(state, lock_digest),
		rows_match = a.rows,
	})
	s.outcome, s.reason = reflect.enum_string(outcome), reflect.enum_string(reason)
	if outcome != .Committed {return true}
	if verb == .Install || verb == .Update || verb == .Remove {
		publication := store.Publication.Durable
		switch a.fault {
		case "rename": publication = .Unpublished
		case "sync": publication = .Visible
		}
		switch store.publication_finish(publication) {
		case .Undo:
			s.outcome, s.reason = "Refused", "Unpublished"
			return true
		case .Keep_Pending:
			s.outcome, s.reason = "Uncertain", "Recovery_Pending"
			s.pending = true
		case .Complete:
		}
	}
	#partial switch verb {
	case .Install:
		s.installed = true
		s.lock_digest += 1
	case .Update:
		s.lock_digest += 1
	case .Remove:
		s.installed = false
		s.lock_digest += 1
	case .Sync:
		next, write, problem := store.plan_sync(state, lock_digest, a.rows)
		if !write || problem != .None || next.digest != lock_digest {return false}
		s.synced = s.lock_digest
		s.generation = int(next.generation)
	}
	s.writes += 1
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "lockValid", e.lock_valid, s.lock_valid) && ok
	ok = q.check_field(diffs, "pending", e.pending, s.pending) && ok
	ok = q.check_field(diffs, "installed", e.installed, s.installed) && ok
	ok = q.check_field(diffs, "lockDigest", e.lock_digest, s.lock_digest) && ok
	ok = q.check_field(diffs, "synced", e.synced, s.synced) && ok
	ok = q.check_field(diffs, "generation", e.generation, s.generation) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "priorGeneration", e.prior_generation, s.prior_generation) && ok
	ok = q.check_field(diffs, "priorDigest", e.prior_digest, s.prior_digest) && ok
	ok = q.check_field(diffs, "priorSynced", e.prior_synced, s.prior_synced) && ok
	ok = q.check_field(diffs, "priorWrites", e.prior_writes, s.prior_writes) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "pkgstore", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {
		fmt.eprintln("no replayed steps")
		os.exit(1)
	}
}
