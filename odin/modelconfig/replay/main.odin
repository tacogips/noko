package main

// ITF replay of odin/modelconfig/model.qnt through the public production
// procedures apply_listing, apply_user, resolve, render and parse. Trace text is
// untrusted: names decode to closed sets and integers are range checked. Inputs
// come from `inp`, expected observables from `s`.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import mc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"rev", "a", "b", "pa", "pb", "reason", "origin", "model"}
ENTRY_FIELDS := [?]string{"user", "fetched", "previous", "src", "list"}
PENDING_FIELDS := [?]string{"live", "list", "declared"}
INP_FIELDS := [?]string{"op", "r", "m", "list", "declared"}

MAXREV :: i64(1000)

Codes :: struct {
	n: int,
	v: [4]i64,
}

Entry :: struct {
	user, fetched, previous: i64,
	src:                     bool,
	list:                    Codes,
}

Action :: struct {
	op:          string,
	r, m, dcl:   i64,
	list:        Codes,
}

Expected :: struct {
	rev:    i64,
	a, b:   Entry,
	reason: string,
	origin: string,
	model:  i64,
}

Pending :: struct {
	live: bool,
	list: Codes,
	dcl:  i64,
}

State :: struct {
	initialized: bool,
	config:      mc.Config,
	pending:     [3]Pending,
	reason:      string,
	origin:      string,
	model:       i64,
}

// The whole run lives in one arena; nothing is freed per step.
storage: [4 * mem.Megabyte]u8
arena: mem.Arena

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

codes :: proc(v: q.Value) -> (out: Codes, err: q.Decode_Error) {
	l := q.expect_list(v) or_return
	if len(l) > len(out.v) {return out, fault("list too long")}
	for entry, i in l {
		out.v[i] = ranged(entry, 1, 4) or_return
	}
	out.n = len(l)
	return
}

decode_entry :: proc(v: q.Value) -> (e: Entry, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, ENTRY_FIELDS[:]) or_return
	e.user = ranged(q.field_value(row, "user"), 0, 4) or_return
	e.fetched = ranged(q.field_value(row, "fetched"), 0, 4) or_return
	e.previous = ranged(q.field_value(row, "previous"), 0, 4) or_return
	e.src = q.expect_bool(q.field_value(row, "src")) or_return
	e.list = codes(q.field_value(row, "list")) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	switch q.expect_string(q.field_value(inp, "op")) or_return {
	case "start": act.op = "start"
	case "fetch": act.op = "fetch"
	case "fail": act.op = "fail"
	case "commit": act.op = "commit"
	case "user": act.op = "user"
	case "resolve": act.op = "resolve"
	case "restart": act.op = "restart"
	case "exhaust": act.op = "exhaust"
	case: return {}, fault("unknown op")
	}
	act.r = ranged(q.field_value(inp, "r"), 0, 2) or_return
	act.m = ranged(q.field_value(inp, "m"), 0, 4) or_return
	act.dcl = ranged(q.field_value(inp, "declared"), 0, 4) or_return
	act.list = codes(q.field_value(inp, "list")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.rev = ranged(q.field_value(st, "rev"), 0, MAXREV) or_return
	e.a = decode_entry(q.field_value(st, "a")) or_return
	e.b = decode_entry(q.field_value(st, "b")) or_return
	switch q.expect_string(q.field_value(st, "reason")) or_return {
	case "ok": e.reason = "ok"
	case "fetch_failed": e.reason = "fetch_failed"
	case "empty": e.reason = "empty"
	case "bad_default": e.reason = "bad_default"
	case "bad_model": e.reason = "bad_model"
	case "exhausted": e.reason = "exhausted"
	case: return {}, fault("unknown reason")
	}
	switch q.expect_string(q.field_value(st, "origin")) or_return {
	case "": e.origin = ""
	case "explicit": e.origin = "explicit"
	case "user": e.origin = "user"
	case "fetched": e.origin = "fetched"
	case "none": e.origin = "none"
	case: return {}, fault("unknown origin")
	}
	e.model = ranged(q.field_value(st, "model"), 0, 4) or_return
	return
}

