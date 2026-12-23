package main

// ITF replay of odin/containerops/model.qnt through the public production
// procedures. The composition follows the Darwin host.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ops ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"status", "decision", "pruned", "exit", "setupAction", "opened", "asJson"}
INP_FIELDS := [?]string{"op", "engine", "reclaim", "cliKeep", "policyKeep", "probe", "minMib", "engineMib", "workMib", "afterMib", "pruneOk", "dry", "print", "yes", "opener", "json"}

Action :: struct {
	op, engine, probe:                               string,
	cli_keep, policy_keep, minimum:                  i64,
	engine_mib, work_mib, after_mib:                 i64,
	reclaim, prune_ok, dry, print, yes, opener, json: bool,
}

Expected :: struct {
	status, decision, action: string,
	pruned, opened, as_json:  bool,
	exit:                     i64,
}

State :: struct {
	initialized: bool,
	got:         Expected,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.engine = q.expect_string(q.field_value(inp, "engine")) or_return
	act.probe = q.expect_string(q.field_value(inp, "probe")) or_return
	act.cli_keep = q.expect_int(q.field_value(inp, "cliKeep"), i64) or_return
	act.policy_keep = q.expect_int(q.field_value(inp, "policyKeep"), i64) or_return
	act.minimum = q.expect_int(q.field_value(inp, "minMib"), i64) or_return
	act.engine_mib = q.expect_int(q.field_value(inp, "engineMib"), i64) or_return
	act.work_mib = q.expect_int(q.field_value(inp, "workMib"), i64) or_return
	act.after_mib = q.expect_int(q.field_value(inp, "afterMib"), i64) or_return
	act.reclaim = q.expect_bool(q.field_value(inp, "reclaim")) or_return
	act.prune_ok = q.expect_bool(q.field_value(inp, "pruneOk")) or_return
	act.dry = q.expect_bool(q.field_value(inp, "dry")) or_return
	act.print = q.expect_bool(q.field_value(inp, "print")) or_return
	act.yes = q.expect_bool(q.field_value(inp, "yes")) or_return
	act.opener = q.expect_bool(q.field_value(inp, "opener")) or_return
	act.json = q.expect_bool(q.field_value(inp, "json")) or_return
	switch act.op {
	case "start", "storage", "setup":
	case:
		return act, fault("unknown op")
	}
	switch act.engine {
	case "none", "apple", "unreachable", "admitted":
	case:
		return act, fault("unknown engine")
	}
	if act.probe != "supported" && act.probe != "unsupported" {return act, fault("unknown probe")}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	e.status = q.expect_string(q.field_value(s, "status")) or_return
	e.decision = q.expect_string(q.field_value(s, "decision")) or_return
	e.action = q.expect_string(q.field_value(s, "setupAction")) or_return
	e.pruned = q.expect_bool(q.field_value(s, "pruned")) or_return
	e.opened = q.expect_bool(q.field_value(s, "opened")) or_return
	e.as_json = q.expect_bool(q.field_value(s, "asJson")) or_return
	e.exit = q.expect_int(q.field_value(s, "exit"), i64) or_return
	return
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "start" {return false}
	s^ = State{initialized = true}
	return true
}

engine_of :: proc(name: string) -> ops.Engine {
	switch name {
	case "apple": return .Apple_Not_Admitted
	case "unreachable": return .Unreachable
	case "admitted": return .Admitted
	}
	return .None
}

decision_name :: proc(d: ops.Reclaim_Decision) -> string {
	switch d {
	case .Skip_Read_Only: return "skip_read_only"
	case .Unavailable: return "unavailable"
	case .Skip_No_Budget: return "skip_no_budget"
	case .Probe: return "probe"
	case .Unsupported: return "unsupported"
	case .Prune: return "prune"
	}
	return "invalid"
}

action_of :: proc(a: ops.Setup_Action) -> string {
	switch a {
	case .Conflict: return "conflict"
	case .Render_Plan: return "render_plan"
	case .Print_Script: return "print_script"
	case .Refuse_No_Pinned_Installer: return "refuse"
	case .Launch_Opener: return "launch"
	}
	return "invalid"
}

measure :: proc(report: ^ops.Report, path: string, mib: i64, after_reclaim: bool) {
	if mib < 0 {
		ops.observe_failure(report, "failed", after_reclaim)
	} else {
		ops.observe_volume(report, path, u64(mib) * ops.MIB)
	}
}

amount :: proc(value: i64) -> Maybe(u64) {
	if value == 0 {return nil}
	return u64(value)
}

storage_step :: proc(s: ^State, act: Action) {
	policy := ops.policy_default()
	_ = ops.policy_set(&policy, .Minimum_Free, u64(act.minimum))
	_ = ops.policy_set(&policy, .Build_Cache_Budget, u64(act.policy_keep))
	report: ops.Report
	ops.report_init(&report, policy)
	defer ops.report_destroy(&report)
	engine := engine_of(act.engine)
	if engine == .Admitted {measure(&report, "/engine", act.engine_mib, false)}
	measure(&report, "/work", act.work_mib, false)
	if engine == .Unreachable {ops.observe_no_engine_volume(&report, "unreachable")}

	keep := ops.effective_budget(amount(act.cli_keep), policy.build_cache_budget_mib)
	decision := ops.decide_reclaim(act.reclaim, engine, keep, .Not_Run)
	if decision == .Probe {
		probe := ops.Probe.Supported if act.probe == "supported" else ops.Probe.Unsupported
		decision = ops.decide_reclaim(act.reclaim, engine, keep, probe)
	}
	succeeded := false
	if decision == .Prune {
		succeeded = act.prune_ok
		ops.begin_recheck(&report)
		measure(&report, "/engine", act.after_mib, true)
		measure(&report, "/work", act.work_mib, true)
	}
	s.got = {
		status   = ops.status_name(report.status),
		decision = decision_name(decision),
		pruned   = decision == .Prune,
		exit     = i64(ops.exit_code(report.status, act.reclaim, succeeded)),
	}
}

setup_step :: proc(s: ^State, act: Action) {
	modes: ops.Setup_Modes
	if act.dry {modes += {.Dry_Run}}
	if act.print {modes += {.Print_Script}}
	if act.yes {modes += {.Yes}}
	if act.opener {modes += {.Open_Installer}}
	chosen := ops.decide_setup(modes)
	s.got = {
		action  = action_of(chosen),
		opened  = chosen == .Launch_Opener,
		as_json = ops.setup_renders_json(chosen, act.json),
		exit    = i64(ops.setup_exit(chosen, true)),
	}
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	switch act.op {
	case "storage": storage_step(s, act)
	case "setup": setup_step(s, act)
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.got.status)
	ok = q.check_field(diffs, "decision", e.decision, s.got.decision) && ok
	ok = q.check_field(diffs, "pruned", e.pruned, s.got.pruned) && ok
	ok = q.check_field(diffs, "exit", e.exit, s.got.exit) && ok
	ok = q.check_field(diffs, "setupAction", e.action, s.got.action) && ok
	ok = q.check_field(diffs, "opened", e.opened, s.got.opened) && ok
	ok = q.check_field(diffs, "asJson", e.as_json, s.got.as_json) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "containerops",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
