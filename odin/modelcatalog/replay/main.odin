package main

// ITF replay of odin/modelcatalog/model.qnt through the public production
// decisions of odin/providers and odin/modelcatalog. Inputs come from `inp`,
// expected observables from `s`. Nothing expected is copied into the runner
// state. A reopen keeps the snapshots, because the pure packages hold no
// process state.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import pv "../../providers"
import mc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"x", "y", "reason", "sel"}
OWNER_FIELDS := [?]string{"rev", "a", "b", "g", "va", "vb", "vg", "rows"}
REG_FIELDS := [?]string{"on", "driver", "custom", "obs", "title"}
ROW_FIELDS := [?]string{"d", "m", "t", "e"}
INP_FIELDS := [?]string{"op", "n", "id", "driver", "ms", "hasm", "ex", "st", "f", "m", "lab", "g"}

Codes :: struct {
	n: int,
	v: [8]i64,
}

Row :: struct {
	d, m, t, e: i64,
}

Rows :: struct {
	n: int,
	v: [16]Row,
}

Action :: struct {
	op:                      string,
	n, id, driver, ex, st:   i64,
	f, m:                    i64,
	ms:                      Codes,
	hasm:                    bool,
	lab:                     i64,
	grant:                   bool,
}

Reg :: struct {
	on:          bool,
	driver, obs: i64,
	custom:      Codes,
	title:       i64,
}

Owner :: struct {
	rev:        i64,
	a, b, g:    Reg,
	va, vb, vg: Codes,
	rows:       Rows,
}

Expected :: struct {
	x, y:   Owner,
	reason: string,
	sel:    Rows,
}

State :: struct {
	initialized: bool,
	reason:      string,
	sel:         Rows,
}

// Snapshots are large, so they live in static storage. Index 0 stays blank.
heads: [3]pv.Snapshot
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
	for entry, i in l {
		out.v[i] = ranged(entry, 0, 99, "code outside the model alphabet") or_return
	}
	out.n = len(l)
	return
}

decode_rows :: proc(v: q.Value) -> (out: Rows, err: q.Decode_Error) {
	l := q.expect_list(v) or_return
	if len(l) > len(out.v) {return out, fault("too many rows")}
	for entry, i in l {
		row := q.expect_record(entry) or_return
		q.require_exact_fields(row, ROW_FIELDS[:]) or_return
		out.v[i].d = ranged(q.field_value(row, "d"), 1, 4, "d") or_return
		out.v[i].m = ranged(q.field_value(row, "m"), 1, 9, "m") or_return
		out.v[i].t = ranged(q.field_value(row, "t"), 1, 3, "t") or_return
		out.v[i].e = ranged(q.field_value(row, "e"), 0, 1, "e") or_return
	}
	out.n = len(l)
	return
}

decode_reg :: proc(v: q.Value) -> (r: Reg, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, REG_FIELDS[:]) or_return
	r.on = q.expect_bool(q.field_value(row, "on")) or_return
	r.driver = ranged(q.field_value(row, "driver"), 0, 4, "driver") or_return
	r.obs = ranged(q.field_value(row, "obs"), 0, 4, "obs") or_return
	r.custom = codes(q.field_value(row, "custom")) or_return
	r.title = ranged(q.field_value(row, "title"), 0, 2, "title") or_return
	return
}

