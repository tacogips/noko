#+build darwin
package interrupt

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import tc "../../../../odin/taskcommand"
import tr "../../../../odin/taskreconcile"
import local "../../../../odin/taskreconcile/local"
import host "../../../../odin/workhost"

@(private = "file")
start_fixture :: proc(t: ^testing.T, f: ^Fixture, mode: string) -> bool {
	return testing.expect(t, open_fixture(f)) &&
		step(t, f, {op = "init"}, {}) &&
		step(t, f, {op = "configure", mode = mode, actionName = "fail", localBackend = true}, {})
}

@(test)
taskproof_renewal_uses_registered_ttl :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !start_fixture(t, &f, "clock") ||
	   !step(t, &f, {op = "admit", actor = 1}, {"Admitted", ""}) {return}
	testing.expect_value(t, f.last.world.expiry, 50 * MS)
	if !step(t, &f, {op = "deliver", actor = 1}, {"Delivered", ""}) ||
	   !step(t, &f, {op = "renew", wall = 49 * MS}, {"Renewed", ""}) {return}
	testing.expect_value(t, f.last.world.expiry, 99 * MS)
	testing.expect_value(t, f.last.world.anchorWall, 0)
	testing.expect_value(t, f.last.world.ordinal, 0)
	if !step(t, &f, {op = "sample", wall = 50 * MS, tick = 50 * MS}, {"Interrupted", ""}) {return}
	testing.expect_value(t, f.last.world.pin, Pin{"idle", 0, 50, 50, 50 * MS})
	before := f.last.world
	if !step(t, &f, {op = "renew", wall = 99 * MS}, {"Refused", "Lease_Lost"}) {return}
	testing.expect_value(t, f.last.world, before)
}

@(test)
taskproof_expired_delivered_owner_without_stop_proof_is_retained :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !start_fixture(t, &f, "race") ||
	   !step(t, &f, {op = "admit", actor = 1}, {"Admitted", ""}) ||
	   !step(t, &f, {op = "deliver", actor = 1}, {"Delivered", ""}) ||
	   !step(t, &f, {op = "lose"}, {"Lost", ""}) ||
	   !step(t, &f, {op = "progress", wall = 49 * MS, tick = 49 * MS}, {"Refused", "Lease_Lost"}) {return}
	before, read_problem := durable_image(&f)
	if !testing.expect_value(t, read_problem, "") {return}
	if !step(t, &f, {op = "reconcile"}, {"Refused", "Registration_Unverified"}) {return}
	after, image_error := durable_image(&f)
	testing.expect_value(t, image_error, "")
	testing.expect_value(t, after, before)
	testing.expect_value(t, f.last.world.stage, "running")
	testing.expect(t, !f.last.world.ownerLoss)
	testing.expect_value(t, f.last.world.publications, 0)
}

@(test)
taskproof_pending_cancellation_blocks_stopped_owner_recovery :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !start_fixture(t, &f, "race") ||
	   !step(t, &f, {op = "admit", actor = 1}, {"Admitted", ""}) ||
	   !step(t, &f, {op = "deliver", actor = 1}, {"Delivered", ""}) ||
	   !step(t, &f, {op = "sample", wall = 50 * MS, tick = 50 * MS}, {"Interrupted", ""}) ||
	   !step(t, &f, {op = "stop", wall = 50 * MS}, {"Stopped", ""}) ||
	   !step(t, &f, {op = "cancel_pending"}, {"Pending", ""}) ||
	   !step(t, &f, {op = "lose"}, {"Lost", ""}) ||
	   !step(t, &f, {op = "settle", binding = "current", wall = 50 * MS, cut = "commit"},
	      {"Refused", "Lease_Lost"}) {return}
	before, read_problem := durable_image(&f)
	if !testing.expect_value(t, read_problem, "") {return}
	if !step(t, &f, {op = "reconcile"}, {"Refused", "Cancellation_Pending"}) {return}
	after, image_error := durable_image(&f)
	testing.expect_value(t, image_error, "")
	testing.expect_value(t, after, before)
	testing.expect(t, f.last.world.cancelled && f.last.world.stopped && !f.last.world.ownerLoss)
	testing.expect_value(t, f.last.world.publications, 0)
}

