package main

// ITF replay of tests/rerun_blocker/Blocker.qnt from outside the production
// package. Only decoded inputs drive the state. Admission, ordered origins,
// candidate choice, visibility and the published tuple come from the public
// rerunevidence decisions. Expected fields are compared and never written back.
//
// -define:RB_MUTANT=NAME swaps one decision for a defective one:
//   stale_fallback     a newer non success attempt is dropped after a success
//   swapped_item       the published blocker names the other item
//   erased_reason      the published reason is lost
//   ignored_authority  the visibility guard is always true

import "core:mem"
import "core:os"
import re "../../../odin/rerunevidence"
import q "../../../vendor/raven/quint-odin"

MUTANT :: #config(RB_MUTANT, "")
CLOCK_MAX :: 128
MAX_HIST :: 16

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "who", "arg"}
ITEM_FIELDS := [?]string{"n", "last", "rev"}
ST_FIELDS := [?]string{"clock", "a", "b", "visible", "admit", "count", "org0", "org1", "blk", "reason"}
LAST_WORDS := [?]string{"none", "open", "success", "failure", "uncertain", "revoked"}
REASON_WORDS := [?]string{"none", "latest_failed", "latest_revoked"}

INSTANCES := [2]re.Instance{{1, 1, 0}, {1, 1, 1}}

Op :: enum u8 {Init, Issue, Settle, Replace, Revoke, Restore, Select, Reopen}

Action :: struct {
	op:       Op,
	who, arg: int,
}

Item :: struct {
	n:    int,
	last: string,
	rev:  int,
}

Obs :: struct {
	clock:            int,
	a, b:             Item,
	visible, admit:   bool,
	count:            int,
	org0, org1, blk:  int,
	reason:           string,
}

State :: struct {
	obs:      Obs,
	accepted: bool,
	hist:     [MAX_HIST]re.Attempt,
	hn:       int,
}

