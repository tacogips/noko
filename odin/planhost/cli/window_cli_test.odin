#+test
package cli

// Opt-in checked window entries for standalone run and validate. The closed
// entries keep refusing the window key and tagged plans (docs/migration/
// noko-fanout-window.md). A grant never selects the window mode.

import "core:strings"
import "core:testing"
import fp "../../flowplan"
import ph ".."
import fr "../../flowrun"

WINDOW_TWO :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2,"window":true}}}]}`

WINDOW_EMPTY :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":[],"concurrency":1,"window":true}}}]}`

@(private)
run_window_fake :: proc(f: ^Fake, tail: []string) -> int {
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	return execute_run_windows(h, tail, context.allocator)
}

@(private)
validate_window_fake :: proc(f: ^Fake, tail: []string) -> int {
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	return execute_validate_windows(h, tail, context.allocator)
}

@(test)
test_window_run_opt_in_publishes_ordered_array :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(WINDOW_TWO)}
	testing.expect_value(t, run_window_fake(&f, {"f"}), 0)
	testing.expect_value(t, strings.to_string(f.out), "[\"left\",\"right\"]\n")
	testing.expect_value(t, strings.to_string(f.err), "")
	testing.expect_value(t, f.arms, 1)
	testing.expect_value(t, f.disarms, 1)

	// Exact budget is source, two workers and the join.
	f = {data = transmute([]u8)string(WINDOW_TWO)}
	testing.expect_value(t, run_window_fake(&f, {"--file", "f", "--max-steps", "4"}), 0)
	testing.expect_value(t, strings.to_string(f.out), "[\"left\",\"right\"]\n")

	// One short fails before any output and the plain run line is used.
	f = {data = transmute([]u8)string(WINDOW_TWO)}
	testing.expect(t, run_window_fake(&f, {"--file", "f", "--max-steps", "3"}) != 0)
	testing.expect_value(t, strings.to_string(f.out), "")
}

@(test)
test_window_run_empty_wave_has_counted_join :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(WINDOW_EMPTY)}
	testing.expect_value(t, run_window_fake(&f, {"--file", "f", "--max-steps", "2"}), 0)
	testing.expect_value(t, strings.to_string(f.out), "[]\n")
	testing.expect_value(t, f.starts, 0)

	f = {data = transmute([]u8)string(WINDOW_EMPTY)}
	testing.expect(t, run_window_fake(&f, {"--file", "f", "--max-steps", "1"}) != 0)
	testing.expect_value(t, strings.to_string(f.out), "")
}

@(test)
test_window_closed_run_refuses_before_arm_or_write :: proc(t: ^testing.T) {
	for src in ([2]string{WINDOW_TWO, WINDOW_EMPTY}) {
		f := Fake{data = transmute([]u8)string(src)}
		testing.expect(t, run_fake(&f, {"f"}) != 0)
		testing.expect_value(t, strings.to_string(f.out), "")
		testing.expect_value(t, f.arms, 0)
		testing.expect_value(t, f.starts, 0)

		f = {data = transmute([]u8)string(src)}
		testing.expect(t, run_fake(&f, {"--file", "f"}) != 0)
		testing.expect_value(t, strings.to_string(f.out), "")
		testing.expect_value(t, f.arms, 0)
	}
}

@(test)
test_window_validate_opt_in_and_closed :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(WINDOW_TWO)}
	testing.expect_value(t, validate_window_fake(&f, {"--file", "f"}), 0)
	out := strings.to_string(f.out)
	testing.expect(t, strings.has_prefix(out, "{\"revision\":\""))
	testing.expect(t, strings.has_suffix(out, "}\n"))
	testing.expect(t, strings.contains(out, "\",\"maxIssues\":"))
	testing.expect_value(t, strings.to_string(f.err), "")

	// The closed entry rejects the same bytes with no stdout.
	f = {data = transmute([]u8)string(WINDOW_TWO)}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect(t, strings.has_prefix(strings.to_string(f.err), "noko: workflow: "))
}

@(test)
test_window_plan_is_refused_by_closed_admitted_execute :: proc(t: ^testing.T) {
	plan, d := ph.open_checked(transmute([]u8)string(WINDOW_TWO), nil, ph.local_caps(false), context.allocator)
	testing.expect_value(t, d.code, fp.Code.None)
	defer fp.release(&plan)
	f := Fake{}
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = &f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	cfg := fr.Run_Config{run_id = 1, max_steps = 4, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	// Closed catalog style execute never dispatches a tagged wave.
	testing.expect(t, execute_admitted(h, &plan, ph.local_caps(false), cfg, true, context.allocator) != 0)
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, f.starts, 0)
	// The additive entry runs the same plan.
	f2 := Fake{}
	strings.builder_init(&f2.out, context.temp_allocator)
	strings.builder_init(&f2.err, context.temp_allocator)
	h2 := h
	h2.ctx = &f2
	testing.expect_value(t, execute_admitted_windows(h2, &plan, ph.local_caps(false), cfg, true, context.allocator), 0)
	testing.expect_value(t, strings.to_string(f2.out), "[\"left\",\"right\"]\n")
}
