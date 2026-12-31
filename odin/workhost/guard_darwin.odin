#+build darwin
package workhost

import "core:mem/virtual"
import "core:time"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

@(private)
Task_Run_Guard :: struct {
	task: tc.Json, // borrows the checked admission pin in the job arena
	policy: tc.Run_Policy,
	scratch: ^virtual.Arena, // owned by the synchronous delivery call
	created_at: tr.Instant,
	created_tick, progress_tick, last_tick: i64,
	last_wall: tr.Instant,
	wall_valid, tick_valid: bool,
	observation: trl.Run_Guard_Observation,
	poll_wall: tr.Instant,
	poll_tick: i64,
	polled, warning_retained, interrupted, root_running: bool,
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
	guard.policy = run.owner.guard_policy
	guard.created_at = run.owner.created_at
	guard.created_tick = task_run_tick_nanos(anchor)
	guard.last_wall = guard.created_at
	guard.last_tick = guard.created_tick
	guard.progress_tick = guard.created_tick
	guard.wall_valid = u64(guard.created_at.nanos) < u64(tr.NANOS_PER_SECOND)
	guard.tick_valid = guard.created_tick >= 0
	guard.observation.last_progress = guard.created_at
	guard.observation.facts.prior = run.owner.guard_prior
	// The admitted workflow uses only bounded, local operations. It cannot
	// invoke a provider, create a proposal or dispatch a director.
	guard.observation.facts.current.tokens = {known = true}
	guard.observation.facts.current.proposals = {known = true}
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
task_run_guard_progress :: proc(run: ^Task_Run, before_write: time.Tick, persisted_at: tr.Instant) {
	guard := &run.guard
	// Each payload consumes one of the bounded MAX_STEP_VISITS across
	// the entire root tree. Header changes and lease renewals consume none.
	// Both anchors include the time spent confirming the commit.
	guard.observation.progress_ordinal += 1
	guard.observation.last_progress = persisted_at
	guard.progress_tick = task_run_tick_nanos(before_write)
	guard.observation.facts.idle_ms = {}
	guard.warning_retained = false
}

@(private)
task_run_guard_sample :: proc(run: ^Task_Run) {
	guard := &run.guard
	now := task_run_wall(run)
	tick := task_run_tick_nanos(task_run_tick(run))
	observation := &guard.observation
	observation.observed_at = now
	wall_ms, wall_ok := task_run_wall_ms(guard.created_at, now)
	wall_idle, wall_idle_ok := task_run_wall_ms(observation.last_progress, now)
	tick_ms, tick_ok := task_run_tick_ms(guard.created_tick, tick)
	tick_idle, tick_idle_ok := task_run_tick_ms(guard.progress_tick, tick)
	guard.wall_valid = guard.wall_valid && wall_ok && wall_idle_ok && !tr.before(now, guard.last_wall)
	guard.tick_valid = guard.tick_valid && tick_ok && tick_idle_ok && tick >= guard.last_tick
	guard.last_wall, guard.last_tick = now, tick
	account := &observation.facts
	task_run_guard_count(&account.current.wall_ms, wall_ms, tick_ms, guard.wall_valid, guard.tick_valid)
	task_run_guard_count(&account.idle_ms, wall_idle, tick_idle, guard.wall_valid, guard.tick_valid)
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

@(private = "file")
task_run_guard_assess :: proc(guard: ^Task_Run_Guard) -> (interrupt, warn, valid: bool) {
	arena := virtual.arena_allocator(guard.scratch)
	assessment := tc.assess_run({task = guard.task, live = guard.observation.facts}, .Live, arena)
	defer virtual.arena_free_all(guard.scratch)
	if assessment.validity != .Valid {return false, false, false}
	violated := len(assessment.violations) != 0
	interrupt = assessment.hard_limit || (violated && guard.policy.action != .Warn)
	warn = violated && !interrupt
	return interrupt, warn, true
}

@(private)
task_run_guard_dequeued :: proc(run: ^Task_Run) {
	if !run.guard.policy.active {return}
	task_run_guard_sample(run)
	halt, _, valid := task_run_guard_assess(&run.guard)
	run.guard.interrupted = halt
	if !valid {run.guard.failure = "task guard assessment unavailable"}
}

@(private)
task_run_guard_check :: proc(run: ^Task_Run, polling := false) -> bool {
	guard := &run.guard
	if guard.interrupted || guard.failure != "" {return false}
	if !guard.policy.active {return true}
	delay := TASK_RUN_BUSY_BACKOFF
	at_cadence := polling
	for {
		task_run_guard_sample(run)
		if at_cadence && !task_run_guard_due(guard) {return true}
		guard.polled = true
		guard.poll_wall, guard.poll_tick = guard.last_wall, guard.last_tick
		halt, warn, valid := task_run_guard_assess(guard)
		if !valid {
			guard.failure = "task guard assessment unavailable"
			return false
		}
		if halt {
			guard.interrupted = true
			return false
		}
		if !warn || guard.warning_retained || !guard.root_running {return true}
		failure := trl.run_retain_guard(run.database, run.owner, guard.observation, virtual.arena_allocator(guard.scratch))
		retry := task_run_retry(failure, run.renewed, task_run_lease_window(run), &delay, run.interrupted)
		held := task_run_held(run, failure) if !retry else false
		virtual.arena_free_all(guard.scratch)
		if retry {
			at_cadence = false
			continue
		}
		if !held {
			guard.failure = "task guard observation could not be confirmed"
			return false
		}
		guard.warning_retained = true
		// The confirming write can itself cross a hard deadline.
		at_cadence = false
	}
}

@(private)
task_run_checkpoint :: proc(run: ^Task_Run, selector := false) -> bool {
	if selector && task_run_selector_stop(run) {return false}
	if !run.guard.policy.active {return true}
	return task_run_check_signal(run) && task_run_guard_check(run)
}
