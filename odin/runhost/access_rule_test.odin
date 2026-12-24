#+test
package runhost

import "../agentaccess"
import fr "../flowrun"
import rs "../runstate"
import "core:testing"

@(private = "file")
AGENTS :: `{"format":"noko-local-v1","id":"test","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"a","kind":"agent"}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
header_for :: proc(rule: Access_Rule) -> (info: Binding_Info) {
	info.boot, info.fingerprint = arr16(5), arr32(6)
	info.header = {identity = {run_id = 7, definition = arr32(1)}, limit = 4, start_ms = 100, deadline_ms = 1000}
	info.header.identity.policy = policy_digest(info.fingerprint, info.boot, 4, 100, 1000, 0, rule)
	info.kind, info.version = .Ordinary, .Legacy
	return
}

@(test)
legacy_records_reopen_locked :: proc(t: ^testing.T) {
	testing.expect_value(t, len(POLICY_PREFIX_V2), len(POLICY_PREFIX))
	for rule in ([2]Access_Rule{.Locked_V1, .Node_Access_V2}) {
		info := header_for(rule)
		got, ok := binding_policy_rule(info, nil)
		testing.expectf(t, ok && got == rule, "T15-legacy-locked: %v read as %v %v", rule, got, ok)
		info.header.identity.policy[0] ~= 1
		_, changed := binding_policy_rule(info, nil)
		testing.expectf(t, !changed, "T15-legacy-locked: a changed policy is accepted")
	}
	testing.expect(t, header_for(.Locked_V1).header.identity.policy != header_for(.Node_Access_V2).header.identity.policy)
}

@(test)
the_applied_plan_carries_the_record_level :: proc(t: ^testing.T) {
	for rule in ([3]Access_Rule{.Node_Access_V2, .Locked_V1, Access_Rule{}}) {
		plan, code := fr.plan_compile(transmute([]u8)string(AGENTS), context.allocator)
		if !testing.expect_value(t, code, fr.Code.None) {return}
		defer fr.plan_release(&plan)
		apply_access_rule(plan, rule)
		want := agentaccess.Level.Danger_Full_Access if rule == .Node_Access_V2 else agentaccess.Level.Locked
		got := fr.plan_step_access(plan, 1)
		testing.expectf(t, got == want, "T15-legacy-locked: applied level %v for %v", got, rule)
		testing.expectf(t, effect_access(rule, plan, 1) == want, "T15-legacy-locked: dispatch level for %v", rule)
		buf: [ACCESS_JSON_MAX]u8
		n := render_agent_access(buf[:], plan, false)
		text := `[{"node":"a","agentSandbox":"danger-full-access","source":"default"}]`
		if rule != .Node_Access_V2 {text = `[{"node":"a","agentSandbox":"no-tools","source":"legacy"}]`}
		testing.expect_value(t, string(buf[:n]), text)
	}
}

@(test)
a_derived_child_keeps_the_parent_generation :: proc(t: ^testing.T) {
	l := fixture_lineage(.Ready, .Single)
	for rule in ([2]Access_Rule{.Locked_V1, .Node_Access_V2}) {
		binding, manifest, ok := derived_binding_build(l, rule)
		if !testing.expect(t, ok) {return}
		value, checked := derived_binding_check(binding[:], manifest[:], l.definition, l.grant)
		testing.expectf(t, checked && value.rule == rule, "T15-legacy-locked: derived child %v read as %v", rule, value.rule)
		header, _, _, decoded := decode_binding(binding[:])
		testing.expect(t, decoded)
		testing.expect_value(t, header.identity.policy, rs.derived_policy(value.manifest, l.grant, l.commitment, rule == .Node_Access_V2))
	}
}

// The shared reader used by the review, loop and session views.
@(test)
policy_readers_report_the_record_generation :: proc(t: ^testing.T) {
	fp, boot := arr32(6), arr16(5)
	for rule in ([2]Access_Rule{.Locked_V1, .Node_Access_V2}) {
		stored := policy_digest(fp, boot, 4, 100, 1000, 0, rule)
		got, ok := policy_rule(stored, fp, boot, 4, 100, 1000, 0)
		testing.expectf(t, ok && got == rule, "T15-legacy-locked: %v read as %v %v", rule, got, ok)
		stored[31] ~= 1
		_, changed := policy_rule(stored, fp, boot, 4, 100, 1000, 0)
		testing.expectf(t, !changed, "T15-legacy-locked: a changed policy is accepted")
	}
}

@(test)
catalog_records_reopen_with_their_generation :: proc(t: ^testing.T) {
	coordinate := Catalog_Coord{id = "flow", sequence = 4}
	coordinate.authority = 2
	revision, instance, fp, boot := arr32(1), arr32(2), arr32(5), arr16(1)
	snapshot: [CATALOG_SNAPSHOT_MAX]u8
	n, encoded := catalog_snapshot_encode(coordinate, &snapshot)
	if !testing.expect(t, encoded) {return}
	for rule in ([2]Access_Rule{.Locked_V1, .Node_Access_V2}) {
		header := rs.Header{identity = {run_id = 7, definition = revision}, limit = 10, start_ms = 100, deadline_ms = 1000}
		base := policy_digest(fp, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms, rule)
		policy, digested := catalog_policy_digest(.Ordinary, coordinate, revision, instance, base)
		header.identity.policy = policy
		binding, built := build_binding_catalog(.Ordinary, header, boot, fp)
		if !testing.expect(t, digested && built) {return}
		got, ok := catalog_binding_policy_rule(binding[:], snapshot[:n], revision, instance)
		testing.expectf(t, ok && got == rule, "T15-legacy-locked: catalog %v read as %v %v", rule, got, ok)
	}
}

@(test)
prompt_records_reopen_with_their_generation :: proc(t: ^testing.T) {
	cfg := Prompt_Config{stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4, deadline_ms = 600000, prompt_limit = 200}
	policy, sealed := prompt_seal_policy(7, arr32(1), arr32(2), arr16(3), 100, cfg)
	if !testing.expect(t, sealed) {return}
	for rule in ([2]Access_Rule{.Locked_V1, .Node_Access_V2}) {
		record := policy
		record.rule = rule
		h := record.header
		record.header.identity.policy = policy_digest(record.field, record.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, rule)
		manifest, encoded := prompt_manifest_encode(record)
		binding, built := build_binding_v5(record)
		if !testing.expect(t, encoded && built) {return}
		got, ok := prompt_open_policy(binding[:], manifest[:])
		testing.expectf(t, ok && got.rule == rule, "T15-legacy-locked: prompt %v read as %v %v", rule, got.rule, ok)
	}
}
