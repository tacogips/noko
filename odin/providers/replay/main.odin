package main

// ITF replay of odin/providers/model.qnt through the public production
// decisions. Inputs come from `inp`, expected observables from `s`. Nothing
// expected is copied into the runner state. A reopen keeps the two snapshots,
// because the pure package holds no process state.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import pv ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"x", "y", "reason"}
N_FIELDS := [?]string{"rev", "a", "b", "bobs", "va", "vb", "ord"}
R_FIELDS := [?]string{"on", "driver", "custom", "obs"}
INP_FIELDS := [?]string{"op", "n", "id", "driver", "ms", "hasm", "ex", "g", "st"}
CEILING :: 100

Codes :: struct {
	n: int,
	v: [8]i64,
}

Action :: struct {
	op:                    string,
	n, id, driver, ex, st: i64,
	ms:                    Codes,
	hasm, grant:           bool,
}

Reg :: struct {
	on:          bool,
	driver, obs: i64,
	custom:      Codes,
}

Namespace :: struct {
	rev, bobs:  i64,
	a, b:       Reg,
	va, vb:     Codes,
	ord:        Codes,
}

Expected :: struct {
	x, y:   Namespace,
	reason: string,
}

State :: struct {
	initialized: bool,
	reason:      string,
}

// Snapshots are large, so they live in static storage and allocate nothing.
heads: [2]pv.Snapshot
scratch: pv.Snapshot

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

codes :: proc(v: q.Value) -> (out: Codes, err: q.Decode_Error) {
	l := q.expect_list(v) or_return
	if len(l) > len(out.v) {return out, fault("list too long")}
	for item, i in l {
		out.v[i] = ranged(item, 0, 99, "code outside the model alphabet") or_return
	}
	out.n = len(l)
	return
}

decode_reg :: proc(v: q.Value) -> (r: Reg, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, R_FIELDS[:]) or_return
	r.on = q.expect_bool(q.field_value(row, "on")) or_return
	r.driver = ranged(q.field_value(row, "driver"), 0, 2, "driver") or_return
	r.obs = ranged(q.field_value(row, "obs"), 0, 4, "obs") or_return
	r.custom = codes(q.field_value(row, "custom")) or_return
	return
}

decode_namespace :: proc(v: q.Value) -> (n: Namespace, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, N_FIELDS[:]) or_return
	n.rev = ranged(q.field_value(row, "rev"), 0, CEILING, "rev") or_return
	n.bobs = ranged(q.field_value(row, "bobs"), 0, 4, "bobs") or_return
	n.a = decode_reg(q.field_value(row, "a")) or_return
	n.b = decode_reg(q.field_value(row, "b")) or_return
	n.va = codes(q.field_value(row, "va")) or_return
	n.vb = codes(q.field_value(row, "vb")) or_return
	n.ord = codes(q.field_value(row, "ord")) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.n = ranged(q.field_value(inp, "n"), 1, 2, "n") or_return
	act.id = ranged(q.field_value(inp, "id"), 0, 3, "id") or_return
	act.driver = ranged(q.field_value(inp, "driver"), 0, 2, "driver") or_return
	act.ex = ranged(q.field_value(inp, "ex"), 0, CEILING + 1, "ex") or_return
	act.st = ranged(q.field_value(inp, "st"), 0, 4, "st") or_return
	act.ms = codes(q.field_value(inp, "ms")) or_return
	act.hasm = q.expect_bool(q.field_value(inp, "hasm")) or_return
	act.grant = q.expect_bool(q.field_value(inp, "g")) or_return
	switch act.op {
	case "start", "add", "update", "remove", "refresh", "read", "reopen", "exhaust":
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.x = decode_namespace(q.field_value(st, "x")) or_return
	e.y = decode_namespace(q.field_value(st, "y")) or_return
	e.reason = q.expect_string(q.field_value(st, "reason")) or_return
	return
}

id_name :: proc(id: i64) -> string {
	switch id {
	case 1: return "alpha"
	case 2: return "beta"
	case 3: return "codex"
	}
	return ""
}

// The default the replay host supplies, as cmd/noko does from its config.
CODEX_DEFAULT :: "fake-codex-default"

model_name :: proc(code: i64) -> string {
	switch code {
	case 1: return "model-one"
	case 2: return "model-two"
	case 9: return CODEX_DEFAULT
	}
	return ""
}

model_code :: proc(name: string) -> i64 {
	for code in ([]i64{1, 2, 9}) {
		if model_name(code) == name {return code}
	}
	return -1
}

driver_of :: proc(code: i64) -> pv.Driver {
	switch code {
	case 1: return .Codex
	case 2: return .OpenAI
	}
	return .None
}

