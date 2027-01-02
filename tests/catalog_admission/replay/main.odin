package main

// ITF replay runner for odin/catalog/admission.qnt. It lives in its own
// package and reaches production only through public decisions:
//   register, update, validate, reopen  catalog.compile_candidate_inputs under
//                                       planhost.definition_caps
//   run                                 the same definition decision, the
//                                       resolved instance compare, then
//                                       catalog.admit_selection under
//                                       planhost.runtime_caps
//   review                              planhost.open_inputs under
//                                       planhost.review_caps and
//                                       flowplan/local.review_shape_valid
// The runner only stores what a committed head would hold. Every status,
// head, identity, write count and issue count is compared with the trace
// after init and after every step. Nothing from the expected state is copied
// into the runner state. An issue means the decision would permit a launch.
// No process or driver exists here, so nothing can start.
//
// A mutant build is selected with -define:ADMISSION_MUTANT=NAME. It changes one
// decision input and must diverge from the trace.

import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import catalog "../../../odin/catalog"
import fp "../../../odin/flowplan"
import local "../../../odin/flowplan/local"
import ph "../../../odin/planhost"

MUTANT :: #config(ADMISSION_MUTANT, "")

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"seq", "writes", "issues", "status", "issued", "pk", "dep", "par", "hv", "rev", "inst", "pre"}
INP_FIELDS := [?]string{"op", "pk", "dep", "par", "vl", "deps", "grant"}

// The two permission IDs of the model: 1 is db and 2 is extra.
PERMISSIONS := [2]string{"db", "extra"}
// The two texts of the model. Value 1 has an equals sign and multibyte text.
VALUES := [3]string{"", "a=b é", "other"}

FLAT :: `{"format":"noko-plan-1","id":"t","entryStepId":"s",%s"nodes":[{"id":"seed","kind":"literal","text":%s}%s],"steps":[{"id":"s","nodeId":"seed"}%s],"transitions":[%s]%s}`
GATE :: `{"format":"noko-plan-1","id":"t","entryStepId":"seed","maxIssues":12,%s"nodes":[{"id":"origin","kind":"literal","text":%s},{"id":"ncheck","kind":"agent"},{"id":"njudge","kind":"agent"%s},{"id":"nedit","kind":"agent"},{"id":"nfinish","kind":"agent"}],"steps":[{"id":"seed","nodeId":"origin"},{"id":"check","nodeId":"ncheck","input":{"kind":"prefix","value":"check:"}},{"id":"judge","nodeId":"njudge","input":{"kind":"prefix","value":"judge:"}},{"id":"edit","nodeId":"nedit","input":{"kind":"prefix","value":"edit:"}},{"id":"finish","nodeId":"nfinish","input":{"kind":"prefix","value":"finish:"}}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"check"}},{"fromStepId":"check","target":{"kind":"local","toStepId":"judge"}},{"fromStepId":"judge","target":{"kind":"local","toStepId":"finish","equals":"approved"}},{"fromStepId":"judge","target":{"kind":"local","toStepId":"edit","otherwise":true}},{"fromStepId":"edit","target":{"kind":"local","toStepId":"check"}}]%s}`

// A plan of the model. Kinds 0 to 4 are compute, assistant, reviewer, gate and
// reviewer gate.
Spec :: struct {
	pk:       i64,
	dep, par: bool,
}

Action :: struct {
	op:    string,
	spec:  Spec,
	vl:    i64,
	deps:  [2]bool,
	grant: bool,
}

Expected :: struct {
	seq, writes, issues: i64,
	status:              string,
	issued:              bool,
	spec:                Spec,
	hv, rev, inst:       i64,
}

Seen :: struct {
	used:   bool,
	digest: [32]u8,
}

State :: struct {
	initialized:         bool,
	seq, writes, issues: i64,
	status:              string,
	issued:              bool,
	spec:                Spec,
	hv:                  i64,
	revision, instance:  [32]u8,
	revs:                [32]Seen,
	insts:               [96]Seen,
}

