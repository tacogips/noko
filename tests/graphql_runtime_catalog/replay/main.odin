package main

// ITF replay runner for runtime_catalog.qnt, an external consumer of the public
// production packages. Trace text is untrusted data: names are matched against
// closed sets and integers are range checked. Each step rebuilds the provider
// snapshot and calls the production projection, patch gate and owner fence.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ca "../../../odin/configadmin"
import lc "../../../odin/localconfig"
import mc "../../../odin/modelcatalog"
import pv "../../../odin/providers"

STATE_VARS := [?]string {
	"op", "inVendor", "inModel", "inTarget", "inExpected", "inPrincipal", "outcome", "revision",
	"activeMember", "aPresent", "bPresent", "aOff", "bOff", "vendorZero", "modelZero", "vendorOne",
	"modelOne", "served", "groupCount", "choiceCount",
}

MAX_STEPPED_REVISION :: 1 << 16
INSTANCE_A :: 3
INSTANCE_B :: 4

// The saved pair codes of the model.
VENDORS := [5]string{"", "anthropic", "openai", "instance/a", "instance/b"}
MODELS := [5]string{"", "fake-claude-default", "fake-codex-default", "shared", "only-b"}
MEMBERS := [2]string{"default", "other"}

NAMES := mc.Vendor_Names{ca.VENDOR_ANTHROPIC, ca.VENDOR_OPENAI, ca.VENDOR_GOOGLE, ca.CUSTOM_VENDOR_PREFIX}

// Every offered pair in catalog order.
offered :: proc(c: ^mc.Runtime_Catalog) -> (out: []ca.Choice, ok: bool) {
	rows, err := make([]ca.Choice, mc.runtime_pair_count(c), context.temp_allocator)
	if err != nil {return nil, false}
	at := 0
	for i in 0 ..< c.count {
		g := &c.groups[i]
		for k in 0 ..< g.model_count {
			rows[at] = {mc.runtime_vendor(g), g.models[k], g.models[k] == g.default_model}
			at += 1
		}
	}
	return rows, true
}

Op :: enum u8 {
	Init,
	Add,
	Remove,
	Disable,
	Enable,
	Choose,
	Switch,
}

State :: struct {
	revision:       int,
	active:         int,
	present, off:   [2]bool, // instance a, then b
	vendor, model:  [2]int, // per member
	outcome:        string,
	snapshot:       pv.Snapshot,
	catalog:        mc.Runtime_Catalog,
}

Action :: struct {
	op:                              Op,
	vendor, model, target, expected: int,
	principal:                       bool,
}

