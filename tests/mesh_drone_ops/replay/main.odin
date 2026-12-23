package main

// ITF replay of odin/meshserve/model.qnt against the production decisions
// proposal_decide and admit_serve. Actions come from the `inp` record. The
// replay applies each outcome as the store does and never copies an expected
// value into the actual state.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import rules "../../../odin/meshrules"
import serve "../../../odin/meshserve"
import wb "../../../odin/workboard"

IDS := [2]string{"p", "q"}
STATE_VARS := [?]string{"proposals", "decidedAs", "reply", "serveAdmitted", "inp"}
INP_FIELDS := [?]string{"op", "id", "decision", "at", "facts"}
FACT_FIELDS := [?]string{"configured", "role", "hasListen", "listenValidTailnet", "socketValid", "hasLocalBind", "localBindLoopback", "tailscaleLive"}
PROPOSAL_FIELDS := [?]string{"present", "status", "created", "continuations", "tokens"}

Action :: struct {
	op, id, decision: string,
	at:               i64,
	facts:            serve.Serve_Facts,
}

Row :: struct {
	present:               bool,
	status:                string,
	created:               i64,
	continuations, tokens: i64,
}

Expected :: struct {
	rows:     [2]Row,
	decided:  [2]string,
	reply:    string,
	admitted: bool,
}

Slot :: struct {
	present:               bool,
	record:                wb.Proposal_Record,
	continuations, tokens: i64,
	decided:               string,
}

State :: struct {
	started:  bool,
	slots:    [2]Slot,
	reply:    string,
	admitted: bool,
}

inits, steps: int

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

text_field :: proc(r: q.Record, name: string) -> (s: string, err: q.Decode_Error) {
	got, got_err := q.expect_string(q.field_value(r, name))
	if got_err != nil {
		return "", q.in_field(got_err, name)
	}
	return got, nil
}

bool_field :: proc(r: q.Record, name: string) -> (b: bool, err: q.Decode_Error) {
	got, got_err := q.expect_bool(q.field_value(r, name))
	if got_err != nil {
		return false, q.in_field(got_err, name)
	}
	return got, nil
}

int_field :: proc(r: q.Record, name: string) -> (x: i64, err: q.Decode_Error) {
	got, got_err := q.expect_int(q.field_value(r, name), i64)
	if got_err != nil {
		return 0, q.in_field(got_err, name)
	}
	if got < 0 || got > 1_000_000 {
		return 0, fault("outside the model alphabet")
	}
	return got, nil
}

decode_facts :: proc(v: q.Value) -> (f: serve.Serve_Facts, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, FACT_FIELDS[:]) or_return
	role_text := text_field(r, "role") or_return
	role, known := rules.role_parse(role_text)
	if !known {
		return f, fault("unknown role")
	}
	f.role = role
	f.configured = bool_field(r, "configured") or_return
	f.has_listen = bool_field(r, "hasListen") or_return
	f.listen_valid_tailnet = bool_field(r, "listenValidTailnet") or_return
	f.socket_valid = bool_field(r, "socketValid") or_return
	f.has_local_bind = bool_field(r, "hasLocalBind") or_return
	f.local_bind_loopback = bool_field(r, "localBindLoopback") or_return
	f.tailscale_live = bool_field(r, "tailscaleLive") or_return
	return f, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = text_field(inp, "op") or_return
	act.id = text_field(inp, "id") or_return
	act.decision = text_field(inp, "decision") or_return
	act.at = int_field(inp, "at") or_return
	act.facts = decode_facts(q.field_value(inp, "facts")) or_return
	return act, nil
}

id_index :: proc(key: q.Value) -> (k: int, err: q.Decode_Error) {
	name := q.expect_string(key) or_return
	for id, i in IDS {
		if id == name {
			return i, nil
		}
	}
	return 0, fault("unknown proposal")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.reply = text_field(row, "reply") or_return
	e.admitted = bool_field(row, "serveAdmitted") or_return
	rows := q.expect_map(q.field_value(row, "proposals")) or_return
	history := q.expect_map(q.field_value(row, "decidedAs")) or_return
	if len(rows) != len(IDS) || len(history) != len(IDS) {
		return e, fault("one entry per proposal is required")
	}
	for entry in rows {
		k := id_index(entry.key) or_return
		rec := q.expect_record(entry.value) or_return
		q.require_exact_fields(rec, PROPOSAL_FIELDS[:]) or_return
		n := &e.rows[k]
		n.present = bool_field(rec, "present") or_return
		n.status = text_field(rec, "status") or_return
		n.created = int_field(rec, "created") or_return
		n.continuations = int_field(rec, "continuations") or_return
		n.tokens = int_field(rec, "tokens") or_return
	}
	for entry in history {
		k := id_index(entry.key) or_return
		e.decided[k] = q.expect_string(entry.value) or_return
	}
	return e, nil
}

// Every stored string is a static enum or literal name.
decide :: proc(s: ^State, a: Action) -> bool {
	for id, i in IDS {
		if id != a.id {
			continue
		}
		slot := &s.slots[i]
		decision: wb.Proposal_Decision
		switch a.decision {
		case "approve": decision = .Approve
		case "reject": decision = .Reject
		case: return false
		}
		outcome := wb.proposal_decide(slot.present, slot.record, decision, a.at)
		if outcome.err == .None || outcome.err == .Expired {
			slot.record.status = outcome.next_status
		}
		if outcome.enqueue_continuation {
			slot.continuations += 1
		}
		if outcome.issue_token {
			slot.tokens += 1
		}
		if slot.decided == "" && slot.record.status != .Pending {
			slot.decided = reflect.enum_string(slot.record.status)
		}
		s.reply = reflect.enum_string(outcome.err)
		return true
	}
	return false
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "start" || s.started {
		return false
	}
	s.started = true
	s.reply = "None"
	inits += 1
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.started {
		return false
	}
	s.admitted = false
	switch a.op {
	case "seed":
		for id, i in IDS {
			if id == a.id {
				s.slots[i].present = true
				s.slots[i].record = {status = .Pending, created_at = a.at}
			}
		}
		s.reply = "None"
	case "decide":
		if !decide(s, a) {
			return false
		}
	case "serve":
		refusal := serve.admit_serve(a.facts)
		s.admitted = refusal == .None
		s.reply = reflect.enum_string(refusal)
	case:
		return false
	}
	steps += 1
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "reply", e.reply, s.reply)
	ok = q.check_field(diffs, "serveAdmitted", e.admitted, s.admitted) && ok
	for id, i in IDS {
		x, y := e.rows[i], s.slots[i]
		ok = q.check_field(diffs, fmt.tprintf("%s.present", id), x.present, y.present) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.status", id), x.status, reflect.enum_string(y.record.status)) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.created", id), x.created, y.record.created_at) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.continuations", id), x.continuations, y.continuations) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.tokens", id), x.tokens, y.tokens) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.decidedAs", id), e.decided[i], y.decided) && ok
	}
	return ok
}

// The state holds only values and static strings.
cleanup :: proc(s: ^State) {
	s^ = {}
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "meshserve",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	if inits == 0 || steps == 0 {
		os.exit(1)
	}
}
