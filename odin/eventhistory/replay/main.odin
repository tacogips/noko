package main

// ITF replay runner for odin/eventhistory/model.qnt.
//
// Trace text is untrusted data. Every name is checked against the model
// alphabet and every list is bounded. The runner rebuilds each state from the
// recorded inputs through the public production policy: limit and status
// admission, kind matching, the tail window, reply ordering, outcome mapping
// and the publication decision. Expected state is decoded separately, compared
// and never written into the runner state.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"

CAP :: 8

STATE_VARS := [?]string{"inp", "data", "st"}
INP_FIELDS := [?]string{"act", "op", "status", "limit", "wanted"}
DATA_FIELDS := [?]string{"present", "records", "replies"}
ENTRY_FIELDS := [?]string{"id", "rid", "source", "event", "rule", "envelopeEvent", "kind", "sound"}
REPLY_FIELDS := [?]string{"id", "created", "rowid", "outcome", "sound"}
ST_FIELDS := [?]string{"phase", "op", "status", "limit", "wanted", "cursor", "window", "out", "replyIds", "replyStates", "stable", "err", "vis"}

ACTS := [?]string{"init", "request", "begin", "scan", "finish", "replace", "publish", "reset"}
OPS := [?]string{"none", "list", "replies", "exact"}
STATUSES := [?]string{"any", "dispatched", "skipped", "failed", "bogus"}
IDS := [?]string{"target", "other"}
WANTED := [?]string{"", "target", "missing"}
SOURCES := [?]string{"source", "different"}
EVENTS := [?]string{"event", "different"}
RULES := [?]string{"rule"}
KINDS := [?]string{"dispatched", "skipped", "failed"}
OUTCOMES := [?]string{"pending", "delivered", "rejected", "no_effect", "uncertain", "mystery"}
PHASES := [?]string{"idle", "admitted", "scanning", "complete", "published", "refused"}
ERRORS := [?]string{"none", "limit", "status", "missing", "invalid", "changed", "not_found", "conflict"}
STATES := [?]string{"claimed", "delivered", "rejected", "dispatch_started"}

Entry :: struct {
	id:    int,
	rid, source, event, rule, envelope_event, kind: string,
	sound: bool,
}

Reply :: struct {
	id, created, rowid: int,
	outcome:            string,
	sound:              bool,
}

Data :: struct {
	present:    bool,
	nrec, nrep: int,
	records:    [CAP]Entry,
	replies:    [CAP]Reply,
}

Action :: struct {
	act, op, status, wanted: string,
	limit:           int,
	data:            Data,
}

Ids :: struct {
	n: int,
	v: [CAP]int,
}

Obs :: struct {
	phase, op, status, wanted, err:    string,
	limit, cursor:             int,
	stable:                    bool,
	window, out, ids, vis:     Ids,
	nstates:                   int,
	states:                    [CAP]string,
}

