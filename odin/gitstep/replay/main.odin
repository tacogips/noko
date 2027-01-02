package main

// Replays git_step.qnt traces: every row that records a decision is handed to
// the production procedure of package gitstep, and the result must be the
// model's. It owns no rule of its own.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import gs ".."

Decision :: struct {
	name, out: string,
	seen:      gs.Seen,
	updated:   gs.Updated,
	tip:       u64,
	exit_ok, commit, push: bool,
}

State :: struct {out: string}
Expected :: struct {name, out: string}

count, steps, decisions: int

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_decision :: proc(row: q.Record) -> (v: Decision, err: q.Decode_Error) {
	q.require_exact_fields(row, {"s", "last"}) or_return
	r := q.expect_record(q.field_value(row, "last")) or_return
	q.require_exact_fields(r, {"name", "out", "scanOk", "elsewhere", "entry", "contained", "atTip", "tipIsParent",
		"repeated", "observed", "candidate", "ownContained", "ownAtTip", "updateFailed", "tip", "exitOk", "commit",
		"push"}) or_return
	v.name = q.expect_string(q.field_value(r, "name")) or_return
	v.out = q.expect_string(q.field_value(r, "out")) or_return
	v.seen.scan_ok = flag(r, "scanOk") or_return
	v.seen.elsewhere = flag(r, "elsewhere") or_return
	v.seen.entry = flag(r, "entry") or_return
	v.seen.contained = flag(r, "contained") or_return
	v.seen.at_tip = flag(r, "atTip") or_return
	v.seen.tip_is_parent = flag(r, "tipIsParent") or_return
	v.seen.repeated = flag(r, "repeated") or_return
	v.updated.observed = flag(r, "observed") or_return
	v.updated.tip_is_candidate = flag(r, "candidate") or_return
	v.updated.own_contained = flag(r, "ownContained") or_return
	v.updated.own_at_tip = flag(r, "ownAtTip") or_return
	v.updated.update_failed = flag(r, "updateFailed") or_return
	v.updated.tip_is_parent = v.seen.tip_is_parent
	v.tip = q.expect_int(q.field_value(r, "tip"), u64) or_return
	v.exit_ok = flag(r, "exitOk") or_return
	v.commit = flag(r, "commit") or_return
	v.push = flag(r, "push") or_return
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Decision, q.Decode_Error) {
	return decode_decision(row)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (Expected, q.Decode_Error) {
	v, err := decode_decision(row)
	return {v.name, v.out}, err
}

// The production result of one recorded decision; ok is false for a name this
// replay does not know.
decide :: proc(d: Decision) -> (out: string, ok: bool) {
	switch d.name {
	case "none":
		return "", true
	case "push_allowed":
		return "true" if gs.push_allowed(d.commit, d.push) else "false", true
	case "before_commit":
		return fmt.tprint(gs.before_commit(d.seen)), true
	case "after_update":
		return fmt.tprint(gs.after_update(d.updated)), true
	case "before_push", "after_push":
		if d.tip > u64(gs.Remote_Tip.Other) {return "", false}
		tip := gs.Remote_Tip(d.tip)
		if d.name == "before_push" {return fmt.tprint(gs.before_push(tip, d.seen.repeated)), true}
		return fmt.tprint(gs.after_push(tip, d.exit_ok)), true
	}
	return "", false
}

apply :: proc(s: ^State, d: Decision) -> bool {
	out, ok := decide(d)
	if !ok {return false}
	s.out = out
	if d.name != "none" {decisions += 1}
	return true
}

apply_init :: proc(s: ^State, a: Decision) -> bool {
	// A trace without any decision would prove nothing.
	if count > 0 && decisions == 0 {return false}
	count += 1
	decisions = 0
	return apply(s, a)
}

apply_step :: proc(s: ^State, a: Decision) -> bool {
	steps += 1
	return apply(s, a)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	return q.check_field(diffs, e.name, e.out, s.out)
}

action_name :: proc(a: Decision) -> string {return a.name}

cleanup :: proc(s: ^State) {s^ = {}}

main :: proc() {
	driver := q.Driver(State, Expected, Decision){
		name = "gitstep-decisions", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || decisions == 0 {
		fmt.eprintln("no decision was replayed")
		os.exit(1)
	}
}
