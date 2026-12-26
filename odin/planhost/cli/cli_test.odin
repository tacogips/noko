#+test
package cli

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import local "../../flowplan/local"
import fp "../../flowplan"
import ph ".."
import fr "../../flowrun"

FANOUT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

AGENT :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"x","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}]}`

Fake :: struct {
	data:      []byte,
	status:    fr.Snapshot_Status,
	snaps:     int,
	arms:      int,
	disarms:   int,
	starts:    int,
	joins:     int,
	now_calls: int,
	arm_fails:  bool,
	write_fails: bool,
	out_calls:   int,
	out:       strings.Builder,
	err:       strings.Builder,
}

now_fake :: proc(ctx: rawptr) -> u64 {
	f := (^Fake)(ctx)
	f.now_calls += 1
	return 0
}
start_fake :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
	f := (^Fake)(ctx)
	f.starts += 1
	local.complete(slot, .Ok, transmute([]u8)string("green"))
	return true
}
join_fake :: proc(ctx: rawptr, slot: ^local.Slot) {
	f := (^Fake)(ctx)
	f.joins += 1
}

@(private)
fake_snap :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	f := (^Fake)(ctx)
	f.snaps += 1
	if f.status != .Ok { return {status = f.status} }
	buf := make([]u8, len(f.data), a)
	copy(buf, f.data)
	return {status = .Ok, bytes = buf, backing = buf}
}
@(private)
fake_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	f := (^Fake)(ctx)
	if stream == .Out { f.out_calls += 1 }
	if f.write_fails { return false }
	switch stream {
	case .Out: strings.write_string(&f.out, data)
	case .Err: strings.write_string(&f.err, data)
	}
	return true
}
@(private)
fake_arm :: proc(ctx: rawptr) -> bool {
	f := (^Fake)(ctx)
	f.arms += 1
	return !f.arm_fails
}
@(private)
fake_disarm :: proc(ctx: rawptr) {
	f := (^Fake)(ctx)
	f.disarms += 1
}
@(private)
fake_driver :: proc(ctx: rawptr, grant: ^fr.Grant) -> local.Driver {
	return {ctx = ctx, start = start_fake, join = join_fake, now_ms = now_fake}
}

@(private)
run_fake :: proc(f: ^Fake, tail: []string) -> int {
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	return execute_run(h, tail, context.allocator)
}

@(private)
validate_fake :: proc(f: ^Fake, tail: []string) -> int {
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	return execute_validate(h, tail, context.allocator)
}

@(test)
test_run_pure_fanout_both_forms :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"f"}), 0)
	testing.expect_value(t, strings.to_string(f.out), "[\"left\",\"right\"]\n")

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"--file", "f", "--max-steps", "4"}), 0)
	testing.expect_value(t, strings.to_string(f.out), "[\"left\",\"right\"]\n")

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"--file", "f", "--max-steps", "3"}), 1)
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: step_limit\n")
}

@(test)
test_run_invalid_never_arms_or_starts :: proc(t: ^testing.T) {
	bad, _ := strings.replace_all(FANOUT, "\"concurrency\":2", "\"concurrency\":3", context.temp_allocator)
	f := Fake{data = transmute([]u8)bad}
	testing.expect_value(t, run_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@398\n")
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, f.arms, 0)
	testing.expect_value(t, f.starts, 0)

	// Plain form of the same bytes: compact code, same zero effects.
	f2 := Fake{data = transmute([]u8)bad}
	testing.expect_value(t, run_fake(&f2, {"f"}), 1)
	testing.expect_value(t, strings.to_string(f2.err), "noko: workflow run: invalid_plan\n")
	testing.expect_value(t, f2.arms, 0)
	testing.expect_value(t, f2.starts, 0)
}

