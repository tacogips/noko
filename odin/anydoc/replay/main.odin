// Replays Quint traces of odin/anydoc/model.qnt through the production `advance`.
// Expected values come only from the trace. Each row is compared field by field:
// the state, the previous state and the effect. Run with trace paths as arguments.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ad ".."

Expected_State :: struct {
	phase, policy:                                     string,
	total, completed, succeeded, failed:               u64,
}

Action :: struct {
	kind:   string,
	cancel: bool,
	policy: string,
	total:  u64,
}

Expected :: struct {
	st, prev: Expected_State,
	eff:      string,
}

Replay_State :: struct {
	st, prev: ad.State,
	eff:      ad.Effect,
	started:  bool,
}

inits, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"st", "prev", "inp", "eff"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"kind", "cancel", "policy", "total"}) or_return
	v.kind = q.expect_string(q.field_value(r, "kind")) or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	v.policy = q.expect_string(q.field_value(r, "policy")) or_return
	v.total = num(r, "total") or_return
	if v.total > 3 {return {}, bad("total outside model")}
	return v, nil
}

decode_state :: proc(row: q.Record, name: string) -> (s: Expected_State, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"phase", "policy", "total", "completed", "succeeded", "failed"}) or_return
	s.phase = q.expect_string(q.field_value(r, "phase")) or_return
	s.policy = q.expect_string(q.field_value(r, "policy")) or_return
	s.total = num(r, "total") or_return
	s.completed = num(r, "completed") or_return
	s.succeeded = num(r, "succeeded") or_return
	s.failed = num(r, "failed") or_return
	return s, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.st = decode_state(row, "st") or_return
	e.prev = decode_state(row, "prev") or_return
	e.eff = q.expect_string(q.field_value(row, "eff")) or_return
	return e, nil
}

policy_of :: proc(name: string) -> (ad.Policy, bool) {
	switch name {
	case "Stop":
		return .Stop, true
	case "Continue":
		return .Continue, true
	}
	return .Stop, false
}

kind_of :: proc(name: string) -> (ad.Event_Kind, bool) {
	switch name {
	case "Poll":
		return .Poll, true
	case "Commit_Ok":
		return .Commit_Ok, true
	case "Commit_Failed":
		return .Commit_Failed, true
	}
	return .Poll, false
}

// model.qnt records an init without cancellation.
apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.kind != "Init" || a.cancel {return false}
	policy, ok := policy_of(a.policy)
	if !ok {return false}
	s^ = {}
	s.st = ad.state_init(policy, u32(a.total))
	s.prev = s.st
	s.eff = .None
	s.started = true
	inits += 1
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	kind, ok := kind_of(a.kind)
	if !ok {return false}
	// Every input repeats the policy and total of the batch that init started.
	policy, known := policy_of(a.policy)
	if !known || policy != s.st.policy || a.total != u64(s.st.total) {return false}
	s.prev = s.st
	s.st, s.eff = ad.advance(s.st, ad.Event{kind = kind, cancel = a.cancel})
	steps += 1
	return true
}

cmp_state :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want: Expected_State, got: ad.State) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.phase", label), want.phase, fmt.tprint(got.phase))
	ok = q.check_field(diffs, fmt.tprintf("%s.policy", label), want.policy, fmt.tprint(got.policy)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.total", label), want.total, u64(got.total)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.completed", label), want.completed, u64(got.completed)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.succeeded", label), want.succeeded, u64(got.succeeded)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.failed", label), want.failed, u64(got.failed)) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := cmp_state(diffs, "st", e.st, s.st)
	ok = cmp_state(diffs, "prev", e.prev, s.prev) && ok
	ok = q.check_field(diffs, "eff", e.eff, fmt.tprint(s.eff)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.kind}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "anydoc", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if inits == 0 || steps == 0 {
		fmt.eprintln("anydoc replay: no trace rows were replayed")
		os.exit(1)
	}
	fmt.printf("anydoc replay ok: %d traces, %d steps\n", inits, steps)
}