Expected :: struct {
	accepted: bool,
	obs:      Obs,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

word :: proc(v: q.Value, allowed: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	x := q.expect_string(v) or_return
	for a in allowed {
		if x == a {return a, nil}
	}
	return "", fault(detail)
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init": return .Init, true
	case "issue": return .Issue, true
	case "settle": return .Settle, true
	case "replace": return .Replace, true
	case "revoke": return .Revoke, true
	case "restore": return .Restore, true
	case "select": return .Select, true
	case "reopen": return .Reopen, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {return {}, e}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {return {}, q.in_field(e_inp, "inp")}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {return {}, q.in_field(e, "inp")}
	name, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {return {}, q.in_field(e_op, "op")}
	op, known := decode_op(name)
	if !known {return {}, fault("unknown op")}
	who, e_who := ranged(q.field_value(inp, "who"), 0, 1, "who outside the model alphabet")
	if e_who != nil {return {}, q.in_field(e_who, "who")}
	arg, e_arg := ranged(q.field_value(inp, "arg"), 0, 3, "arg outside the model alphabet")
	if e_arg != nil {return {}, q.in_field(e_arg, "arg")}
	return Action{op = op, who = who, arg = arg}, nil
}

decode_item :: proc(v: q.Value) -> (out: Item, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, ITEM_FIELDS[:]) or_return
	out.n = ranged(q.field_value(r, "n"), 0, 3, "n outside the model alphabet") or_return
	out.last = word(q.field_value(r, "last"), LAST_WORDS[:], "unknown outcome") or_return
	out.rev = ranged(q.field_value(r, "rev"), 0, CLOCK_MAX, "rev outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "acc")) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	o := &r.obs
	o.clock = ranged(q.field_value(st, "clock"), 0, CLOCK_MAX, "clock outside the model alphabet") or_return
	o.a = decode_item(q.field_value(st, "a")) or_return
	o.b = decode_item(q.field_value(st, "b")) or_return
	o.visible = q.expect_bool(q.field_value(st, "visible")) or_return
	o.admit = q.expect_bool(q.field_value(st, "admit")) or_return
	o.count = ranged(q.field_value(st, "count"), 0, 2, "count outside the model alphabet") or_return
	o.org0 = ranged(q.field_value(st, "org0"), -1, CLOCK_MAX, "org0 outside the model alphabet") or_return
	o.org1 = ranged(q.field_value(st, "org1"), -1, CLOCK_MAX, "org1 outside the model alphabet") or_return
	o.blk = ranged(q.field_value(st, "blk"), -1, 1, "blk outside the model alphabet") or_return
	o.reason = word(q.field_value(st, "reason"), REASON_WORDS[:], "unknown reason") or_return
	return
}

clear_selection :: proc(o: ^Obs) {
	o.admit, o.count, o.org0, o.org1, o.blk, o.reason = false, 0, -1, -1, -1, "none"
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = State{}
	s.accepted = true
	s.obs = Obs{a = {last = "none"}, b = {last = "none"}, visible = true}
	clear_selection(&s.obs)
	return true
}

item_of :: proc(s: ^State, who: int) -> ^Item {
	return &s.obs.a if who == 0 else &s.obs.b
}

// Append one committed attempt. A later record of the same attempt number
// replaces the open one, so history stays strictly ordered.
commit :: proc(s: ^State, who, n: int, outcome: re.Outcome, text: string) -> bool {
	for i := 0; i < s.hn; i += 1 {
		a := s.hist[i]
		if re.same_instance(a.instance, INSTANCES[who]) && a.attempt == u32(n) {
			copy(s.hist[i:s.hn - 1], s.hist[i + 1:s.hn])
			s.hn -= 1
			break
		}
	}
	if s.hn >= len(s.hist) {return false}
	s.obs.clock += 1
	s.hist[s.hn] = re.Attempt{
		revision = u64(s.obs.clock), instance = INSTANCES[who], attempt = u32(n),
		serial = u32(who + 2), outcome = outcome,
	}
	s.hn += 1
	item_of(s, who)^ = Item{n = n, last = text, rev = s.obs.clock}
	clear_selection(&s.obs)
	return true
}

mutant_history :: proc(history: []re.Attempt, scratch: []re.Attempt) -> []re.Attempt {
	when MUTANT == "stale_fallback" {
		n := 0
		for a, i in history {
			shadowed := false
			if a.outcome != .Success {
				for p in history[:i] {
					if re.same_instance(p.instance, a.instance) && p.outcome == .Success {shadowed = true}
				}
			}
			if !shadowed {
				scratch[n] = a
				n += 1
			}
		}
		return scratch[:n]
	} else {
		return history
	}
}

publish :: proc(s: ^State, d: re.Decision) {
	visible := s.obs.visible
	when MUTANT == "ignored_authority" {visible = true}
	blocker, shown := re.disclose(d, visible)
	if !shown {return}
	for who, i in INSTANCES {
		if !re.same_instance(who, blocker.instance) {continue}
		s.obs.blk = i
		when MUTANT == "swapped_item" {s.obs.blk = 1 - i}
	}
	text, _ := re.blocker_word(blocker.reason)
	s.obs.reason = text
	when MUTANT == "erased_reason" {s.obs.reason = "none"}
}

do_select :: proc(s: ^State, mode: int) {
	clear_selection(&s.obs)
	view: [MAX_HIST]re.Attempt
	history := mutant_history(s.hist[:s.hn], view[:])
	slots := INSTANCES
	n := 2
	if mode == 2 {
		best, found := re.prefer_blocker(history, INSTANCES[:])
		if !found {return}
		slots[0], n = best, 1
	}
	origins: [2]re.Origin
	count, d := re.decide(history, slots[:n], origins[:])
	if !d.ok {
		publish(s, d)
		return
	}
	s.obs.admit, s.obs.count = true, count
	s.obs.org0, s.obs.org1 = int(origins[0].attempt.revision), int(origins[1].attempt.revision)
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	who := action.who
	it := item_of(s, who)^
	switch action.op {
	case .Init: return false
	case .Issue:
		s.accepted = it.n == 0
		if s.accepted {return commit(s, who, 1, .Open, "open")}
	case .Settle:
		s.accepted = it.last == "open"
		if !s.accepted {break}
		switch action.arg {
		case 1: return commit(s, who, it.n, .Success, "success")
		case 2: return commit(s, who, it.n, .Failure, "failure")
		case 3: return commit(s, who, it.n, .Uncertain, "uncertain")
		}
		return false
	case .Replace:
		s.accepted = it.n > 0 && it.n < 3 && it.last != "open"
		if s.accepted {return commit(s, who, it.n + 1, .Open, "open")}
	case .Revoke:
		s.accepted = it.last == "open"
		if s.accepted {return commit(s, who, it.n, .Revoked, "revoked")}
	case .Restore:
		s.accepted = true
		s.obs.visible = action.arg == 1
		clear_selection(&s.obs)
	case .Select:
		s.accepted = true
		do_select(s, action.arg)
	case .Reopen:
		s.accepted = true
		clear_selection(&s.obs)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "accepted", want.accepted, s.accepted)
	ok = q.check_field(diffs, "clock", e.clock, a.clock) && ok
	ok = q.check_field(diffs, "a.n", e.a.n, a.a.n) && ok
	ok = q.check_field(diffs, "a.last", e.a.last, a.a.last) && ok
	ok = q.check_field(diffs, "a.rev", e.a.rev, a.a.rev) && ok
	ok = q.check_field(diffs, "b.n", e.b.n, a.b.n) && ok
	ok = q.check_field(diffs, "b.last", e.b.last, a.b.last) && ok
	ok = q.check_field(diffs, "b.rev", e.b.rev, a.b.rev) && ok
	ok = q.check_field(diffs, "visible", e.visible, a.visible) && ok
	ok = q.check_field(diffs, "admit", e.admit, a.admit) && ok
	ok = q.check_field(diffs, "count", e.count, a.count) && ok
	ok = q.check_field(diffs, "org0", e.org0, a.org0) && ok
	ok = q.check_field(diffs, "org1", e.org1, a.org1) && ok
	ok = q.check_field(diffs, "blk", e.blk, a.blk) && ok
	ok = q.check_field(diffs, "reason", e.reason, a.reason) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Issue: return "issue"
	case .Settle: return "settle"
	case .Replace: return "replace"
	case .Revoke: return "revoke"
	case .Restore: return "restore"
	case .Select: return "select"
	case .Reopen: return "reopen"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "rerunblocker",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