@(test)
test_run_shape_rejections_before_io :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(FANOUT)}
	// 14 remaining tokens after --file FILE (13 is the maximum).
	tail14 := []string{"--file", "f", "--max-steps", "1", "--max-steps", "1", "--max-steps", "1", "--max-steps", "1", "--max-steps", "1", "--max-steps", "1", "--max-steps", "1"}
	testing.expect_value(t, run_fake(&f, tail14), 2)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: usage\n")
	testing.expect_value(t, f.snaps, 0)

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"--file", "f", "--help"}), 2)
	testing.expect_value(t, f.snaps, 0)

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"--file", "f", "--file", "g"}), 2)
	testing.expect_value(t, f.snaps, 0)

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"--max-steps", "4", "--file", "f"}), 2)
	testing.expect_value(t, f.snaps, 0)

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {"--file", "-dash"}), 2)
	testing.expect_value(t, f.snaps, 0)

	// Bare `workflow run` (empty tail) is usage, never a slice panic.
	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {}), 2)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: usage\n")
	testing.expect_value(t, f.snaps, 0)
}

@(test)
test_run_agent_requires_grant_then_dispatches_once :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(AGENT)}
	testing.expect_value(t, run_fake(&f, {"f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: denied\n")
	testing.expect_value(t, f.arms, 0)
	testing.expect_value(t, f.starts, 0)

	f = {data = transmute([]u8)string(AGENT)}
	grant_tail := []string{"--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp", "f"}
	testing.expect_value(t, run_fake(&f, grant_tail), 0)
	testing.expect_value(t, strings.to_string(f.out), "green\n")
	testing.expect_value(t, f.starts, 1)
	testing.expect_value(t, f.joins, 1)
	testing.expect_value(t, f.arms, 1)
	testing.expect_value(t, f.disarms, 1)
}

@(test)
test_validate_lines_and_denial :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 0)
	out := strings.to_string(f.out)
	testing.expect(t, strings.has_prefix(out, "{\"revision\":\"92adcf60"))
	testing.expect(t, strings.has_suffix(out, ",\"maxIssues\":256}\n"))

	f = {data = transmute([]u8)string(AGENT)}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: Admission Denied Agent $.steps[1].id@174\n")

	f = {data = transmute([]u8)string(AGENT)}
	testing.expect_value(t, validate_fake(&f, {"--check-agent", "--file", "f"}), 0)

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, validate_fake(&f, {"f"}), 2)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: usage\n")
	testing.expect_value(t, f.snaps, 0)
}

@(test)
test_normalize_strict_run_bounds :: proc(t: ^testing.T) {
	buf: [14]string
	args, ok := normalize_strict_run({"--file", "f"}, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, len(args), 1)
	testing.expect_value(t, args[0], "f")
	max_tail := []string{"--file", "f", "a", "1", "b", "2", "c", "3", "d", "4", "e", "5", "g", "6", "-x"}
	// 13 remaining tokens: the maximum accepted by the shape check.
	args2, ok2 := normalize_strict_run(max_tail, buf[:])
	testing.expect(t, ok2)
	testing.expect_value(t, len(args2), 14)
	testing.expect_value(t, args2[13], "f")
}

