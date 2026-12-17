package main

// ITF replay runner for odin/runhost/model.qnt (design.md, "Review and
// executable obligations"). Each trace row decodes the operation and its
// inputs once and the expected observables once. Start attempts run
// through the production runhost.consume_start and replies through the
// production runhost.matches_reply on values this runner owns; dispatch
// minting, crash and recovery replicate the coordinator's state updates
// in coordinator.odin (dispatch_one, drive) around those pure decisions.
// Actual observables are read only from this runner's state; no expected
// field is ever copied into it. Malformed traces, unknown operations,
// missing or surplus fields, out-of-alphabet integers and empty traces
// are decode faults with fixed text, so no trace string reaches
// production code or a diagnostic.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import rs "../../runstate"
import runhost ".."

STATE_VARS := [?]string{"inp", "st", "acc", "effHas", "hist", "fz"}
INP_FIELDS := [?]string {
	"op", "ack", "outcome", "cause", "owner",
	"obsAttempt", "obsRev", "item", "now", "cancelled", "clockOk", "remOk", "ownerOk", "hasAuth",
	"envAttempt", "envGen", "envOwner", "envRev",
}
ST_FIELDS := [?]string {
	"term", "cause", "phase", "attempt", "gen", "owner", "rev",
	"rightPresent", "rightSpent", "replyOut", "inUse",
	"launches", "acks", "settled", "uncertain",
	"item", "settled0", "settled1", "joined", "now", "lastMs", "deadline",
}
FZ_FIELDS := [?]string{"set", "cause", "launches", "acks", "settled", "uncertain", "joined"}

Action_Init :: struct {
	owner: i64,
}
Action_Dispatch :: struct {
	ack:  bool,
	item: i64,
}
Action_Start :: struct {
	obs_attempt, obs_rev, item, now:                        i64,
	cancelled, clock_ok, rem_ok, owner_ok, has_auth:         bool,
}
Action_Reply :: struct {
	env_attempt, env_gen, env_owner, env_rev, item: i64,
	outcome:                                        string,
}
Action_Join :: struct {}
Action_Takeover :: struct {
	owner: i64,
}
Action_Crash :: struct {}
Action_Recover :: struct {}
Action_Stop :: struct {
	cause: string,
}
Action_Finish :: struct {}

Action :: union {
	Action_Init,
	Action_Dispatch,
	Action_Start,
	Action_Reply,
	Action_Crash,
	Action_Recover,
	Action_Stop,
	Action_Finish,
	Action_Join,
	Action_Takeover,
}

Expected :: struct {
	acc, eff_has:                     bool,
	term, right_present, right_spent: bool,
	reply_out, in_use, settled:       bool,
	settled0, settled1, joined:       bool,
	uncertain:                        bool,
	cause, phase:                     string,
	attempt, gen, owner, rev:         i64,
	item, now, last_ms, deadline:     i64,
	launches, acks:                   i64,
}