Input_Buf :: struct {
	pairs: [1]fp.Binding,
	deps:  [2]string,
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

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return act, q.in_field(e, "inp")
	}
	if e2 := q.require_exact_fields(inp, INP_FIELDS[:]); e2 != nil {
		return act, q.in_field(e2, "inp")
	}
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.spec.pk = ranged(q.field_value(inp, "pk"), 0, 4, "pk outside the model alphabet") or_return
	act.spec.dep = q.expect_bool(q.field_value(inp, "dep")) or_return
	act.spec.par = q.expect_bool(q.field_value(inp, "par")) or_return
	act.vl = ranged(q.field_value(inp, "vl"), 0, 2, "vl outside the model alphabet") or_return
	act.grant = q.expect_bool(q.field_value(inp, "grant")) or_return
	set := q.expect_set(q.field_value(inp, "deps")) or_return
	if len(set) > 2 {
		return act, fault("too many permissions")
	}
	for item in set {
		id := ranged(item, 1, 2, "permission outside the model alphabet") or_return
		act.deps[id - 1] = true
	}
	switch act.op {
	case "init", "register", "update", "validate", "reopen", "run", "review":
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.seq = ranged(q.field_value(st, "seq"), 0, 1000, "seq outside the model alphabet") or_return
	e.writes = ranged(q.field_value(st, "writes"), 0, 1000, "writes outside the model alphabet") or_return
	e.issues = ranged(q.field_value(st, "issues"), 0, 1000, "issues outside the model alphabet") or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	e.issued = q.expect_bool(q.field_value(st, "issued")) or_return
	e.spec.pk = ranged(q.field_value(st, "pk"), 0, 4, "pk outside the model alphabet") or_return
	e.spec.dep = q.expect_bool(q.field_value(st, "dep")) or_return
	e.spec.par = q.expect_bool(q.field_value(st, "par")) or_return
	e.hv = ranged(q.field_value(st, "hv"), 0, 2, "hv outside the model alphabet") or_return
	e.rev = ranged(q.field_value(st, "rev"), 0, 31, "rev outside the model alphabet") or_return
	e.inst = ranged(q.field_value(st, "inst"), 0, 95, "inst outside the model alphabet") or_return
	_ = ranged(q.field_value(st, "pre"), 0, 1 << 60, "pre outside the model alphabet") or_return
	return
}

// Substitute each %s of a template in order. Odin fmt treats the literal
// braces of JSON as format syntax and damages them, so fmt is not used.
fill :: proc(template: string, args: []string) -> string {
	b := strings.builder_make()
	rest := template
	for a in args {
		i := strings.index(rest, "%s")
		assert(i >= 0)
		strings.write_string(&b, rest[:i])
		strings.write_string(&b, a)
		rest = rest[i+2:]
	}
	assert(strings.index(rest, "%s") < 0)
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

// The workflow source of a plan of the model. The caller deletes it.
build_source :: proc(spec: Spec) -> string {
	requires := `"requires":["db"],` if spec.dep else ""
	text := `{"param":"p"}` if spec.par else `"hi"`
	params := `,"parameters":[{"name":"p","type":"text"}]` if spec.par else ""
	if spec.pk >= 3 {
		role := `,"role":"reviewer"` if spec.pk == 4 else ""
		return fill(GATE, {requires, text, role, params})
	}
	agent_node, agent_step, edge: string
	switch spec.pk {
	case 1:
		agent_node = `,{"id":"a","kind":"agent"}`
	case 2:
		agent_node = `,{"id":"a","kind":"agent","role":"reviewer"}`
	}
	if spec.pk > 0 {
		agent_step = `,{"id":"x","nodeId":"a"}`
		edge = `{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}`
	}
	return fill(FLAT, {requires, text, agent_node, agent_step, edge, params})
}

// Borrowed inputs for one operation. buf must outlive the returned view.
fill_inputs :: proc(buf: ^Input_Buf, spec: Spec, vl: i64, deps: [2]bool) -> ph.Inputs {
	value := vl
	granted := deps
	when MUTANT == "drop_binding" {
		value = 0
	}
	when MUTANT == "infer_dependency" {
		granted[0] = spec.dep
	}
	nb, nd := 0, 0
	if value != 0 {
		buf.pairs[0] = {"p", VALUES[value]}
		nb = 1
	}
	for allowed, i in granted {
		if allowed {
			buf.deps[nd] = PERMISSIONS[i]
			nd += 1
		}
	}
	return {bindings = buf.pairs[:nb], dependencies = buf.deps[:nd]}
}

// Map a flowplan diagnostic to the status vocabulary of the model. Anything
// outside the vocabulary becomes "other" and so diverges from every trace.
status_of :: proc(d: fp.Diagnostic) -> string {
	#partial switch d.code {
	case .None:
		return "ok"
	case .Missing_Binding, .Unknown_Binding, .Duplicate_Binding, .Invalid_Text, .Missing_Parameter:
		return "binding"
	case .Denied:
		#partial switch d.denial {
		case .Role:
			return "role"
		case .Agent:
			return "agent"
		case .Dependency:
			return "surplus" if d.at.root == .Caps else "dependency"
		}
	}
	return "other"
}

// Registration admission through the public candidate decision. The returned
// plan is owned by the caller, who releases it.
admit_definition :: proc(spec: Spec, vl: i64, deps: [2]bool) -> (fp.Plan, string) {
	src := build_source(spec)
	defer delete(src)
	buf: Input_Buf
	inputs := fill_inputs(&buf, spec, vl, deps)
	caps := ph.definition_caps()
	when MUTANT == "no_reviewer" {
		caps.roles = {.Compute, .Assistant}
	}
	plan, d, err := catalog.compile_candidate_inputs("t", transmute([]u8)src, inputs, caps, context.allocator)
	if err != .None {
		if d.code == .None {
			return nil, "other"
		}
		return nil, status_of(d)
	}
	return plan, "ok"
}

check_definition :: proc(spec: Spec, vl: i64, deps: [2]bool) -> string {
	plan, status := admit_definition(spec, vl, deps)
	if plan != nil {
		fp.release(&plan)
	}
	return status
}

