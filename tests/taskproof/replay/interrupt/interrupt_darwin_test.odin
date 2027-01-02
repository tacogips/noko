#+build darwin
package interrupt

import "core:mem"
import "core:testing"

@(private)
step :: proc(t: ^testing.T, f: ^Fixture, input: Input, wanted: Reply) -> bool {
	got, problem := drive(f, input)
	if !testing.expect_value(t, problem, "") || !testing.expect_value(t, got, wanted) {
		return false
	}
	durable, read_problem := observe(f)
	if !testing.expect_value(t, read_problem, "") {return false}
	f.last = durable
	return true
}

@(test)
taskproof_registration_and_report_stop :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !testing.expect(t, open_fixture(&f)) {return}

	if !step(t, &f, {op = "init"}, {}) ||
	   !step(t, &f, {op = "configure", mode = "report", actionName = "fail", localBackend = true}, {}) ||
	   !step(t, &f, {op = "admit", actor = 1}, {"Admitted", ""}) ||
	   !step(t, &f, {op = "deliver", actor = 2}, {"Refused", "Registration_Unverified"}) ||
	   !step(t, &f, {op = "sample", wall = 50 * MS, tick = 50 * MS}, {"Refused", "Registration_Unverified"}) ||
	   !step(t, &f, {op = "progress", wall = 49 * MS, tick = 49 * MS}, {"Refused", "Registration_Unverified"}) ||
	   !step(t, &f, {op = "stop"}, {"Refused", "Lease_Lost"}) {return}
	testing.expect_value(t, f.last.world.stage, "queued")
	testing.expect_value(t, f.last.world.ordinal, 0)
	testing.expect_value(t, f.last.world.entries, 0)
	testing.expect(t, !f.last.world.polled && !f.last.world.stopped)

	report := Input{op = "settle", binding = "current", wall = 50 * MS, cut = "commit"}
	if !step(t, &f, {op = "deliver", actor = 1}, {"Delivered", ""}) ||
	   !step(t, &f, report, {"Refused", "Registration_Unverified"}) {return}
	testing.expect_value(t, f.last.world.publications, 0)
	if !step(t, &f, {op = "stop", wall = 50 * MS}, {"Stopped", ""}) ||
	   !step(t, &f, report, {"Committed", ""}) {return}
	testing.expect_value(t, f.last.world.outcome, Outcome{"Completed", "failed", "", 0, 1})
	testing.expect_value(t, f.last.world.accepted, 1)
	testing.expect_value(t, f.last.world.publications, 1)
}

@(test)
taskproof_cut_preserves_pin_and_commits_once :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !testing.expect(t, open_fixture(&f)) {return}

	if !step(t, &f, {op = "init"}, {}) ||
	   !step(t, &f, {op = "configure", mode = "hard", actionName = "warn", localBackend = true}, {}) ||
	   !step(t, &f, {op = "admit", actor = 2}, {"Admitted", ""}) ||
	   !step(t, &f, {op = "deliver", actor = 2}, {"Delivered", ""}) ||
	   !step(t, &f, {op = "sample", wall = 50 * MS, tick = 50 * MS}, {"Interrupted", ""}) {return}
	latched_image, image_error := durable_image(&f)
	if !testing.expect_value(t, image_error, "") ||
	   !step(t, &f, {op = "late", wall = 51 * MS}, {"Refused", "Guard_Evidence_Unavailable"}) {return}
	after_late, late_error := durable_image(&f)
	if !testing.expect_value(t, late_error, "") ||
	   !testing.expect_value(t, after_late, latched_image) ||
	   !step(t, &f, {op = "stop", wall = 50 * MS}, {"Stopped", ""}) {return}
	before := f.last.world
	for binding in ([]string{"ordinal", "session", "attempt", "fence", "pin", "prefix"}) {
		if !step(t, &f, {op = "settle", binding = binding, cut = "commit", wall = 50 * MS},
		   {"Refused", "Guard_Evidence_Unavailable"}) {return}
		testing.expect_value(t, f.last.world, before)
	}
	if !step(t, &f, {op = "settle", binding = "current", cut = "commit", wall = 49 * MS},
	   {"Refused", "Guard_Evidence_Unavailable"}) {return}
	testing.expect_value(t, f.last.world, before)
	cut := Input{op = "settle", binding = "current", wall = 50 * MS, cut = "rollback"}
	if !step(t, &f, cut, {"Rolled_Back", ""}) {return}
	testing.expect_value(t, f.last.world, before)
	cut.cut = "lost_reply"
	if !step(t, &f, cut, {"Unknown", ""}) {return}
	after := f.last.world
	testing.expect_value(t, after.outcome, Outcome{"Failed", "failed", "budgetExceeded", 1, 1})
	testing.expect_value(t, after.publications, 1)
	testing.expect_value(t, after.ordinal, 0)
	for _ in 0..<2 {
		if !step(t, &f, {op = "reopen"}, {"Observed", ""}) {return}
		testing.expect_value(t, f.last.world, after)
	}
}

@(test)
taskproof_expired_stopped_owner_is_fenced :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !testing.expect(t, open_fixture(&f)) {return}

	if !step(t, &f, {op = "init"}, {}) ||
	   !step(t, &f, {op = "configure", mode = "race", actionName = "fail", localBackend = true}, {}) ||
	   !step(t, &f, {op = "admit", actor = 1}, {"Admitted", ""}) ||
	   !step(t, &f, {op = "deliver", actor = 1}, {"Delivered", ""}) ||
	   !step(t, &f, {op = "sample", wall = 50 * MS, tick = 50 * MS}, {"Interrupted", ""}) ||
	   !step(t, &f, {op = "stop", wall = 50 * MS}, {"Stopped", ""}) ||
	   !step(t, &f, {op = "lose"}, {"Lost", ""}) ||
	   !step(t, &f, {op = "settle", binding = "current", cut = "commit", wall = 50 * MS}, {"Refused", "Lease_Lost"}) ||
	   !step(t, &f, {op = "reconcile"}, {"Fenced", ""}) ||
	   !step(t, &f, {op = "reopen"}, {"Observed", ""}) {return}

	testing.expect_value(t, f.last.world.stage, "orphaned")
	testing.expect(t, f.last.world.ownerLoss)
	testing.expect_value(t, f.last.world.publications, 0)
	testing.expect_value(t, f.last.world.outcome, Outcome{})
	testing.expect_value(t, f.last.world.version, 3)
	testing.expect_value(t, f.last.world.fence, 2)
}