Expected :: struct {
	outcome:                                    string,
	revision, active:                           int,
	a_present, b_present, a_off, b_off:         bool,
	vendor_zero, model_zero, vendor_one:        int,
	model_one, served, group_count, choice_count: int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > hi {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

flag :: proc(row: q.Record, name: string) -> (out: bool, err: q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

text :: proc(row: q.Record, name: string) -> (out: string, err: q.Decode_Error) {
	return q.expect_string(q.field_value(row, name))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	switch text(row, "op") or_return {
	case "init": act.op = .Init
	case "add": act.op = .Add
	case "remove": act.op = .Remove
	case "disable": act.op = .Disable
	case "enable": act.op = .Enable
	case "choose": act.op = .Choose
	case "switch": act.op = .Switch
	case: return {}, fault("unknown op")
	}
	act.vendor = ranged(row, "inVendor", len(VENDORS) - 1) or_return
	act.model = ranged(row, "inModel", len(MODELS) - 1) or_return
	act.target = ranged(row, "inTarget", INSTANCE_B) or_return
	act.expected = ranged(row, "inExpected", MAX_STEPPED_REVISION) or_return
	act.principal = flag(row, "inPrincipal") or_return
	#partial switch act.op {
	case .Add, .Remove, .Disable, .Enable:
		if act.target != INSTANCE_A && act.target != INSTANCE_B {return {}, fault("unknown instance")}
	case .Switch:
		if act.target >= len(MEMBERS) {return {}, fault("unknown member")}
	}
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	switch text(row, "outcome") or_return {
	case "init": r.outcome = "init"
	case "applied": r.outcome = "applied"
	case "admit": r.outcome = "admit"
	case "denied": r.outcome = "denied"
	case "conflict": r.outcome = "conflict"
	case "invalid": r.outcome = "invalid"
	case "unavailable": r.outcome = "unavailable"
	case: return {}, fault("unknown outcome")
	}
	r.revision = ranged(row, "revision", MAX_STEPPED_REVISION) or_return
	r.active = ranged(row, "activeMember", 1) or_return
	r.a_present = flag(row, "aPresent") or_return
	r.b_present = flag(row, "bPresent") or_return
	r.a_off = flag(row, "aOff") or_return
	r.b_off = flag(row, "bOff") or_return
	r.vendor_zero = ranged(row, "vendorZero", len(VENDORS) - 1) or_return
	r.model_zero = ranged(row, "modelZero", len(MODELS) - 1) or_return
	r.vendor_one = ranged(row, "vendorOne", len(VENDORS) - 1) or_return
	r.model_one = ranged(row, "modelOne", len(MODELS) - 1) or_return
	r.served = ranged(row, "served", INSTANCE_B) or_return
	r.group_count = ranged(row, "groupCount", pv.MAX_VIEW) or_return
	r.choice_count = ranged(row, "choiceCount", mc.MAX_CANDIDATES) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = {}
	s.revision, s.outcome = 1, "init"
	project(s, s.active)
	return true
}

// Rebuild what one member's scope samples. A generated member sees no store.
project :: proc(s: ^State, holder: int) {
	s.snapshot = {}
	// The defaults the host supplies from its config, for every member scope.
	s.snapshot.defaults[.Claude_Code], _ = pv.text_make(MODELS[1])
	s.snapshot.defaults[.Codex], _ = pv.text_make(MODELS[2])
	s.snapshot.defaults[.Antigravity], _ = pv.text_make("fake-agy-default")
	if holder == 0 {
		ids := [2]string{"a", "b"}
		drivers := [2]pv.Driver{.Claude_Code, .Codex}
		for i in 0 ..< 2 {
			if !s.present[i] {continue}
			reg := &s.snapshot.regs[s.snapshot.reg_count]
			reg.id, _ = pv.text_make(ids[i])
			reg.driver = drivers[i]
			_ = pv.models_add(&reg.custom, "shared")
			if i == 1 {_ = pv.models_add(&reg.custom, "only-b")}
			s.snapshot.reg_count += 1
			if s.off[i] {
				seen := &s.snapshot.obs[s.snapshot.obs_count]
				seen.id, seen.driver, seen.state = reg.id, reg.driver, .Unavailable
				s.snapshot.obs_count += 1
			}
		}
	}
	mc.runtime_catalog(&s.snapshot, NAMES, &s.catalog)
}

choose :: proc(s: ^State, act: Action) {
	project(s, s.active)
	choices, listed := offered(&s.catalog)
	if !listed {
		s.outcome = "allocation"
		return
	}
	rec: ca.Record
	req := ca.Request{kind = .Assistant, expected_revision = i64(act.expected), expected_profile = "p"}
	req.vendor, req.model = VENDORS[act.vendor], MODELS[act.model]
	grant := ca.Grant{kind = .Assistant, name = "p"}
	outcome, next := ca.decide(&rec, &req, &grant, "/d", choices, ca.Facts{
		principal = act.principal,
		base = true,
		name = "p",
		stored = u64(s.revision),
		probe = .Admit,
	})
	#partial switch outcome {
	case .Admit:
		s.vendor[s.active], s.model[s.active] = act.vendor, act.model
		s.revision = int(next)
		s.outcome = "admit"
	case .Denied: s.outcome = "denied"
	case .Conflict: s.outcome = "conflict"
	case .Invalid: s.outcome = "invalid"
	case: s.outcome = "other"
	}
}

switch_member :: proc(s: ^State, act: Action) {
	fence := lc.owner_fence(i64(s.revision), MEMBERS[s.active], i64(act.expected), MEMBERS[s.active], true)
	if fence != .Admit {
		s.outcome = "conflict"
		return
	}
	project(s, act.target)
	_, _, _, selection := mc.runtime_select(&s.catalog, NAMES, VENDORS[s.vendor[act.target]], MODELS[s.model[act.target]])
	if selection == .Missing {
		s.outcome = "unavailable"
		return
	}
	s.active = act.target
	s.revision += 1
	s.outcome = "admit"
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	switch action.op {
	case .Init: return false // init is only valid as the first state
	case .Add: s.present[action.target - INSTANCE_A], s.off[action.target - INSTANCE_A] = true, false
	case .Remove: s.present[action.target - INSTANCE_A], s.off[action.target - INSTANCE_A] = false, false
	case .Disable: s.off[action.target - INSTANCE_A] = true
	case .Enable: s.off[action.target - INSTANCE_A] = false
	case .Choose: choose(s, action)
	case .Switch: switch_member(s, action)
	}
	#partial switch action.op {
	case .Add, .Remove, .Disable, .Enable: s.outcome = "applied"
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	project(s, s.active)
	_, _, index, selection := mc.runtime_select(&s.catalog, NAMES, VENDORS[s.vendor[s.active]], MODELS[s.model[s.active]])
	served := 0
	if selection == .Selected {
		switch s.catalog.groups[index].instance {
		case "claude-code": served = 1
		case "codex": served = 2
		case "a": served = INSTANCE_A
		case "b": served = INSTANCE_B
		}
	}
	choices := mc.runtime_pair_count(&s.catalog)
	ok := q.check_field(diffs, "outcome", expected.outcome, s.outcome)
	ok = q.check_field(diffs, "revision", expected.revision, s.revision) && ok
	ok = q.check_field(diffs, "activeMember", expected.active, s.active) && ok
	ok = q.check_field(diffs, "aPresent", expected.a_present, s.present[0]) && ok
	ok = q.check_field(diffs, "bPresent", expected.b_present, s.present[1]) && ok
	ok = q.check_field(diffs, "aOff", expected.a_off, s.off[0]) && ok
	ok = q.check_field(diffs, "bOff", expected.b_off, s.off[1]) && ok
	ok = q.check_field(diffs, "vendorZero", expected.vendor_zero, s.vendor[0]) && ok
	ok = q.check_field(diffs, "modelZero", expected.model_zero, s.model[0]) && ok
	ok = q.check_field(diffs, "vendorOne", expected.vendor_one, s.vendor[1]) && ok
	ok = q.check_field(diffs, "modelOne", expected.model_one, s.model[1]) && ok
	ok = q.check_field(diffs, "served", expected.served, served) && ok
	ok = q.check_field(diffs, "groupCount", expected.group_count, s.catalog.count) && ok
	ok = q.check_field(diffs, "choiceCount", expected.choice_count, choices) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Add: return "add"
	case .Remove: return "remove"
	case .Disable: return "disable"
	case .Enable: return "enable"
	case .Choose: return "choose"
	case .Switch: return "switch"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "runtime_catalog",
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
