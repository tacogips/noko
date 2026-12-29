#+test
package typedrun

import "core:testing"

@(test)
execute_refusals_are_ordered_and_exact :: proc(t: ^testing.T) {
	good := Execute_Facts{name_equal = true}
	testing.expect_value(t, decide_execute(good), Refusal.None)
	testing.expect_value(t, decide_execute({}), Refusal.Resolver)
	f := good
	f.unbound = true
	testing.expect_value(t, decide_execute(f), Refusal.Unsupported)
	f.bad_object = true
	testing.expect_value(t, decide_execute(f), Refusal.Validation)
	f = good
	f.has_max_steps = true
	testing.expect_value(t, decide_execute(f), Refusal.Unsupported)
	f.has_local_max = true
	testing.expect_value(t, decide_execute(f), Refusal.Resolver)
	f.max_equal = true
	testing.expect_value(t, decide_execute(f), Refusal.None)
	f.has_entry = true
	testing.expect_value(t, decide_execute(f), Refusal.Resolver)

	// Absent, null and empty objects change nothing, whatever the other facts.
	empty := Object_Field{present = true, is_object = true}
	others := [?]Execute_Facts{good, {}, {name_equal = true, unbound = true}, {name_equal = true, bad_object = true}}
	for base in others {
		for variables in ([]Object_Field{{}, empty}) {
			for patch in ([]Object_Field{{}, empty}) {
				with := base
				with.runtime_variables, with.node_patch = variables, patch
				testing.expect_value(t, decide_execute(with), decide_execute(base))
			}
		}
	}
	// One member, or the largest count, is unbound. A wrong shape wins over it.
	scalar := Object_Field{present = true}
	for members in ([]int{1, max(int)}) {
		full := Object_Field{present = true, is_object = true, members = members}
		for pair in ([][2]Object_Field{{full, empty}, {empty, full}, {full, {}}, {{}, full}}) {
			with := good
			with.runtime_variables, with.node_patch = pair[0], pair[1]
			testing.expect_value(t, decide_execute(with), Refusal.Unsupported)
		}
		for pair in ([][2]Object_Field{{scalar, full}, {full, scalar}}) {
			with := good
			with.runtime_variables, with.node_patch = pair[0], pair[1]
			testing.expect_value(t, decide_execute(with), Refusal.Validation)
		}
	}
	full := Object_Field{present = true, is_object = true, members = 1}
	m := Execute_Measurement{legacy = {name_equal = true, runtime_variables = full, node_patch = full}}
	testing.expect_value(t, decide_effective_execute(m), Refusal.Unsupported)
	m.controls[.Variables], m.controls[.Node_Patch] = .Matches, .Matches
	testing.expect_value(t, decide_effective_execute(m), Refusal.None)
	for control in Execute_Control {
		before := m.controls[control]
		m.controls[control] = .Missing
		testing.expect_value(t, decide_effective_execute(m), Refusal.Unsupported)
		m.controls[control] = .Invalid
		testing.expect_value(t, decide_effective_execute(m), Refusal.Validation)
		m.controls[control] = .Different
		testing.expect_value(t, decide_effective_execute(m), Refusal.Resolver)
		m.legacy.unbound = true
		testing.expect_value(t, decide_effective_execute(m), Refusal.Unsupported)
		m.legacy.unbound = false
		m.controls[control] = before
	}
	m.legacy.node_patch = scalar
	testing.expect_value(t, decide_effective_execute(m), Refusal.Validation)
	testing.expect_value(t, root_limit(8), 1)
	testing.expect_value(t, root_limit(1), 1)
	testing.expect_value(t, root_limit(0), 0)
	testing.expect(t, probed_once(1) && !probed_once(0) && !probed_once(2))
}