// Admit and, on success, store what a committed head holds.
commit :: proc(st: ^State, act: Action) -> string {
	plan, status := admit_definition(act.spec, act.vl, act.deps)
	if plan == nil {
		return status
	}
	defer fp.release(&plan)
	summary, ok := fp.summary(&plan)
	if !ok {
		return "other"
	}
	st.spec = act.spec
	st.hv = act.vl
	st.revision = summary.revision
	st.instance = summary.instance
	st.seq += 1
	st.writes += 1
	return "ok"
}

decide_run :: proc(st: ^State, act: Action) -> (status: string, issue: bool) {
	if st.seq == 0 {
		return "missing", false
	}
	plan, first := admit_definition(st.spec, act.vl, act.deps)
	if plan == nil {
		return first, false
	}
	defer fp.release(&plan)
	summary, ok := fp.summary(&plan)
	if !ok {
		return "other", false
	}
	same := summary.instance == st.instance
	when MUTANT == "ignore_instance" {
		same = true
	}
	if !same {
		return "conflict", false
	}
	buf: Input_Buf
	inputs := fill_inputs(&buf, st.spec, act.vl, act.deps)
	grant := act.grant
	when MUTANT == "leak_grant" {
		grant = true
	}
	selection := catalog.Selection{plan = plan}
	d := catalog.admit_selection(&selection, inputs, ph.runtime_caps(grant, inputs))
	return status_of(d), d.code == .None && summary.agents > 0
}

decide_review :: proc(st: ^State, act: Action) -> (status: string, issue: bool) {
	if st.seq == 0 {
		return "missing", false
	}
	if !act.grant {
		return "grant", false
	}
	src := build_source(st.spec)
	defer delete(src)
	buf: Input_Buf
	inputs := fill_inputs(&buf, st.spec, act.vl, act.deps)
	caps := ph.review_caps()
	when MUTANT == "no_reviewer" {
		caps.roles = {.Compute, .Assistant}
	}
	caps.dependencies = inputs.dependencies
	plan, d := ph.open_inputs(transmute([]u8)src, inputs, caps, context.allocator)
	if d.code != .None {
		return status_of(d), false
	}
	defer fp.release(&plan)
	roles: [4]fp.Step_Index
	ids := [4]string{"check", "judge", "edit", "finish"}
	for id, i in ids {
		index, found := fp.find_step(&plan, id)
		if !found {
			return "shape", false
		}
		roles[i] = index
	}
	if !local.review_shape_valid(&plan, roles) {
		return "shape", false
	}
	return "ok", true
}

apply_init :: proc(st: ^State, act: Action) -> bool {
	if act.op != "init" {
		return false
	}
	st^ = State{initialized = true, status = "init"}
	return true
}

apply_step :: proc(st: ^State, act: Action) -> bool {
	if !st.initialized {
		return false
	}
	status: string
	issue: bool
	switch act.op {
	case "register":
		status = "exists" if st.seq > 0 else commit(st, act)
	case "update":
		status = "missing" if st.seq == 0 else commit(st, act)
	case "validate", "reopen":
		status = "missing" if st.seq == 0 else check_definition(st.spec, act.vl, act.deps)
	case "run":
		status, issue = decide_run(st, act)
	case "review":
		status, issue = decide_review(st, act)
	case:
		return false
	}
	st.status = status
	st.issued = issue
	if issue {
		st.issues += 1
	}
	return true
}

// A model identity is stable and injective: one digest per id and one id per
// digest, over the whole trace.
bind_identity :: proc(diffs: ^[dynamic]q.Field_Diff, name: string, table: []Seen, id: i64, digest: [32]u8) -> bool {
	if id < 0 || int(id) >= len(table) {
		return q.check_field(diffs, name, id, i64(-1))
	}
	slot := &table[id]
	if slot.used {
		return q.check_field(diffs, name, slot.digest == digest, true)
	}
	for other, i in table {
		if other.used && other.digest == digest {
			return q.check_field(diffs, name, i64(i), id)
		}
	}
	slot.used = true
	slot.digest = digest
	return true
}

compare :: proc(st: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, st.status)
	ok = q.check_field(diffs, "issued", e.issued, st.issued) && ok
	ok = q.check_field(diffs, "seq", e.seq, st.seq) && ok
	ok = q.check_field(diffs, "writes", e.writes, st.writes) && ok
	ok = q.check_field(diffs, "issues", e.issues, st.issues) && ok
	if st.seq == 0 {
		ok = q.check_field(diffs, "rev", e.rev, i64(0)) && ok
		ok = q.check_field(diffs, "inst", e.inst, i64(0)) && ok
		return ok
	}
	ok = q.check_field(diffs, "pk", e.spec.pk, st.spec.pk) && ok
	ok = q.check_field(diffs, "dep", e.spec.dep, st.spec.dep) && ok
	ok = q.check_field(diffs, "par", e.spec.par, st.spec.par) && ok
	ok = q.check_field(diffs, "hv", e.hv, st.hv) && ok
	ok = bind_identity(diffs, "rev", st.revs[:], e.rev, st.revision) && ok
	ok = bind_identity(diffs, "inst", st.insts[:], e.inst, st.instance) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "catalog-admission",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