route_of :: proc(r: i64) -> mc.Route {
	return .Codex if r == 1 else .OpenAI
}

model_name :: proc(code: i64) -> string {
	switch code {
	case 1: return "fake-a"
	case 2: return "fake-b"
	case 3: return "vend/fake"
	case 4: return "fake-z"
	}
	return ""
}

model_code :: proc(name: string) -> i64 {
	for code in i64(1) ..= 4 {
		if model_name(code) == name {return code}
	}
	return 0 if name == "" else -1
}

reason_name :: proc(r: mc.Reason) -> string {
	#partial switch r {
	case .None: return "ok"
	case .Empty: return "empty"
	case .Bad_Default: return "bad_default"
	case .Bad_Model: return "bad_model"
	case .Exhausted: return "exhausted"
	}
	return "other"
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	mem.arena_init(&arena, storage[:])
	s^ = State{initialized = true, reason = "ok"}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	a := mem.arena_allocator(&arena)
	s.origin, s.model = "", 0
	switch act.op {
	case "fetch":
		s.pending[act.r] = {true, act.list, act.dcl}
		s.reason = "ok"
	case "fail":
		s.pending[act.r] = {}
		s.reason = "fetch_failed"
	case "commit":
		p := s.pending[act.r]
		if !p.live {return false}
		names, err := make([]string, p.list.n, a)
		if err != nil {return false}
		codes_in := p.list
		for i in 0 ..< p.list.n {
			names[i] = model_name(codes_in.v[i])
		}
		source := mc.Source.Codex_App_Server if act.r == 1 else mc.Source.Models_Dev
		next, why := mc.apply_listing(&s.config, route_of(act.r), {source = source, at = 1, declared = model_name(p.dcl), models = names})
		s.config = next
		s.reason = reason_name(why)
		s.pending[act.r] = {}
	case "user":
		next, why := mc.apply_user(&s.config, route_of(act.r), model_name(act.m))
		s.config = next
		s.reason = reason_name(why)
	case "resolve":
		got := mc.resolve(&s.config, route_of(act.r), model_name(act.m))
		switch got.origin {
		case .None: s.origin = "none"
		case .Explicit: s.origin = "explicit"
		case .User: s.origin = "user"
		case .Fetched: s.origin = "fetched"
		}
		s.model = model_code(got.model)
		s.reason = "ok"
	case "restart":
		s.pending = {}
		if s.config.revision > 0 {
			bytes, rw := mc.render(&s.config, a)
			if rw != .None {return false}
			back, pw := mc.parse(bytes, a)
			if pw != .None {return false}
			s.config = back
		}
		s.reason = "ok"
	case "exhaust":
		s.config.revision = mc.MAX_REVISION
		s.reason = "ok"
	case:
		return false
	}
	return true
}

observe_entry :: proc(e: mc.Entry) -> (out: Entry) {
	out.user = model_code(e.user)
	out.fetched = model_code(e.fetched)
	out.previous = model_code(e.previous)
	out.src = e.source != .None
	out.list.n = min(len(e.models), len(out.list.v))
	for i in 0 ..< out.list.n {
		out.list.v[i] = model_code(e.models[i])
	}
	return
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	rev := MAXREV if s.config.revision == mc.MAX_REVISION else i64(s.config.revision)
	ok := q.check_field(diffs, "rev", e.rev, rev)
	ok = q.check_field(diffs, "a", e.a, observe_entry(s.config.routes[.Codex])) && ok
	ok = q.check_field(diffs, "b", e.b, observe_entry(s.config.routes[.OpenAI])) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "origin", e.origin, s.origin) && ok
	ok = q.check_field(diffs, "model", e.model, s.model) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "modelconfig",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