@(private = "file")
Host_Readings :: enum i64 { Initial, Before_Stop, Wall_Regressed, Tick_Regressed }

// The clock API has no user data. Only the following serial test uses this
// clock, and host callbacks can read it until both host threads are joined.
@(private = "file")
host_readings: Host_Readings

@(private = "file")
host_wall :: proc() -> tr.Instant {
	switch sync.atomic_load(&host_readings) {
	case .Initial: return instant(0)
	case .Before_Stop: return instant(49 * MS)
	case .Wall_Regressed: return instant(48 * MS)
	case .Tick_Regressed: return instant(50 * MS - 1)
	}
	unreachable()
}

@(private = "file")
host_tick :: proc() -> time.Tick {
	nanos: i64
	switch sync.atomic_load(&host_readings) {
	case .Initial: nanos = 0
	case .Before_Stop: nanos = 49 * MS
	case .Wall_Regressed: nanos = 50 * MS - 1
	case .Tick_Regressed: nanos = 48 * MS
	}
	return time.tick_add({}, time.Duration(nanos))
}

@(private = "file")
Host_Observer :: struct {
	regression: Host_Readings,
	entries: int,
	stopped: bool,
}

@(private = "file")
host_entry :: proc(data: rawptr, entry: host.Task_Run_Entry) {
	observer := cast(^Host_Observer)data
	observer.entries += 1
}

@(private = "file")
host_boundary :: proc(data: rawptr, task, boundary: string) {
	observer := cast(^Host_Observer)data
	switch boundary {
	case "result-ready":
		sync.atomic_store(&host_readings, Host_Readings.Before_Stop)
	case "executor-stopped":
		observer.stopped = true
		sync.atomic_store(&host_readings, observer.regression)
	}
}

@(test)
taskproof_workhost_regressing_clock_blocks_report_clearance :: proc(t: ^testing.T) {
	for regression in ([?]Host_Readings{.Wall_Regressed, .Tick_Regressed}) {
		check_regressing_host_clock(t, regression)
	}
}

@(private = "file")
check_regressing_host_clock :: proc(t: ^testing.T, regression: Host_Readings) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Fixture
	defer testing.expect(t, close_fixture(&f))
	if !start_fixture(t, &f, "idle") {return}

	sync.atomic_store(&host_readings, Host_Readings.Initial)
	service: host.Task_Run_Host
	observer := Host_Observer{regression = regression}
	// lifetime: service and observer remain live until the host joins.
	if !testing.expect(t, host.task_run_host_start(&service, .Foreground,
	   {data = &observer, entry = host_entry, notify = host_boundary}, clock = {host_wall, host_tick})) {return}
	defer host.task_run_host_join(&service)
	db := string(f.database)
	allocator := context.allocator
	job, failure := host.task_run_host_submit(&service, db, "interrupt", f.last.task, allocator)
	if !testing.expect(t, job != nil, failure) {return}
	result := host.task_run_job_wait(&service, job)
	host.task_run_host_join(&service)
	defer host.task_run_job_destroy(job, allocator)
	testing.expect_value(t, failure, "")
	if !testing.expect(t, result.confirmed, result.message, result.diagnostic) {return}

	testing.expect_value(t, observer.entries, 1)
	testing.expect(t, observer.stopped)
	testing.expect_value(t, result.code, tc.EXIT_SUCCESS)
	testing.expect_value(t, result.receipt.status, tc.Session_Status.Completed)
	testing.expect_value(t, result.receipt.task_state, "needsDecision")
	status, reason, problem := local.run_session_state(db, result.receipt.session)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, status, tc.Session_Status.Completed)
	testing.expect_value(t, reason, "")
	usage, read_error := query(&f, `SELECT json_extract(payload_json,'$.policyWallUsage')
		FROM work_evidence WHERE json_extract(payload_json,'$.kind')='workflow'`)
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, usage, `[0,"49"]`)
}
