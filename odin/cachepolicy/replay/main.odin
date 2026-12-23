// Replays Quint traces of odin/cachepolicy/model.qnt through the production
// decisions: expiry cutoff, admissibility, replacement, revision checks,
// protected capacity, victim selection and publication. The bookkeeping here
// applies only what those decisions allow. Rows, policy, sequence, revision
// counter, clock, lock, staged intent and status are compared at every step.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import policy ".."

SCOPES := [4]string{"s1", "s1", "s2", "s2"}
KEYS := [4]string{"a", "b", "a", "b"}

Row :: struct {
	live:    bool,
	rev:     i64,
	fetched: i64,
	seq:     i64,
	prot:    bool,
}

Staged :: struct {
	act:     bool,
	slot:    int,
	fetched: i64,
	prot:    bool,
}

State :: struct {
	rows:    [4]Row,
	ttl:     i64,
	cap:     i64,
	seq:     i64,
	clock:   i64,
	nrev:    i64,
	locked:  bool,
	staged:  Staged,
}

Sim :: struct {
	state:   State,
	status:  string,
	started: bool,
}

Action :: struct {
	op:                          string,
	slot:                        int,
	rev, other, fetched, prot:   i64,
	ttl, cap:                    i64,
}

Expected :: struct {
	cur, status: string,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (i64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), i64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "rev", "other", "fetched", "prot", "ttl", "cap"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	slot := num(r, "slot") or_return
	if slot < 0 || slot > 3 {
		return {}, bad("slot outside model")
	}
	v.slot = int(slot)
	v.rev = num(r, "rev") or_return
	v.other = num(r, "other") or_return
	v.fetched = num(r, "fetched") or_return
	v.prot = num(r, "prot") or_return
	v.ttl = num(r, "ttl") or_return
	v.cap = num(r, "cap") or_return
	return v, nil
}

row_text :: proc(r: Row, a: mem.Allocator) -> string {
	return fmt.aprintf("%v/%d/%d/%d/%v", r.live, r.rev, r.fetched, r.seq, r.prot, allocator = a)
}

state_text :: proc(s: State, a: mem.Allocator) -> string {
	parts: [4]string
	for r, i in s.rows {
		parts[i] = row_text(r, a)
	}
	return fmt.aprintf(
		"%s ttl=%d cap=%d seq=%d clock=%d nrev=%d locked=%v staged=%v/%d/%d/%v",
		strings.join(parts[:], ",", a),
		s.ttl, s.cap, s.seq, s.clock, s.nrev, s.locked,
		s.staged.act, s.staged.slot, s.staged.fetched, s.staged.prot,
		allocator = a,
	)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"rows", "ttl", "cap", "seq", "clock", "nrev", "locked", "staged"}) or_return
	s: State
	rows := q.expect_list(q.field_value(r, "rows")) or_return
	if len(rows) != 4 {
		return {}, bad("expected four rows")
	}
	for item, i in rows {
		x := q.expect_record(item) or_return
		q.require_exact_fields(x, {"live", "rev", "fetched", "seq", "prot"}) or_return
		s.rows[i].live = q.expect_bool(q.field_value(x, "live")) or_return
		s.rows[i].rev = num(x, "rev") or_return
		s.rows[i].fetched = num(x, "fetched") or_return
		s.rows[i].seq = num(x, "seq") or_return
		s.rows[i].prot = q.expect_bool(q.field_value(x, "prot")) or_return
	}
	s.ttl = num(r, "ttl") or_return
	s.cap = num(r, "cap") or_return
	s.seq = num(r, "seq") or_return
	s.clock = num(r, "clock") or_return
	s.nrev = num(r, "nrev") or_return
	s.locked = q.expect_bool(q.field_value(r, "locked")) or_return
	st := q.expect_record(q.field_value(r, "staged")) or_return
	q.require_exact_fields(st, {"act", "slot", "fetched", "prot"}) or_return
	s.staged.act = q.expect_bool(q.field_value(st, "act")) or_return
	slot := num(st, "slot") or_return
	s.staged.slot = int(slot)
	s.staged.fetched = num(st, "fetched") or_return
	prot := num(st, "prot") or_return
	s.staged.prot = prot == 1
	e.cur = state_text(s, a)
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// ---- production decisions

is_expired :: proc(s: ^State, fetched: i64) -> bool {
	return policy.expired(fetched * 1000, s.clock * 1000, s.ttl)
}

expire :: proc(s: ^State) {
	for &row in s.rows {
		if row.live && is_expired(s, row.fetched) {
			row = {}
		}
	}
}

evict :: proc(s: ^State) -> bool {
	for {
		ranks: [4]policy.Row_Rank
		slots: [4]int
		n := 0
		for row, i in s.rows {
			if row.live {
				ranks[n] = {seq = row.seq, scope = SCOPES[i], key = KEYS[i], bytes = 1, protected = row.prot}
				slots[n] = i
				n += 1
			}
		}
		index, decision := policy.next_victim(ranks[:n], i64(n), s.cap)
		switch decision {
		case .Within:
			return true
		case .Protected_Full:
			return false
		case .Evict:
			s.rows[slots[index]] = {}
		}
	}
}

protected_count :: proc(s: ^State) -> (n: i64) {
	for row in s.rows {
		if row.live && row.prot {
			n += 1
		}
	}
	return
}

write :: proc(s: ^State, slot: int, fetched: i64, prot: bool) {
	old := s.rows[slot]
	s.seq += 1
	s.rows[slot] = {true, s.nrev, fetched, s.seq, prot || (old.live && old.prot)}
	s.nrev += 1
}