@(test)
rerun_budget_is_required_on_both_sides_or_neither :: proc(t: ^testing.T) {
	good := Rerun_Facts{workflow_equal = true, session_equal = true, step_equal = true}
	testing.expect_value(t, decide_rerun(good), Refusal.None)
	f := good
	f.has_local_max = true
	testing.expect_value(t, decide_rerun(f), Refusal.Resolver)
	f.has_max_steps = true
	testing.expect_value(t, decide_rerun(f), Refusal.Resolver)
	f.max_equal = true
	testing.expect_value(t, decide_rerun(f), Refusal.None)
	f.has_local_max = false
	testing.expect_value(t, decide_rerun(f), Refusal.Unsupported)
	f = good
	f.preserve = true
	testing.expect_value(t, decide_rerun(f), Refusal.Unsupported)
	f = good
	f.has_manager = true
	testing.expect_value(t, decide_rerun(f), Refusal.Unsupported)
	f = good
	f.preserve = true
	candidate := decide_rerun_with_prefix(f, {state = .Candidate})
	testing.expect(t, candidate.needs_owner && candidate.mode == .Invalid)
	evidence := Prefix_Evidence{
		state = .Measured, identity = true, linear = true, attempts = true, receipts = true,
		results = true, provenance = true, revision = true, owner = true, atomic_import = true,
	}
	preserve := decide_rerun_with_prefix(f, evidence)
	testing.expect_value(t, preserve.mode, Import_Mode.Preserve)
	prefix := Prefix_Order{count = 2, steps = {0, 1, 0}}
	rows, selected := prefix_publication(preserve, evidence, true, true, prefix, prefix)
	testing.expect(t, selected && rows == prefix)
	_, selected = prefix_publication(preserve, evidence, true, true, prefix, {count = 2, steps = {1, 0, 0}})
	testing.expect(t, !selected)
	_, selected = prefix_publication(preserve, evidence, false, true, prefix, prefix)
	testing.expect(t, !selected)
	_, selected = prefix_publication(preserve, evidence, true, false, prefix, prefix)
	testing.expect(t, !selected)
	evidence.owner = false
	_, selected = prefix_publication(preserve, evidence, true, true, prefix, prefix)
	testing.expect(t, !selected)
	testing.expect_value(t, decide_rerun_with_prefix(f, evidence).refusal, Refusal.Resolver)
	f.preserve = false
	evidence.owner = true
	fresh := decide_rerun_with_prefix(f, evidence)
	testing.expect_value(t, fresh.mode, Import_Mode.Fresh)
	rows, selected = prefix_publication(fresh, evidence, true, true, prefix, {})
	testing.expect(t, selected && rows == (Prefix_Order{}))
}

@(test)
rerun_limit_bounds_are_strict_below_and_inclusive_above :: proc(t: ^testing.T) {
	limit, ok := rerun_limit(0, 8, 2)
	testing.expect(t, ok && limit == 8)
	limit, ok = rerun_limit(3, 8, 2)
	testing.expect(t, ok && limit == 3)
	limit, ok = rerun_limit(8, 8, 2)
	testing.expect(t, ok && limit == 8)
	_, ok = rerun_limit(2, 8, 2)
	testing.expect(t, !ok)
	_, ok = rerun_limit(9, 8, 2)
	testing.expect(t, !ok)
}

@(test)
only_confirmed_terminals_are_answered :: proc(t: ^testing.T) {
	status, code, ok := execute_status(terminal_of("succeeded"))
	testing.expect(t, ok && status == "completed" && code == 0)
	status, code, ok = execute_status(terminal_of("cancelled"))
	testing.expect(t, ok && status == "cancelled" && code == 130)
	for cause in ([]string{"", "none", "failed", "timeout", "ambiguous", "unknown"}) {
		_, _, ok = execute_status(terminal_of(cause))
		testing.expect(t, !ok)
	}
	failed, failed_ok := rerun_status(terminal_of("failed"))
	testing.expect(t, failed_ok && failed == "failed")
	_, failed_ok = rerun_status(terminal_of("timeout"))
	testing.expect(t, !failed_ok)
	testing.expect(t, publishable(true, true, true))
	testing.expect(t, !publishable(false, true, true) && !publishable(true, false, true) && !publishable(true, true, false))
}

@(test)
identity_record_separates_name_id_and_definition :: proc(t: ^testing.T) {
	a, b: [RECORD_BYTES]u8
	definition: [32]u8
	testing.expect(t, record_encode("name", "id", definition, &a))
	testing.expect(t, record_encode("name", "id", definition, &b))
	testing.expect(t, a == b)
	testing.expect(t, record_encode("nam", "eid", definition, &b) && a != b)
	definition[31] = 1
	testing.expect(t, record_encode("name", "id", definition, &b) && a != b)
	long: [NAME_MAX + 1]u8
	for &c in long { c = 'a' }
	testing.expect(t, name_valid(string(long[:NAME_MAX])))
	for bad in ([]string{"", "a b", "a\"b", "a\\b", "a\n", string(long[:])}) {
		testing.expect(t, !record_encode(bad, "id", definition, &b))
		testing.expect(t, !record_encode("name", bad, definition, &b))
	}
}
