// Replays Quint traces of odin/cachepolicy/model.qnt through the production
// decisions: expiry cutoff, admissibility, replacement, put and exchange
// revisions, revision checks, protected capacity, victim selection and
// publication. The bookkeeping here applies only what those decisions allow.
// Rows, policy, sequence, clock, lock, staged intent, the open transaction with
// its candidate and status are compared at every step.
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
	rev:     policy.Revision,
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

Phase :: enum {
	Idle,
	Begun,
	Applied,
	Refused,
	Closed,
	Lost,
}

PHASES := [Phase]string{.Idle = "idle", .Begun = "begun", .Applied = "applied", .Refused = "refused", .Closed = "closed", .Lost = "lost"}

Txn :: struct {
	phase:   Phase,
	slot:    int,
	fetched: i64,
	prot:    bool,
	body:    i64,
	rows:    [4]Row, // the candidate
	seq:     i64,
}

State :: struct {
	rows:    [4]Row,
	ttl:     i64,
	cap:     i64,
	seq:     i64,
	clock:   i64,
	locked:  bool,
	staged:  Staged,
	txn:     Txn,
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
	ttl, cap, body:              i64,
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
	q.require_exact_fields(r, {"op", "slot", "rev", "other", "fetched", "prot", "ttl", "cap", "body"}) or_return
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
	v.body = num(r, "body") or_return
	return v, nil
}

// The two payloads of the model in canonical form.
payload_text :: proc(body: i64) -> string {
	return fmt.tprintf(`{{"value":%d,"z":0}}`, body)
}

// What a put authors: the same payload with its fields in the other order on
// every second write, brought to canonical form by production.
authored_payload :: proc(body, write: i64) -> string {
	source := payload_text(body) if write % 2 == 1 else fmt.tprintf(`{{"z":0,"value":%d}}`, body)
	value, ok := policy.parse(source, context.temp_allocator)
	if !ok {
		return ""
	}
	return policy.canonical(value, context.temp_allocator)
}

// The revision a model number stands for, built here from the content it names
// and not by the put under test. Exchange revisions are sequences below 1000.
revision_of :: proc(code: i64) -> policy.Revision {
	if code == 0 {
		return {}
	}
	if code < 1000 {
		return policy.exchange_revision(code)
	}
	content := code - 1000
	slot := int(content % 8 / 2)
	fetched := policy.format_ms(content / 8 * 1000, context.temp_allocator)
	document := fmt.tprintf(`{{"fetchedAt":"%s","key":"%s","payload":%s}}`, fetched, KEYS[slot], payload_text(content % 2))
	return policy.content_revision(SCOPES[slot], document)
}

row_text :: proc(r: Row, a: mem.Allocator) -> string {
	rev := r.rev
	// Only the zero revision is shortened: one left in an absent row is compared.
	return fmt.aprintf("%v/%s/%d/%d/%v", r.live, "-" if rev == (policy.Revision{}) else string(rev[:]), r.fetched, r.seq, r.prot, allocator = a)
}

rows_text :: proc(rows: [4]Row, a: mem.Allocator) -> string {
	parts: [4]string
	for r, i in rows {
		parts[i] = row_text(r, a)
	}
	return strings.join(parts[:], ",", a)
}

state_text :: proc(s: State, a: mem.Allocator) -> string {
	return fmt.aprintf(
		"%s ttl=%d cap=%d seq=%d clock=%d locked=%v staged=%v/%d/%d/%v txn=%s/%d/%d/%v/%d seq=%d %s",
		rows_text(s.rows, a),
		s.ttl, s.cap, s.seq, s.clock, s.locked,
		s.staged.act, s.staged.slot, s.staged.fetched, s.staged.prot,
		PHASES[s.txn.phase], s.txn.slot, s.txn.fetched, s.txn.prot, s.txn.body, s.txn.seq,
		rows_text(s.txn.rows, a),
		allocator = a,
	)
}

decode_rows :: proc(value: q.Value) -> (out: [4]Row, err: q.Decode_Error) {
	rows := q.expect_list(value) or_return
	if len(rows) != 4 {
		return {}, bad("expected four rows")
	}
	for item, i in rows {
		x := q.expect_record(item) or_return
		q.require_exact_fields(x, {"live", "rev", "fetched", "seq", "prot"}) or_return
		out[i].live = q.expect_bool(q.field_value(x, "live")) or_return
		rev := num(x, "rev") or_return
		out[i].rev = revision_of(rev)
		out[i].fetched = num(x, "fetched") or_return
		out[i].seq = num(x, "seq") or_return
		out[i].prot = q.expect_bool(q.field_value(x, "prot")) or_return
	}
	return out, nil
}

decode_txn :: proc(value: q.Value) -> (out: Txn, err: q.Decode_Error) {
	r := q.expect_record(value) or_return
	q.require_exact_fields(r, {"phase", "slot", "fetched", "prot", "body", "rows", "seq"}) or_return
	name := q.expect_string(q.field_value(r, "phase")) or_return
	known := false
	for text, phase in PHASES {
		if text == name {
			out.phase, known = phase, true
		}
	}
	if !known {
		return {}, bad("unknown transaction phase")
	}
	slot := num(r, "slot") or_return
	out.slot = int(slot)
	out.fetched = num(r, "fetched") or_return
	prot := num(r, "prot") or_return
	out.prot = prot == 1
	out.body = num(r, "body") or_return
	out.rows = decode_rows(q.field_value(r, "rows")) or_return
	out.seq = num(r, "seq") or_return
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"rows", "ttl", "cap", "seq", "clock", "locked", "staged", "txn"}) or_return
	s: State
	s.rows = decode_rows(q.field_value(r, "rows")) or_return
	s.ttl = num(r, "ttl") or_return
	s.cap = num(r, "cap") or_return
	s.seq = num(r, "seq") or_return
	s.clock = num(r, "clock") or_return
	s.locked = q.expect_bool(q.field_value(r, "locked")) or_return
	st := q.expect_record(q.field_value(r, "staged")) or_return
	q.require_exact_fields(st, {"act", "slot", "fetched", "prot"}) or_return
	s.staged.act = q.expect_bool(q.field_value(st, "act")) or_return
	slot := num(st, "slot") or_return
	s.staged.slot = int(slot)
	s.staged.fetched = num(st, "fetched") or_return
	prot := num(st, "prot") or_return
	s.staged.prot = prot == 1
	s.txn = decode_txn(q.field_value(r, "txn")) or_return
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