rev_name :: proc(rev: i64) -> string {
	return fmt.tprintf("r%d", rev)
}

check :: proc(row: Row, expected: i64, missing_is_noop: bool) -> policy.Check {
	return policy.check_revision(row.live, rev_name(row.rev), rev_name(expected), missing_is_noop)
}

admissible :: proc(s: ^State, fetched: i64) -> bool {
	return policy.fetched_admissible(fetched * 1000, s.clock * 1000, s.ttl)
}

// Each operation works on a candidate. The production publication decision
// says whether the candidate replaces the durable state.
store_row :: proc(s: ^State, slot: int, fetched: i64, prot: bool) -> (string, bool) {
	if !admissible(s, fetched) {
		return "Invalid", true
	}
	old := s.rows[slot]
	if old.live && !policy.replaces(old.fetched, fetched) {
		return "Invalid", true
	}
	expire(s)
	write(s, slot, fetched, prot)
	batch: i64 = 1 if s.rows[slot].prot else 0
	if !policy.protected_fits(protected_count(s), batch, 1, s.cap) || !evict(s) {
		return "Capacity", true
	}
	return "Stored", false
}

lookup_row :: proc(s: ^State, slot: int) -> (string, bool) {
	old := s.rows[slot]
	status := "NotFound"
	if old.live {
		if is_expired(s, old.fetched) {
			status = "Expired"
		} else {
			status = "Hit"
			s.seq += 1
			s.rows[slot].seq = s.seq
		}
	}
	expire(s)
	return status, false
}

apply_operation :: proc(s: ^State, a: Action) -> (status: string, failed: bool, known: bool) {
	known = true
	switch a.op {
	case "store":
		status, failed = store_row(s, a.slot, a.fetched, a.prot == 1)
	case "lookup":
		status, failed = lookup_row(s, a.slot)
	case "protect":
		expire(s)
		if check(s.rows[a.slot], a.rev, false) != .Apply {
			return "Conflict", true, true
		}
		s.rows[a.slot].prot = a.prot == 1
		status = "Protected" if a.prot == 1 else "Released"
	case "remove":
		expire(s)
		was_live := s.rows[a.slot].live
		if check(s.rows[a.slot], a.rev, true) == .Conflict {
			return "Conflict", true, true
		}
		s.rows[a.slot] = {}
		if a.other == 0 {
			status = "Deleted" if was_live else "Noop"
			return
		}
		pair := a.slot ~ 1
		if check(s.rows[pair], a.other, true) == .Conflict {
			return "Conflict", true, true
		}
		s.rows[pair] = {}
		status = "Deleted"
	case "configure":
		expire(s)
		s.ttl, s.cap = a.ttl, a.cap
		expire(s)
		if !evict(s) {
			return "Capacity", true, true
		}
		status = "Configured"
	case "prune":
		expire(s)
		if !evict(s) {
			return "Capacity", true, true
		}
		status = "Pruned"
	case "exchange":
		if !admissible(s, a.fetched) {
			return "Invalid", true, true
		}
		row := s.rows[a.slot]
		live := row.live && !is_expired(s, row.fetched)
		if !policy.check_exchange(live, rev_name(row.rev), a.rev != 0, rev_name(a.rev)) {
			return "Conflict", true, true
		}
		expire(s)
		kept: i64 = 1 if live && row.prot else 0
		if !policy.protected_fits(protected_count(s), kept, 1, s.cap) {
			return "Capacity", true, true
		}
		write(s, a.slot, a.fetched, false)
		if !evict(s) {
			return "Capacity", true, true
		}
		status = "Exchanged"
	case "import":
		s.rows[1] = {true, s.nrev, s.clock, 0, false}
		s.rows[2] = {true, s.nrev + 1, s.clock, 0, false}
		s.nrev += 2
		status = "Imported"
	case:
		known = false
	}
	return
}

publish :: proc(s: ^Sim, a: Action) -> bool {
	candidate := s.state
	status, failed, known := apply_operation(&candidate, a)
	if !known {
		return false
	}
	if policy.commit_allowed(failed) {
		s.state = candidate
	}
	s.status = status
	return true
}

apply_init :: proc(s: ^Sim, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	runs += 1
	s^ = {}
	s.state.ttl, s.state.cap, s.state.clock, s.state.nrev = 3, 3, 1, 1
	s.status = "Init"
	s.started = true
	return true
}

apply_step :: proc(s: ^Sim, a: Action) -> bool {
	if !s.started {
		return false
	}
	steps += 1
	st := &s.state
	switch a.op {
	case "tick":
		st.clock += 1
		s.status = "Tick"
	case "lock":
		st.locked = true
		s.status = "Locked"
	case "unlock":
		st.locked = false
		s.status = "Unlocked"
	case "crash":
		st.staged = {}
		s.status = "Crashed"
	case:
		if st.locked {
			s.status = "Busy"
			return true
		}
		switch a.op {
		case "stage":
			st.staged = {true, a.slot, a.fetched, a.prot == 1}
			s.status = "Staged"
		case "commit":
			if !st.staged.act {
				s.status = "Noop"
				return true
			}
			intent := st.staged
			st.staged = {}
			return publish(s, Action{op = "store", slot = intent.slot, fetched = intent.fetched, prot = 1 if intent.prot else 0})
		case:
			return publish(s, a)
		}
	}
	return true
}

compare :: proc(s: ^Sim, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "cur", e.cur, state_text(s.state, context.temp_allocator)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(Sim, Expected, Action) {
		name = "cache",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	if runs == 0 || steps == 0 {
		os.exit(1)
	}
}