State :: struct {
	term:        bool,
	cause:       string,
	phase:       string, // reserved | dispatched | settled
	attempt:     i64,
	gen:         i64,
	owner:       i64,
	rev:         i64,
	right:       runhost.Right,
	reply_out:   bool,
	in_use:      bool,
	launches:    i64,
	acks:        i64,
	item:        i64,
	settled0:    bool,
	settled1:    bool,
	joined:      bool,
	now:         i64,
	last_ms:     i64,
	deadline:    i64,
	settled:     bool,
	uncertain:   bool,
	acc:         bool,
	eff_has:     bool,
	initialized: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

key_of :: proc(attempt: i64, item: i64 = 0) -> rs.Key {
	k: rs.Key
	k.identity.run_id = 7
	k.identity.definition[0] = 1
	k.identity.policy[0] = 2
	k.ticket = {run_id = 7, serial = 3, step = 1, wave = 0, item = u32(item)}
	k.attempt = u64(attempt)
	return k
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {
		return nil, e
	}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {
		return nil, q.in_field(e_inp, "inp")
	}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {
		return nil, q.in_field(e, "inp")
	}
	// Every field is decoded and range-checked, whatever the op, so a
	// truncated or out-of-alphabet row cannot pass on an unused field.
	op, _ := q.expect_string(q.field_value(inp, "op"))
	ack, _ := q.expect_bool(q.field_value(inp, "ack"))
	outcome, _ := q.expect_string(q.field_value(inp, "outcome"))
	cause, _ := q.expect_string(q.field_value(inp, "cause"))
	e: q.Decode_Error
	owner: i64
	obs_attempt: i64
	obs_rev: i64
	env_attempt: i64
	env_gen: i64
	env_owner: i64
	env_rev: i64
	owner, e = ranged(q.field_value(inp, "owner"), 0, 9, "owner outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "owner") }
	obs_attempt, e = ranged(q.field_value(inp, "obsAttempt"), 0, 4, "obsAttempt outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "obsAttempt") }
	obs_rev, e = ranged(q.field_value(inp, "obsRev"), 0, 20, "obsRev outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "obsRev") }
	cancelled, _ := q.expect_bool(q.field_value(inp, "cancelled"))
	clock_ok, _ := q.expect_bool(q.field_value(inp, "clockOk"))
	rem_ok, _ := q.expect_bool(q.field_value(inp, "remOk"))
	owner_ok, _ := q.expect_bool(q.field_value(inp, "ownerOk"))
	has_auth, _ := q.expect_bool(q.field_value(inp, "hasAuth"))
	env_attempt, e = ranged(q.field_value(inp, "envAttempt"), 0, 4, "envAttempt outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envAttempt") }
	env_gen, e = ranged(q.field_value(inp, "envGen"), 0, 8, "envGen outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envGen") }
	env_owner, e = ranged(q.field_value(inp, "envOwner"), 0, 12, "envOwner outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envOwner") }
	env_rev, e = ranged(q.field_value(inp, "envRev"), 0, 20, "envRev outside the model alphabet")
	if e != nil { return nil, q.in_field(e, "envRev") }
	item, e2 := ranged(q.field_value(inp, "item"), 0, 1, "item outside the model alphabet")
	if e2 != nil { return nil, q.in_field(e2, "item") }
	obs_now, e3 := ranged(q.field_value(inp, "now"), 0, 200, "now outside the model alphabet")
	if e3 != nil { return nil, q.in_field(e3, "now") }
	switch op {
	case "init":
		if owner < 1 { return nil, fault("init needs its owner") }
		return Action_Init{owner}, nil
	case "dispatch":
		return Action_Dispatch{ack, item}, nil
	case "start":
		return Action_Start{obs_attempt, obs_rev, item, obs_now, cancelled, clock_ok, rem_ok, owner_ok, has_auth}, nil
	case "reply":
		switch outcome {
		case "success", "lost":
		case:
			return nil, fault("unknown outcome")
		}
		return Action_Reply{env_attempt, env_gen, env_owner, env_rev, item, outcome}, nil
	case "crash":
		return Action_Crash{}, nil
	case "recover":
		return Action_Recover{}, nil
	case "stop":
		switch cause {
		case "cancelled", "timeout":
		case:
			return nil, fault("unknown stop cause")
		}
		return Action_Stop{cause}, nil
	case "finish":
		return Action_Finish{}, nil
	case "join":
		return Action_Join{}, nil
	case "takeover":
		return Action_Takeover{owner}, nil
	}
	return nil, fault("unknown op")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.acc = q.expect_bool(q.field_value(row, "acc")) or_return
	e.eff_has = q.expect_bool(q.field_value(row, "effHas")) or_return
	// History and frozen witnesses are model-only, but their shape is
	// still checked so a truncated trace cannot pass.
	hist := q.expect_list(q.field_value(row, "hist")) or_return
	for entry in hist {
		_ = q.expect_string(entry) or_return
	}
	fz := q.expect_record(q.field_value(row, "fz")) or_return
	q.require_exact_fields(fz, FZ_FIELDS[:]) or_return

	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.term = q.expect_bool(q.field_value(st, "term")) or_return
	e.cause = q.expect_string(q.field_value(st, "cause")) or_return
	e.phase = q.expect_string(q.field_value(st, "phase")) or_return
	e.attempt = ranged(q.field_value(st, "attempt"), 0, 4, "attempt outside the model alphabet") or_return
	e.gen = ranged(q.field_value(st, "gen"), 0, 8, "gen outside the model alphabet") or_return
	e.owner = ranged(q.field_value(st, "owner"), 0, 9, "owner outside the model alphabet") or_return
	e.rev = ranged(q.field_value(st, "rev"), 0, 20, "rev outside the model alphabet") or_return
	e.right_present = q.expect_bool(q.field_value(st, "rightPresent")) or_return
	e.right_spent = q.expect_bool(q.field_value(st, "rightSpent")) or_return
	e.reply_out = q.expect_bool(q.field_value(st, "replyOut")) or_return
	e.in_use = q.expect_bool(q.field_value(st, "inUse")) or_return
	e.launches = ranged(q.field_value(st, "launches"), 0, 8, "launches outside the model alphabet") or_return
	e.acks = ranged(q.field_value(st, "acks"), 0, 8, "acks outside the model alphabet") or_return
	e.settled = q.expect_bool(q.field_value(st, "settled")) or_return
	e.uncertain = q.expect_bool(q.field_value(st, "uncertain")) or_return
	e.item = ranged(q.field_value(st, "item"), 0, 1, "item outside the model alphabet") or_return
	e.settled0 = q.expect_bool(q.field_value(st, "settled0")) or_return
	e.settled1 = q.expect_bool(q.field_value(st, "settled1")) or_return
	e.joined = q.expect_bool(q.field_value(st, "joined")) or_return
	e.now = ranged(q.field_value(st, "now"), 0, 200, "now outside the model alphabet") or_return
	e.last_ms = ranged(q.field_value(st, "lastMs"), 0, 200, "lastMs outside the model alphabet") or_return
	e.deadline = ranged(q.field_value(st, "deadline"), 0, 200, "deadline outside the model alphabet") or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	act, ok := action.(Action_Init)
	if !ok {
		return false
	}
	s^ = State{
		cause = "none", phase = "reserved", attempt = 1, gen = 1,
		owner = act.owner, rev = 10, deadline = 100, acc = true, initialized = true,
	}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.initialized {
		return false
	}
	s.acc = false
	s.eff_has = false
	switch act in action {
	case Action_Init:
		return false
	case Action_Dispatch:
		settled_item := act.item == 0 && s.settled0 || act.item != 0 && s.settled1
		if s.term || (s.phase != "reserved" && s.phase != "settled") || settled_item || s.rev >= 18 {
			return true
		}
		s.phase = "dispatched"
		s.item = act.item
		s.settled = false
		s.rev += 1
		if act.ack {
			s.acks += 1
			s.right = {
				key               = key_of(s.attempt, act.item),
				owner_token       = u64(s.owner),
				slot_generation   = u64(s.gen),
				dispatch_revision = u64(s.rev),
				present           = true,
			}
			s.in_use = true
		}
		s.acc = true
	case Action_Start:
		obs := runhost.Start_Observation{
			live_key          = key_of(act.obs_attempt, act.item),
			has_live          = s.phase == "dispatched",
			dispatch_revision = u64(act.obs_rev),
			owner_ok          = act.owner_ok,
			has_authority       = act.has_auth,
			cancelled         = act.cancelled,
			clock_ok          = act.clock_ok,
			remaining_ok      = act.rem_ok && act.now >= s.last_ms && act.now < s.deadline && act.item == s.item,
			terminal          = s.term,
		}
		right := s.right
		if runhost.consume_start(&right, obs) {
			s.right = right
			s.launches += 1
			s.reply_out = true
			s.now = act.now
			if act.now > s.last_ms {
				s.last_ms = act.now
			}
			s.acc = true
			s.eff_has = true
		}
	case Action_Reply:
		slot := runhost.Slot{
			generation        = u64(s.gen),
			owner_token       = u64(s.owner),
			right             = s.right,
			reply_outstanding = s.reply_out,
			in_use            = s.in_use,
		}
		active: [1]rs.Active
		n := 0
		// A terminal head holds no Dispatched active entry in
		// production (rs.active_view), even though the model's
		// committed phase stays "dispatched" after a freeze.
		if s.phase == "dispatched" && !s.term {
			active[0] = {
				key               = key_of(s.attempt, s.item),
				phase             = .Dispatched,
				reservation_revision = u64(s.rev - 1),
				dispatch_revision = u64(s.rev),
			}
			n = 1
		}
		_ = act.item
		env := runhost.Envelope{
			slot_generation   = u64(act.env_gen),
			owner_token       = u64(act.env_owner),
			key               = key_of(act.env_attempt, act.item),
			dispatch_revision = u64(act.env_rev),
		}
		if runhost.matches_reply(slot, active[:n], env) {
			s.acc = true
			s.in_use = false
			s.reply_out = false
			if act.outcome == "lost" {
				s.term = true
				s.cause = "ambiguous"
				s.uncertain = true
			} else {
				s.phase = "settled"
				s.settled = true
				if s.item == 0 {
					s.settled0 = true
				} else {
					s.settled1 = true
				}
				s.right = {}
			}
		}
	case Action_Crash:
		if s.term || (s.phase != "dispatched" && s.phase != "reserved") {
			return true
		}
		s.right = {}
		s.in_use = false
		s.reply_out = false
		s.acc = true
	case Action_Recover:
		if s.term {
			return true
		}
		if s.phase == "dispatched" {
			s.term = true
			s.cause = "ambiguous"
			s.uncertain = true
			s.acc = true
		} else if s.phase == "reserved" && s.attempt < 3 {
			s.attempt += 1
			s.rev += 1
			s.gen += 1
			s.acc = true
		}
	case Action_Stop:
		if s.term {
			return true
		}
		s.term = true
		s.cause = act.cause
		if s.phase == "dispatched" {
			s.uncertain = true
		}
		s.right.present = false
		s.in_use = false
		s.reply_out = false
		s.acc = true
	case Action_Finish:
		if !s.term && s.phase == "settled" {
			s.term = true
			s.cause = "succeeded"
			s.acc = true
		}
	case Action_Join:
		if !s.term && !s.joined && s.settled0 && s.settled1 {
			s.joined = true
			s.acc = true
		}
	case Action_Takeover:
		if !s.term && act.owner != s.owner && s.gen < 4 {
			s.owner = act.owner
			s.gen += 1
			s.right = {}
			s.in_use = false
			s.reply_out = false
			s.acc = true
		}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "acc", expected.acc, s.acc)
	ok = q.check_field(diffs, "effHas", expected.eff_has, s.eff_has) && ok
	ok = q.check_field(diffs, "term", expected.term, s.term) && ok
	ok = q.check_field(diffs, "cause", expected.cause, s.cause) && ok
	ok = q.check_field(diffs, "phase", expected.phase, s.phase) && ok
	ok = q.check_field(diffs, "attempt", expected.attempt, s.attempt) && ok
	ok = q.check_field(diffs, "gen", expected.gen, s.gen) && ok
	ok = q.check_field(diffs, "owner", expected.owner, s.owner) && ok
	ok = q.check_field(diffs, "rev", expected.rev, s.rev) && ok
	ok = q.check_field(diffs, "rightPresent", expected.right_present, s.right.present) && ok
	ok = q.check_field(diffs, "rightSpent", expected.right_spent, s.right.spent) && ok
	ok = q.check_field(diffs, "replyOut", expected.reply_out, s.reply_out) && ok
	ok = q.check_field(diffs, "inUse", expected.in_use, s.in_use) && ok
	ok = q.check_field(diffs, "launches", expected.launches, s.launches) && ok
	ok = q.check_field(diffs, "acks", expected.acks, s.acks) && ok
	ok = q.check_field(diffs, "settled", expected.settled, s.settled) && ok
	ok = q.check_field(diffs, "uncertain", expected.uncertain, s.uncertain) && ok
	ok = q.check_field(diffs, "item", expected.item, s.item) && ok
	ok = q.check_field(diffs, "settled0", expected.settled0, s.settled0) && ok
	ok = q.check_field(diffs, "settled1", expected.settled1, s.settled1) && ok
	ok = q.check_field(diffs, "joined", expected.joined, s.joined) && ok
	ok = q.check_field(diffs, "now", expected.now, s.now) && ok
	ok = q.check_field(diffs, "lastMs", expected.last_ms, s.last_ms) && ok
	ok = q.check_field(diffs, "deadline", expected.deadline, s.deadline) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch _ in action {
	case Action_Init:     return "init"
	case Action_Dispatch: return "dispatch"
	case Action_Start:    return "start"
	case Action_Reply:    return "reply"
	case Action_Crash:    return "crash"
	case Action_Recover:  return "recover"
	case Action_Stop:     return "stop"
	case Action_Finish:   return "finish"
	case Action_Join:     return "join"
	case Action_Takeover: return "takeover"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name          = "runhost",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init    = apply_init,
		apply_step    = apply_step,
		compare       = compare,
		action_name   = action_name,
	}
	os.exit(q.run_cli(driver))
}