State :: struct {
	obs:  Obs,
	data: Data,
	win:  Window_State,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// The matching static string, so that no state refers to trace memory.
word :: proc(v: q.Value, alphabet: []string) -> (out: string, err: q.Decode_Error) {
	s := q.expect_string(v) or_return
	for a in alphabet {
		if a == s {return a, nil}
	}
	return "", fault("string outside the model alphabet")
}

number :: proc(v: q.Value, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

record :: proc(v: q.Value, names: []string) -> (r: q.Record, err: q.Decode_Error) {
	r = q.expect_record(v) or_return
	q.require_exact_fields(r, names) or_return
	return r, nil
}

bounded :: proc(v: q.Value) -> (l: q.List, err: q.Decode_Error) {
	l = q.expect_list(v) or_return
	if len(l) > CAP {return nil, fault("list too long")}
	return l, nil
}

decode_data :: proc(v: q.Value) -> (d: Data, err: q.Decode_Error) {
	r := record(v, DATA_FIELDS[:]) or_return
	d.present = q.expect_bool(q.field_value(r, "present")) or_return
	records := bounded(q.field_value(r, "records")) or_return
	d.nrec = len(records)
	for item_value, i in records {
		e := record(item_value, ENTRY_FIELDS[:]) or_return
		d.records[i].id = number(q.field_value(e, "id"), i + 1, i + 1) or_return
		d.records[i].rid = word(q.field_value(e, "rid"), IDS[:]) or_return
		d.records[i].source = word(q.field_value(e, "source"), SOURCES[:]) or_return
		d.records[i].event = word(q.field_value(e, "event"), EVENTS[:]) or_return
		d.records[i].rule = word(q.field_value(e, "rule"), RULES[:]) or_return
		d.records[i].envelope_event = word(q.field_value(e, "envelopeEvent"), EVENTS[:]) or_return
		d.records[i].kind = word(q.field_value(e, "kind"), KINDS[:]) or_return
		d.records[i].sound = q.expect_bool(q.field_value(e, "sound")) or_return
	}
	replies := bounded(q.field_value(r, "replies")) or_return
	d.nrep = len(replies)
	for item_value, i in replies {
		e := record(item_value, REPLY_FIELDS[:]) or_return
		d.replies[i].id = number(q.field_value(e, "id"), i + 1, i + 1) or_return
		d.replies[i].created = number(q.field_value(e, "created"), 0, 100) or_return
		d.replies[i].rowid = number(q.field_value(e, "rowid"), 1, 100) or_return
		d.replies[i].outcome = word(q.field_value(e, "outcome"), OUTCOMES[:]) or_return
		d.replies[i].sound = q.expect_bool(q.field_value(e, "sound")) or_return
	}
	return d, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := record(q.field_value(row, "inp"), INP_FIELDS[:]) or_return
	r.act = word(q.field_value(inp, "act"), ACTS[:]) or_return
	r.op = word(q.field_value(inp, "op"), OPS[:]) or_return
	r.status = word(q.field_value(inp, "status"), STATUSES[:]) or_return
	r.limit = number(q.field_value(inp, "limit"), 0, 1001) or_return
	if r.limit > 3 && r.limit <= 1000 {return r, fault("limit outside the model alphabet")}
	r.wanted = word(q.field_value(inp, "wanted"), WANTED[:]) or_return
	if r.act == "request" {
		if r.op == "none" || (r.op == "exact" ? r.wanted == "" || r.limit != 1 || r.status != "any" : r.wanted != "") {
			return r, fault("invalid request input")
		}
	} else if r.op != "none" || r.status != "any" || r.limit != 0 || r.wanted != "" {
		return r, fault("unexpected action input")
	}
	r.data = decode_data(q.field_value(row, "data")) or_return
	return r, nil
}

decode_ids :: proc(v: q.Value) -> (ids: Ids, err: q.Decode_Error) {
	l := bounded(v) or_return
	ids.n = len(l)
	for x, i in l {
		ids.v[i] = number(x, 1, CAP) or_return
	}
	return ids, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (o: Obs, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := record(q.field_value(row, "st"), ST_FIELDS[:]) or_return
	o.phase = word(q.field_value(st, "phase"), PHASES[:]) or_return
	o.op = word(q.field_value(st, "op"), OPS[:]) or_return
	o.status = word(q.field_value(st, "status"), STATUSES[:]) or_return
	o.wanted = word(q.field_value(st, "wanted"), WANTED[:]) or_return
	o.err = word(q.field_value(st, "err"), ERRORS[:]) or_return
	o.limit = number(q.field_value(st, "limit"), 0, 1001) or_return
	o.cursor = number(q.field_value(st, "cursor"), 0, CAP) or_return
	o.stable = q.expect_bool(q.field_value(st, "stable")) or_return
	o.window = decode_ids(q.field_value(st, "window")) or_return
	o.out = decode_ids(q.field_value(st, "out")) or_return
	o.ids = decode_ids(q.field_value(st, "replyIds")) or_return
	o.vis = decode_ids(q.field_value(st, "vis")) or_return
	states := bounded(q.field_value(st, "replyStates")) or_return
	o.nstates = len(states)
	for x, i in states {
		o.states[i] = word(x, STATES[:]) or_return
	}
	return o, nil
}

initial :: proc() -> Obs {
	return Obs{phase = "idle", op = "none", status = "any", err = "none", stable = true}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.act != "init" || a.data != (Data{}) {return false}
	s^ = {}
	s.obs = initial()
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.act != "request" && a.data != (a.act == "reset" ? Data{} : s.data) {return false}
	switch a.act {
	case "request":
		if s.obs.phase != "idle" {return false}
		s.data = a.data
		request(s, a.op, a.status, a.limit, a.wanted)
	case "begin":
		if s.obs.phase != "admitted" {return false}
		begin(s)
	case "scan":
		if s.obs.phase != "scanning" || s.obs.cursor >= total(s) {return false}
		if s.obs.op == "exact" {
			scan_exact(s, s.data.records[s.obs.cursor])
		} else if s.obs.op == "list" {
			scan_entry(s, s.data.records[s.obs.cursor])
		} else {
			scan_reply(s, s.data.replies[s.obs.cursor])
		}
	case "finish":
		if s.obs.phase != "scanning" || s.obs.cursor != total(s) {return false}
		finish(s)
	case "replace":
		if s.obs.phase != "scanning" && s.obs.phase != "complete" {return false}
		s.obs.stable = false
	case "publish":
		if s.obs.phase != "complete" {return false}
		publish(s)
	case "reset":
		if s.obs.phase != "published" && s.obs.phase != "refused" {return false}
		s^ = {}
		s.obs = initial()
	case:
		return false
	}
	return true
}

ids_text :: proc(x: Ids) -> string {
	v := x
	return fmt.tprint(v.v[:v.n])
}

compare :: proc(s: ^State, expected: Obs, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a, e := s.obs, expected
	ok := q.check_field(diffs, "phase", e.phase, a.phase)
	ok = q.check_field(diffs, "op", e.op, a.op) && ok
	ok = q.check_field(diffs, "status", e.status, a.status) && ok
	ok = q.check_field(diffs, "wanted", e.wanted, a.wanted) && ok
	ok = q.check_field(diffs, "err", e.err, a.err) && ok
	ok = q.check_field(diffs, "limit", e.limit, a.limit) && ok
	ok = q.check_field(diffs, "cursor", e.cursor, a.cursor) && ok
	ok = q.check_field(diffs, "stable", e.stable, a.stable) && ok
	ok = q.check_field(diffs, "window", ids_text(e.window), ids_text(a.window)) && ok
	ok = q.check_field(diffs, "out", ids_text(e.out), ids_text(a.out)) && ok
	ok = q.check_field(diffs, "replyIds", ids_text(e.ids), ids_text(a.ids)) && ok
	ok = q.check_field(diffs, "vis", ids_text(e.vis), ids_text(a.vis)) && ok
	wanted, actual := e.states, a.states
	ok = q.check_field(diffs, "replyStates", fmt.tprint(wanted[:e.nstates]), fmt.tprint(actual[:a.nstates])) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.act
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Obs, Action) {
		name            = "event_history",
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