write :: proc(s: ^State, slot: int, rev: policy.Revision, fetched: i64, prot: bool) {
	old := s.rows[slot]
	s.seq += 1
	s.rows[slot] = {true, rev, fetched, s.seq, prot || (old.live && old.prot)}
}

check :: proc(row: Row, expected: i64, missing_is_noop: bool) -> policy.Check {
	current, wanted := row.rev, revision_of(expected)
	return policy.check_revision(row.live, string(current[:]), string(wanted[:]), missing_is_noop)
}

admissible :: proc(s: ^State, fetched: i64) -> bool {
	return policy.fetched_admissible(fetched * 1000, s.clock * 1000, s.ttl)
}

// Each operation works on a candidate. The production publication decision
// says whether the candidate replaces the durable state.
store_row :: proc(s: ^State, slot: int, fetched: i64, prot: bool, body: i64) -> (string, bool) {
	if !admissible(s, fetched) {
		return "Invalid", true
	}
	old := s.rows[slot]
	if old.live && !policy.replaces(old.fetched, fetched) {
		return "Invalid", true
	}
	expire(s)
	// The production put revision, from the inputs alone.
	revision := policy.put_revision(SCOPES[slot], KEYS[slot], fetched * 1000, authored_payload(body, s.seq + 1), s.seq + 1)
	write(s, slot, revision, fetched, prot)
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
		status, failed = store_row(s, a.slot, a.fetched, a.prot == 1, a.body)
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
		current, wanted := row.rev, revision_of(a.rev)
		if !policy.check_exchange(live, string(current[:]), a.rev != 0, string(wanted[:])) {
			return "Conflict", true, true
		}
		expire(s)
		kept: i64 = 1 if live && row.prot else 0
		if !policy.protected_fits(protected_count(s), kept, 1, s.cap) {
			return "Capacity", true, true
		}
		write(s, a.slot, policy.exchange_revision(s.seq + 1), a.fetched, false)
		if !evict(s) {
			return "Capacity", true, true
		}
		status = "Exchanged"
	case "import":
		for slot in 1 ..= 2 {
			s.rows[slot] = {true, revision_of(1000 + s.clock * 8 + i64(slot) * 2), s.clock, 0, false}
		}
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

// The transaction steps. A candidate is published only by the production commit
// decision, or by the model's say that a lost COMMIT had landed.
apply_transaction :: proc(s: ^Sim, a: Action) -> (status: string) {
	st := &s.state
	switch a.op {
	case "begin":
		if st.txn.phase != .Idle {
			return "Noop"
		}
		st.txn = {phase = .Begun, slot = a.slot, fetched = a.fetched, prot = a.prot == 1, body = a.body}
		return "Begun"
	case "apply":
		if st.txn.phase != .Begun {
			return "Noop"
		}
		candidate := st^
		outcome, failed := store_row(&candidate, st.txn.slot, st.txn.fetched, st.txn.prot, st.txn.body)
		if failed {
			st.txn = {}
			return outcome
		}
		st.txn.phase, st.txn.rows, st.txn.seq = .Applied, candidate.rows, candidate.seq
		return "Applied"
	case "refuse":
		if st.txn.phase != .Applied {
			return "Noop"
		}
		// A refused COMMIT is a failed operation.
		if policy.commit_allowed(true) {
			st.rows, st.seq = st.txn.rows, st.txn.seq
		}
		st.txn.phase = .Refused
		return "Refused"
	case "rollback":
		if st.txn.phase != .Refused {
			return "Noop"
		}
		st.txn = {phase = .Closed}
		return "RolledBack"
	case "lose":
		if st.txn.phase != .Applied {
			return "Noop"
		}
		if a.other == 1 {
			st.rows, st.seq = st.txn.rows, st.txn.seq
		}
		st.txn = {phase = .Lost}
		return "Ambiguous"
	}
	if st.txn.phase != .Closed && st.txn.phase != .Lost {
		return "Noop"
	}
	st.txn = {}
	return "Reopened"
}

apply_init :: proc(s: ^Sim, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	runs += 1
	s^ = {}
	s.state.ttl, s.state.cap, s.state.clock = 3, 3, 1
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
		st.txn = {}
		s.status = "Crashed"
	case:
		if st.locked {
			s.status = "Busy"
			return true
		}
		switch a.op {
		case "begin", "apply", "refuse", "rollback", "lose", "reopen":
			s.status = apply_transaction(s, a)
			return true
		}
		if st.txn.phase == .Begun || st.txn.phase == .Applied || st.txn.phase == .Refused {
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
			return publish(s, Action{op = "store", slot = intent.slot, fetched = intent.fetched, prot = 1 if intent.prot else 0, body = 0})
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