decode_owner :: proc(v: q.Value) -> (o: Owner, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, OWNER_FIELDS[:]) or_return
	o.rev = ranged(q.field_value(row, "rev"), 0, 1 << 30, "rev") or_return
	o.a = decode_reg(q.field_value(row, "a")) or_return
	o.b = decode_reg(q.field_value(row, "b")) or_return
	o.g = decode_reg(q.field_value(row, "g")) or_return
	o.va = codes(q.field_value(row, "va")) or_return
	o.vb = codes(q.field_value(row, "vb")) or_return
	o.vg = codes(q.field_value(row, "vg")) or_return
	o.rows = decode_rows(q.field_value(row, "rows")) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.n = ranged(q.field_value(inp, "n"), 0, 2, "n") or_return
	act.id = ranged(q.field_value(inp, "id"), 0, 3, "id") or_return
	act.driver = ranged(q.field_value(inp, "driver"), 0, 4, "driver") or_return
	act.ex = ranged(q.field_value(inp, "ex"), 0, 1 << 30, "ex") or_return
	act.st = ranged(q.field_value(inp, "st"), 0, 4, "st") or_return
	act.f = ranged(q.field_value(inp, "f"), 0, 10, "f") or_return
	act.m = ranged(q.field_value(inp, "m"), 0, 9, "m") or_return
	act.ms = codes(q.field_value(inp, "ms")) or_return
	act.hasm = q.expect_bool(q.field_value(inp, "hasm")) or_return
	act.lab = ranged(q.field_value(inp, "lab"), 0, 3, "lab") or_return
	act.grant = q.expect_bool(q.field_value(inp, "g")) or_return
	switch act.op {
	case "start", "list", "show", "reopen":
	case "add", "update", "save", "remove", "refresh":
		if act.n == 0 {return act, fault("the anonymous owner never writes")}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.x = decode_owner(q.field_value(st, "x")) or_return
	e.y = decode_owner(q.field_value(st, "y")) or_return
	e.reason = q.expect_string(q.field_value(st, "reason")) or_return
	e.sel = decode_rows(q.field_value(st, "sel")) or_return
	return
}

id_name :: proc(id: i64) -> string {
	switch id {
	case 1: return "alpha"
	case 2: return "beta"
	case 3: return "gamma"
	}
	return ""
}

driver_of :: proc(code: i64) -> pv.Driver {
	switch code {
	case 1: return .Antigravity
	case 2: return .Claude_Code
	case 3: return .Codex
	case 4: return .OpenAI
	}
	return .None
}

driver_code :: proc(d: pv.Driver) -> i64 {
	for code in ([]i64{1, 2, 3, 4}) {
		if driver_of(code) == d {return code}
	}
	return 0
}

// The defaults the replay host supplies, as cmd/noko does from its config. The
// spellings keep the byte order of the model's codes.
CLAUDE_DEFAULT :: "b-fake-claude-default"
AGY_DEFAULT :: "c-fake-agy-default"
CODEX_DEFAULT :: "d-fake-codex-default"

model_name :: proc(code: i64) -> string {
	switch code {
	case 1: return "a"
	case 2: return CLAUDE_DEFAULT
	case 3: return AGY_DEFAULT
	case 5: return CODEX_DEFAULT
	case 7: return "absent-model"
	case 9: return "z"
	}
	return ""
}

model_code :: proc(name: string) -> i64 {
	for code in ([]i64{1, 2, 3, 5, 9}) {
		if model_name(code) == name {return code}
	}
	return -1
}

// Label 3 is blank, which production refuses.
label_name :: proc(code: i64) -> string {
	switch code {
	case 1: return "label-one"
	case 2: return "label-two"
	case 3: return "  "
	}
	return ""
}

label_code :: proc(name: string) -> i64 {
	for code in ([]i64{0, 1, 2}) {
		if label_name(code) == name {return code}
	}
	return -1
}

filter_of :: proc(f: i64) -> mc.Filter {
	switch f {
	case 1, 2, 3, 4: return {true, pv.driver_id(driver_of(f))}
	case 5, 6, 7: return {true, id_name(f - 4)}
	case 8: return {true, ""}
	case 9: return {true, "absent"}
	case 10: return {true, "cursor"}
	}
	return {}
}

row_of :: proc(e: ^mc.Entry) -> Row {
	tags: i64
	if .Default in e.sources {tags += 1}
	if .Custom in e.sources {tags += 2}
	return Row{driver_code(e.backend), model_code(e.id), tags, i64(e.effort_count)}
}

push :: proc(rows: ^Rows, row: Row) {
	if rows.n < len(rows.v) {
		rows.v[rows.n] = row
		rows.n += 1
	}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	// The model orders rows by code, so the names must order the same way.
	names := [5]string{model_name(1), model_name(2), model_name(3), model_name(5), model_name(9)}
	for i in 1 ..< len(names) {
		if !(names[i - 1] < names[i]) {return false}
	}
	heads = {}
	for &head in heads {
		head.defaults[.Claude_Code], _ = pv.text_make(CLAUDE_DEFAULT)
		head.defaults[.Antigravity], _ = pv.text_make(AGY_DEFAULT)
		head.defaults[.Codex], _ = pv.text_make(CODEX_DEFAULT)
	}
	s^ = State{initialized = true, reason = "ok"}
	return true
}

