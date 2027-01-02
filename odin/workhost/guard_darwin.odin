#+build darwin
package workhost

import "core:mem/virtual"
import "core:time"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

@(private)
Task_Run_Guard :: struct {
	policy: tc.Run_Policy,
	scratch: ^virtual.Arena, // owned by the synchronous delivery call
	progress: trl.Run_Guard_Progress,
	measurement: trl.Run_Guard_Measurement,
	created_tick, progress_tick, last_tick: i64,
	last_wall: tr.Instant,
	wall_valid, tick_valid: bool,
	observation: trl.Run_Guard_Observation,
	poll_wall: tr.Instant,
	poll_tick: i64,
	polled, interrupted: bool,
	failure: string,
}

@(private)
task_run_wall :: proc(run: ^Task_Run) -> tr.Instant {
	return run.clock.wall() if run.clock.wall != nil else task_run_now()
}

@(private)
task_run_tick :: proc(run: ^Task_Run) -> time.Tick {
	return run.clock.monotonic() if run.clock.monotonic != nil else time.tick_now()
}

@(private = "file")
task_run_tick_nanos :: proc(tick: time.Tick) -> i64 {
	// Measuring from zero avoids subtracting two unvalidated tick readings.
	return i64(time.tick_diff({}, tick))
}

@(private)
task_run_guard_start :: proc(run: ^Task_Run, anchor: time.Tick) {
	guard := &run.guard
	guard.policy = run.owner.policy
	guard.progress = {created = run.owner.created, last_progress = run.owner.created}
	guard.created_tick = task_run_tick_nanos(anchor)
	guard.last_wall = guard.progress.created
	guard.last_tick = guard.created_tick
	guard.progress_tick = guard.created_tick
	guard.wall_valid = u64(guard.progress.created.nanos) < u64(tr.NANOS_PER_SECOND)
	guard.tick_valid = guard.created_tick >= 0
}

@(private = "file")
task_run_wall_ms :: proc(start, end: tr.Instant) -> (u64, bool) {
	if u64(start.nanos) >= u64(tr.NANOS_PER_SECOND) || u64(end.nanos) >= u64(tr.NANOS_PER_SECOND) ||
	   tr.before(end, start) {return 0, false}
	nanos := (i128(end.seconds) - i128(start.seconds)) * i128(tr.NANOS_PER_SECOND) +
		i128(end.nanos) - i128(start.nanos)
	ms := nanos / i128(tc.NANOS_PER_MILLI)
	if ms > i128(max(u64)) {return 0, false}
	return u64(ms), true
}

@(private = "file")
task_run_tick_ms :: proc(start, end: i64) -> (u64, bool) {
	if start < 0 || end < start {return 0, false}
	return u64(end - start) / u64(tc.NANOS_PER_MILLI), true
}

@(private)
task_run_guard_progress :: proc(run: ^Task_Run, before_write: i64, persisted_at: tr.Instant) {
	guard := &run.guard
	// Each payload consumes one of the bounded MAX_STEP_VISITS across
	// the entire root tree. Header changes and lease renewals consume none.
	// Both anchors include the time spent confirming the commit.
	guard.progress.ordinal += 1
	guard.measurement.ordinal = guard.progress.ordinal
	guard.progress.last_progress = persisted_at
	guard.progress_tick = before_write
	guard.measurement.idle_ms = {}
}

@(private)
task_run_guard_sample :: proc(run: ^Task_Run) {
	guard := &run.guard
	now := task_run_wall(run)
	tick := task_run_tick_nanos(task_run_tick(run))
	wall_ms, wall_ok := task_run_wall_ms(guard.progress.created, now)
	wall_idle, wall_idle_ok := task_run_wall_ms(guard.progress.last_progress, now)
	tick_ms, tick_ok := task_run_tick_ms(guard.created_tick, tick)
	tick_idle, tick_idle_ok := task_run_tick_ms(guard.progress_tick, tick)
	guard.wall_valid = guard.wall_valid && wall_ok && wall_idle_ok && !tr.before(now, guard.last_wall)
	guard.tick_valid = guard.tick_valid && tick_ok && tick_idle_ok && tick >= guard.last_tick
	guard.last_wall, guard.last_tick = now, tick
	task_run_guard_count(&guard.measurement.wall_ms, wall_ms, tick_ms, guard.wall_valid, guard.tick_valid)
	task_run_guard_count(&guard.measurement.idle_ms, wall_idle, tick_idle, guard.wall_valid, guard.tick_valid)
}

@(private = "file")
task_run_guard_count :: proc(fact: ^tc.Count_Fact, wall, tick: u64, wall_valid, tick_valid: bool) {
	// Preserve proven lower bounds even if a later reading regresses.
	if wall_valid {fact.value = max(fact.value, wall)}
	if tick_valid {fact.value = max(fact.value, tick)}
	fact.known = wall_valid && tick_valid
}

@(private = "file")
task_run_guard_due :: proc(guard: ^Task_Run_Guard) -> bool {
	if !guard.polled || !guard.wall_valid || !guard.tick_valid {return true}
	wall, wall_ok := task_run_wall_ms(guard.poll_wall, guard.last_wall)
	tick, tick_ok := task_run_tick_ms(guard.poll_tick, guard.last_tick)
	interval := guard.policy.monitor_ms
	if interval == 0 {interval = 10}
	if guard.policy.max_wall_ms.enabled {interval = min(interval, 10)}
	return !wall_ok || !tick_ok || max(wall, tick) >= interval
}

// The writer owns policy assessment, including durable proposals and lease
// precedence. For an execution record it assesses and commits in one transaction.
@(private)
task_run_guard_check :: proc(run: ^Task_Run, polling := false, record: ^trl.Run_Record = nil) -> bool {
	guard := &run.guard
	if guard.interrupted || guard.failure != "" || run.stop != .None {return false}
	if !guard.policy.active {return true}
	delay := TASK_RUN_BUSY_BACKOFF
	for {
		task_run_guard_sample(run)
		if polling && !task_run_guard_due(guard) {return true}
		started := guard.last_tick
		observation, failure, refusal := trl.run_guard_checkpoint(run.database, run.owner,
			guard.measurement, guard.last_wall, virtual.arena_allocator(guard.scratch), record)
		retry := task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, run.interrupted)
		virtual.arena_free_all(guard.scratch)
		if retry {
			if !task_run_check_signal(run) {return false}
			continue
		}
		if failure != "" {
			_ = task_run_held(run, failure)
			if refusal != .None {run.stop = refusal}
			guard.failure = "task guard checkpoint could not be confirmed"
			return false
		}
		guard.polled = true
		guard.poll_wall, guard.poll_tick = guard.last_wall, guard.last_tick
		if observation.interrupt {
			guard.observation = observation
			guard.interrupted = true
			return false
		}
		if record != nil && record.payload != "" {
			task_run_guard_progress(run, started, observation.observed_at)
		}
		return true
	}
}

@(private)
task_run_checkpoint :: proc(run: ^Task_Run, selector := false) -> bool {
	if selector && task_run_selector_stop(run) {return false}
	if !run.guard.policy.active {return true}
	return task_run_check_signal(run) && task_run_guard_check(run)
}