revision_of :: proc(model: i64) -> u64 {
	return model >= CEILING ? pv.MAX_REVISION : u64(model)
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	heads = {}
	for &head in heads {head.defaults[.Codex], _ = pv.text_make(CODEX_DEFAULT)}
	s^ = State{initialized = true, reason = "ok"}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	head := &heads[act.n - 1]
	switch act.op {
	case "reopen":
		s.reason = "ok"
		return true
	case "exhaust":
		head.revision = pv.MAX_REVISION
		s.reason = "ok"
		return true
	}
	cmd: pv.Command
	cmd.expected = revision_of(act.ex)
	cmd.id, _ = pv.text_make(id_name(act.id))
	switch act.op {
	case "add": cmd.op = .Add
	case "update": cmd.op = .Update
	case "remove": cmd.op = .Remove
	case "refresh": cmd.op = .Refresh
	case "read": cmd.op = .Show
	case: return false
	}
	// A denied request holds every grant except the one it needs.
	cmd.grant = {.List, .Show, .Add, .Update, .Refresh, .Remove}
	if !act.grant {cmd.grant -= {cmd.op}}
	cmd.driver = driver_of(act.driver)
	if act.hasm {
		cmd.has_custom = true
		codes_in := act.ms
		for code in codes_in.v[:codes_in.n] {
			if !pv.models_add(&cmd.custom, model_name(code)) {return false}
		}
	}
	reports: [pv.MAX_VIEW]pv.Observation
	if cmd.op == .Refresh {
		selected: [pv.MAX_VIEW]pv.Instance
		count := pv.selection(head, id_name(act.id), &selected)
		for i in 0 ..< count {
			id, _ := pv.text_make(selected[i].id)
			reports[i] = pv.Observation{id = id, driver = selected[i].driver, state = pv.Availability(act.st), at = 1}
		}
		cmd.reports = reports[:count]
	}
	reason := pv.decide(head, &cmd, &scratch)
	head^ = scratch
	s.reason = pv.reason_text(reason)
	return true
}

observe_reg :: proc(s: ^pv.Snapshot, id: string) -> (r: Reg, view: Codes) {
	i := pv.find_registration(s, id)
	if i < 0 {return}
	reg := &s.regs[i]
	r.on = true
	#partial switch reg.driver {
	case .Codex: r.driver = 1
	case .OpenAI: r.driver = 2
	}
	for k in 0 ..< reg.custom.count {
		if k < len(r.custom.v) {r.custom.v[k] = model_code(pv.text_of(&reg.custom.items[k]))}
	}
	r.custom.n = reg.custom.count
	v, ok := pv.find_view(s, id)
	if !ok {return}
	if v.obs != nil {r.obs = i64(v.obs.state)}
	models: [pv.MAX_VIEW_MODELS]pv.Model_View
	n := pv.instance_models(v, &models)
	for k in 0 ..< min(n, len(view.v)) {
		tags: i64
		if .Default in models[k].sources {tags += 1}
		if .Custom in models[k].sources {tags += 2}
		view.v[k] = model_code(models[k].id) * 10 + tags
	}
	view.n = n
	return
}

observe :: proc(s: ^pv.Snapshot) -> (n: Namespace) {
	n.rev = s.revision == pv.MAX_REVISION ? CEILING : i64(s.revision)
	n.a, n.va = observe_reg(s, "alpha")
	n.b, n.vb = observe_reg(s, "beta")
	if v, ok := pv.find_view(s, "codex"); ok && v.obs != nil {n.bobs = i64(v.obs.state)}
	// The order of registrations in the production view.
	for i in pv.BUILTIN_COUNT ..< pv.view_count(s) {
		id := pv.view_at(s, i).id
		if n.ord.n < len(n.ord.v) {
			n.ord.v[n.ord.n] = id == "alpha" ? 1 : 2
			n.ord.n += 1
		}
	}
	return
}

compare_namespace :: proc(diffs: ^[dynamic]q.Field_Diff, names: [7]string, e, got: Namespace) -> bool {
	ok := q.check_field(diffs, names[0], e.rev, got.rev)
	ok = q.check_field(diffs, names[1], e.a, got.a) && ok
	ok = q.check_field(diffs, names[2], e.b, got.b) && ok
	ok = q.check_field(diffs, names[3], e.bobs, got.bobs) && ok
	ok = q.check_field(diffs, names[4], e.va, got.va) && ok
	ok = q.check_field(diffs, names[5], e.vb, got.vb) && ok
	ok = q.check_field(diffs, names[6], e.ord, got.ord) && ok
	return ok
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := compare_namespace(diffs, {"x.rev", "x.a", "x.b", "x.bobs", "x.va", "x.vb", "x.ord"}, e.x, observe(&heads[0]))
	ok = compare_namespace(diffs, {"y.rev", "y.a", "y.b", "y.bobs", "y.va", "y.vb", "y.ord"}, e.y, observe(&heads[1])) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "providers",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