read_step :: proc(s: ^State, act: Action) -> bool {
	head := &heads[act.n]
	f := act.op == "list" ? filter_of(act.f) : mc.Filter{}
	storage, rows, r := mc.catalog(head, f)
	defer delete(storage)
	s.sel = {}
	s.reason = mc.reason_text(r)
	if r != .None {return r != .Memory && r != .Too_Many}
	if act.op == "list" {
		for &e in rows {push(&s.sel, row_of(&e))}
		return true
	}
	i := mc.show_index(rows, model_name(act.m))
	if i < 0 {
		s.reason = mc.reason_text(.Model_Unknown)
	} else {
		push(&s.sel, row_of(&rows[i]))
	}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	switch act.op {
	case "reopen":
		s.reason = "ok"
		s.sel = {}
		return true
	case "list", "show":
		return read_step(s, act)
	}
	head := &heads[act.n]
	cmd: pv.Command
	cmd.expected = u64(act.ex)
	cmd.id, _ = pv.text_make(id_name(act.id))
	cmd.grant = {.Add, .Update, .Refresh, .Remove}
	cmd.driver = driver_of(act.driver)
	switch act.op {
	case "add": cmd.op = .Add
	case "update": cmd.op = .Update
	case "save":
		cmd.op = .Update
		cmd.keep_driver = true
		if act.lab != 0 {
			cmd.has_label = true
			cmd.label, _ = pv.text_make(label_name(act.lab))
		}
	case "remove": cmd.op = .Remove
	case "refresh": cmd.op = .Refresh
	case: return false
	}
	// A denied request holds every write grant except the one it needs.
	if !act.grant {cmd.grant -= {cmd.op}}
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
	s.sel = {}
	return true
}

observe_reg :: proc(s: ^pv.Snapshot, id: string) -> (r: Reg, view: Codes) {
	i := pv.find_registration(s, id)
	if i < 0 {return}
	reg := &s.regs[i]
	r.on = true
	r.driver = driver_code(reg.driver)
	for k in 0 ..< min(reg.custom.count, len(r.custom.v)) {
		r.custom.v[k] = model_code(pv.text_of(&reg.custom.items[k]))
	}
	r.custom.n = reg.custom.count
	r.title = label_code(pv.text_of(&reg.label))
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

observe :: proc(s: ^pv.Snapshot) -> (o: Owner) {
	o.rev = i64(s.revision)
	o.a, o.va = observe_reg(s, "alpha")
	o.b, o.vb = observe_reg(s, "beta")
	o.g, o.vg = observe_reg(s, "gamma")
	storage, rows, r := mc.catalog(s, {})
	defer delete(storage)
	if r != .None {
		o.rows.n = -1
		return
	}
	for &e in rows {push(&o.rows, row_of(&e))}
	return
}

compare_owner :: proc(diffs: ^[dynamic]q.Field_Diff, names: [8]string, e, got: Owner) -> bool {
	ok := q.check_field(diffs, names[0], e.rev, got.rev)
	ok = q.check_field(diffs, names[1], e.a, got.a) && ok
	ok = q.check_field(diffs, names[2], e.b, got.b) && ok
	ok = q.check_field(diffs, names[3], e.g, got.g) && ok
	ok = q.check_field(diffs, names[4], e.va, got.va) && ok
	ok = q.check_field(diffs, names[5], e.vb, got.vb) && ok
	ok = q.check_field(diffs, names[6], e.vg, got.vg) && ok
	ok = q.check_field(diffs, names[7], e.rows, got.rows) && ok
	return ok
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := compare_owner(diffs, {"x.rev", "x.a", "x.b", "x.g", "x.va", "x.vb", "x.vg", "x.rows"}, e.x, observe(&heads[1]))
	ok = compare_owner(diffs, {"y.rev", "y.a", "y.b", "y.g", "y.va", "y.vb", "y.vg", "y.rows"}, e.y, observe(&heads[2])) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "sel", e.sel, s.sel) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "modelcatalog",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