@(test)
test_execute_admitted_borrows_selected_plan :: proc(t: ^testing.T) {
	caps := ph.local_caps(false)
	plan, diag := ph.open(transmute([]u8)string(FANOUT), nil, caps, context.allocator)
	testing.expect_value(t, diag.code, fp.Code.None)
	defer fp.release(&plan)
	f := Fake{data = transmute([]u8)string(AGENT)}
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = &f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	cfg := fr.Run_Config{run_id = 1, max_steps = 4, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	testing.expect_value(t, execute_admitted(h, &plan, caps, cfg, true, context.allocator), 0)
	testing.expect_value(t, f.snaps, 0)
	testing.expect_value(t, strings.to_string(f.out), "[\"left\",\"right\"]\n")
	_, ok := fp.summary(&plan)
	testing.expect(t, ok)
}

// Refuses request number fail_at among those the validate report makes: the
// ones whose call site is cli.odin or kind_views.odin. Zero refuses none.
@(private="file")
Report_Heap :: struct {
	asked, fail_at: int,
	text_grew:      bool, // the report builder asked for storage
	line_size:      int,  // the size of the finished line, when known
	line_asked:     bool, // the concatenation asked for exactly that
	backing:        mem.Allocator,
}

@(private="file")
report_heap :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	h := (^Report_Heap)(data)
	body := strings.has_suffix(loc.file_path, "/cli.odin")
	views := strings.has_suffix(loc.file_path, "/kind_views.odin")
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if (body || views) && size > old_size {
			h.asked += 1
			if views { h.text_grew = true }
			if body && mode == .Alloc_Non_Zeroed && size == h.line_size { h.line_asked = true }
			if h.asked == h.fail_at { return nil, .Out_Of_Memory }
		}
	}
	return h.backing.procedure(h.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The head of the validate line, from a compile of its own and not from the
// renderer under test.
@(private="file")
expected_line :: proc(t: ^testing.T, source, member: string) -> (string, bool) {
	plan, diag := ph.open(transmute([]u8)source, nil, ph.run_caps(true, true, true), context.allocator)
	if !testing.expect_value(t, diag.code, fp.Code.None) { return "", false }
	defer fp.release(&plan)
	s, ok := fp.summary(&plan)
	if !testing.expect(t, ok) { return "", false }
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\"revision\":\"")
	for x in s.revision { fmt.sbprintf(&b, "%02x", x) }
	strings.write_string(&b, "\",\"instance\":\"")
	for x in s.instance { fmt.sbprintf(&b, "%02x", x) }
	fmt.sbprintf(&b, "\",\"maxIssues\":%d", s.max_issues)
	strings.write_string(&b, member)
	strings.write_string(&b, "}\n")
	return strings.to_string(b), true
}

@(test)
test_validate_report_without_memory_prints_nothing :: proc(t: ^testing.T) {
	COMMAND :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"c","kind":"command","command":{"argv":["/bin/true"],"output":"status"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`
	SLEEP :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"c","kind":"sleep","sleep":{"durationMs":5}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`
	cases := [?]struct{ source, member: string }{
		{AGENT, `,"agentAccess":[{"node":"a","agentSandbox":"danger-full-access","source":"default"}]`},
		{COMMAND, `,"commandSteps":[{"node":"c","output":"status","accept":"success","repeatable":false}]`},
		{SLEEP, `,"stepKinds":[{"node":"c","kind":"sleep"}]`},
	}
	run :: proc(f: ^Fake, rh: ^Report_Heap) -> int {
		strings.builder_init(&f.out, context.temp_allocator)
		strings.builder_init(&f.err, context.temp_allocator)
		h := Host{ctx = f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
			arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
		return execute_validate(h, {"--check-agent", "--file", "f"}, mem.Allocator{report_heap, rh})
	}
	for c in cases {
		want, ok := expected_line(t, c.source, c.member)
		if !ok { return }

		healthy := Report_Heap{line_size = len(want), backing = context.allocator}
		f := Fake{data = transmute([]u8)c.source}
		testing.expect_value(t, run(&f, &healthy), 0)
		testing.expect_value(t, f.out_calls, 1)
		testing.expect_value(t, strings.to_string(f.out), want)
		if !testing.expectf(t, healthy.text_grew && healthy.line_asked && healthy.asked >= 2 && healthy.asked <= 64,
			"report requests: %d, builder %v, line %v", healthy.asked, healthy.text_grew, healthy.line_asked) {
			return
		}

		for fail_at in 1 ..= healthy.asked {
			rh := Report_Heap{fail_at = fail_at, backing = context.allocator}
			faulted := Fake{data = transmute([]u8)c.source}
			code := run(&faulted, &rh)
			testing.expectf(t, rh.asked >= fail_at, "request %d was not reached", fail_at)
			testing.expect_value(t, code, 1)
			testing.expect_value(t, faulted.out_calls, 0)
			testing.expect_value(t, strings.to_string(faulted.err), "noko: workflow: out_of_memory\n")
		}

		refusing := Fake{data = transmute([]u8)c.source, write_fails = true}
		testing.expect_value(t, validate_fake(&refusing, {"--check-agent", "--file", "f"}), 1)
		testing.expect_value(t, refusing.out_calls, 1)
	}
}
