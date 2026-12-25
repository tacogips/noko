#+test
#+build darwin
package flowrun

// Monitored job seam: per-job stop with a fresh token, the permanent pool
// stop kept apart, scalar outcome by value and the one-shot authenticated
// Started sink. Nothing here contacts a provider.

import "base:intrinsics"
import "core:testing"
import "../adapter"

Sink_Count :: struct {
	calls: int,
	token: u64,
}

count_sink :: proc(ctx: rawptr, token: u64) {
	c := (^Sink_Count)(ctx)
	c.calls += 1
	c.token = token
}

monitor_clock_value: u64

monitor_clock :: proc(ctx: rawptr) -> u64 {
	return intrinsics.atomic_load(&monitor_clock_value)
}

@(private = "file")
monitor_owner :: proc() -> ^Runner {
	rn := new(Runner)
	rn.host.now_ms = monitor_clock
	return rn
}

@(test)
start_sink_emits_once_for_the_begun_token :: proc(t: ^testing.T) {
	rn := monitor_owner()
	defer free(rn)
	count: Sink_Count
	job := Job{owner = rn, used = true}
	job_reset_monitor(&job, 5, Start_Sink{ctx = &count, emit = count_sink})
	testing.expect(t, !job_started(&job))
	testing.expect_value(t, job_start_accept(&job, 5), Start_Result.Emitted)
	testing.expect_value(t, job_start_accept(&job, 5), Start_Result.Repeated)
	testing.expect_value(t, count.calls, 1)
	testing.expect_value(t, count.token, u64(5))
	testing.expect(t, job_started(&job))
}

@(test)
start_sink_rejects_stale_unarmed_and_retired :: proc(t: ^testing.T) {
	rn := monitor_owner()
	defer free(rn)
	count: Sink_Count
	job := Job{owner = rn, used = true}
	job_reset_monitor(&job, 7, Start_Sink{ctx = &count, emit = count_sink})
	testing.expect_value(t, job_start_accept(&job, 6), Start_Result.Stale)
	testing.expect_value(t, job_start_accept(&job, 0), Start_Result.Stale)
	testing.expect_value(t, job_start_accept(nil, 7), Start_Result.Stale)
	testing.expect_value(t, count.calls, 0)
	testing.expect(t, !job_started(&job))

	// A rejected stale call does not consume the armed slot.
	testing.expect_value(t, job_start_accept(&job, 7), Start_Result.Emitted)

	// After the join a late callback with the old token is stale.
	job_retire_monitor(&job)
	job_reset_monitor(&job, 8, Start_Sink{ctx = &count, emit = count_sink})
	testing.expect_value(t, job_start_accept(&job, 7), Start_Result.Stale)
	job_retire_monitor(&job)
	testing.expect_value(t, job_start_accept(&job, 8), Start_Result.Stale)
	testing.expect_value(t, count.calls, 1)

	// A job begun without a sink is never armed.
	job_reset_monitor(&job, 9, {})
	testing.expect_value(t, job_start_accept(&job, 9), Start_Result.Not_Armed)
	testing.expect(t, !job_started(&job))
	testing.expect_value(t, count.calls, 1)
}

@(test)
job_stop_needs_the_live_token_and_spares_the_pool :: proc(t: ^testing.T) {
	rn := monitor_owner()
	defer free(rn)
	job := Job{owner = rn, used = true}
	job_reset_monitor(&job, 3, {})
	testing.expect_value(t, job_request_stop(&job, 0, 10, 0), Stop_Result.Bad_Request)
	testing.expect_value(t, job_request_stop(&job, 3, max(u64), 1), Stop_Result.Bad_Request)
	testing.expect_value(t, job_request_stop(&job, 2, 10, 0), Stop_Result.Stale_Token)
	testing.expect(t, !job_stop_requested(&job))
	testing.expect_value(t, job_request_stop(&job, 3, 10, 0), Stop_Result.Applied)
	testing.expect(t, job_stop_requested(&job))
	testing.expect_value(t, job_stop_source(&job), Stop_Source.Job)
	testing.expect_value(t, intrinsics.atomic_load(&rn.stop), u32(0))

	// A successor begun in the same slot gets a fresh token and no stop.
	job_retire_monitor(&job)
	job_reset_monitor(&job, 4, {})
	testing.expect(t, !job_stop_requested(&job))
	testing.expect_value(t, job_stop_source(&job), Stop_Source.None)
	testing.expect_value(t, job_request_stop(&job, 3, 10, 0), Stop_Result.Stale_Token)
	testing.expect(t, !job_stop_requested(&job))

	// A finished or retired job takes no stop.
	intrinsics.atomic_store(&job.done, 1)
	testing.expect_value(t, job_request_stop(&job, 4, 10, 0), Stop_Result.Not_Running)
	job.used = false
	testing.expect_value(t, job_request_stop(&job, 4, 10, 0), Stop_Result.Not_Running)

	// The pool stop stays distinct and permanent.
	job.used = true
	intrinsics.atomic_store(&rn.stop, 1)
	testing.expect_value(t, job_stop_source(&job), Stop_Source.Pool)
	testing.expect(t, job_stop_requested(&job))
}

@(test)
job_stop_drains_before_it_forces :: proc(t: ^testing.T) {
	rn := monitor_owner()
	defer free(rn)
	job := Job{owner = rn, used = true}
	job_reset_monitor(&job, 11, {})
	intrinsics.atomic_store(&monitor_clock_value, 1000)
	testing.expect_value(t, job_request_stop(&job, 11, 1000, 500), Stop_Result.Applied)
	testing.expect(t, !job_stop_requested(&job))
	testing.expect_value(t, job_stop_source(&job), Stop_Source.None)
	intrinsics.atomic_store(&monitor_clock_value, 1499)
	testing.expect(t, !job_stop_requested(&job))
	// A second request never extends the window.
	testing.expect_value(t, job_request_stop(&job, 11, 1499, 500), Stop_Result.Applied)
	intrinsics.atomic_store(&monitor_clock_value, 1500)
	testing.expect(t, job_stop_requested(&job))
	testing.expect_value(t, job_stop_source(&job), Stop_Source.Job)
	// Zero drain forces a draining job at once.
	job_reset_monitor(&job, 12, {})
	testing.expect_value(t, job_request_stop(&job, 12, 0, 5000), Stop_Result.Applied)
	testing.expect(t, !job_stop_requested(&job))
	testing.expect_value(t, job_request_stop(&job, 12, 0, 0), Stop_Result.Applied)
	testing.expect(t, job_stop_requested(&job))
}

@(test)
scalars_are_copied_by_value_and_unset_without_an_outcome :: proc(t: ^testing.T) {
	testing.expect(t, scalars_of(nil) == Job_Scalars{})
	o := adapter.Step_Outcome{reason = .Refused, cleanup = .Failed, unknown_outcome = true, turn_ran = true, result_text = "secret"}
	s := scalars_of(&o)
	o.reason = .Process_Failed
	o.unknown_outcome = false
	testing.expect(t, s.valid && s.reason == .Provider_Refused && s.unknown_outcome && s.turn_ran)
	testing.expect(t, !s.turn_completed)
	testing.expect_value(t, s.cleanup, Cleanup_Class.Failed)
	// Completion needs the full evidence and a clean teardown.
	full := adapter.Step_Outcome{turn_completed = true, evidence = adapter.ALL_EVIDENCE, cleanup = .Succeeded}
	testing.expect(t, scalars_of(&full).turn_completed)
	full.cleanup_failed = true
	testing.expect(t, !scalars_of(&full).turn_completed)
	partial := adapter.Step_Outcome{turn_completed = true, cleanup = .Succeeded}
	testing.expect(t, !scalars_of(&partial).turn_completed)
}

@(test)
adapter_reasons_map_into_closed_classes :: proc(t: ^testing.T) {
	testing.expect_value(t, reason_class(.None), Reason_Class.Completed)
	testing.expect_value(t, reason_class(.Refused), Reason_Class.Provider_Refused)
	testing.expect_value(t, reason_class(.Truncated), Reason_Class.Provider_Refused)
	testing.expect_value(t, reason_class(.Cancelled), Reason_Class.Cancelled)
	testing.expect_value(t, reason_class(.Timed_Out), Reason_Class.Timed_Out)
	testing.expect_value(t, reason_class(.Process_Failed), Reason_Class.Failed)
	testing.expect_value(t, reason_class(.Contract_Violation), Reason_Class.Other)
	testing.expect_value(t, reason_class(.Duplicate_Dispatch), Reason_Class.Other)
	testing.expect_value(t, reason_class(adapter.Reason(250)), Reason_Class.Other)
	testing.expect_value(t, cleanup_class(.Unnecessary), Cleanup_Class.Unnecessary)
	testing.expect_value(t, cleanup_class(.Succeeded), Cleanup_Class.Succeeded)
	testing.expect_value(t, cleanup_class(.Unobserved), Cleanup_Class.Unobserved)
	testing.expect_value(t, cleanup_class(adapter.Cleanup_State(9)), Cleanup_Class.Failed)
	for r in adapter.Reason {
		// Only a completed adapter step may be classed Completed.
		testing.expect_value(t, reason_class(r) == .Completed, r == .None)
	}
}

@(test)
pool_tokens_are_fresh_and_slots_reuse_after_join :: proc(t: ^testing.T) {
	a := context.allocator
	pool, perr := new(Effect_Pool, a)
	if !testing.expect(t, perr == nil && pool != nil) {
		return
	}
	defer {
		effect_pool_destroy(pool)
		free(pool, a)
	}
	testing.expect(t, effect_pool_create(pool, a, 9, native_now_ms(), 60000))
	g := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "m"}
	eff := Effect{ticket = {run_id = 9, serial = 1}, kind = .Agent, step_id = "a", node_id = "ag", input = "x"}
	count: Sink_Count
	job1, ok1 := effect_pool_begin_monitored(pool, eff, &g, Start_Sink{ctx = &count, emit = count_sink})
	if !testing.expect(t, ok1 && job1 != nil) {
		return
	}
	tok1 := job_token(job1)
	testing.expect(t, tok1 != 0)
	testing.expect_value(t, effect_pool_stop_job(pool, job1, tok1 + 1, 0), Stop_Result.Stale_Token)
	testing.expect_value(t, effect_pool_stop_job(pool, job1, tok1, 0), Stop_Result.Applied)
	testing.expect(t, !effect_pool_stopped(pool))
	effect_pool_join(pool, job1)
	testing.expect_value(t, job_token(job1), u64(0))
	testing.expect(t, job1.scalars.valid == false || job1.scalars.reason != .Completed)
	testing.expect(t, !job_started(job1)) // no accepted callback ever ran
	testing.expect_value(t, effect_pool_stop_job(pool, job1, tok1, 0), Stop_Result.Not_Running)

	eff.ticket.serial = 2
	job2, ok2 := effect_pool_begin_monitored(pool, eff, &g, Start_Sink{ctx = &count, emit = count_sink})
	if !testing.expect(t, ok2 && job2 != nil) {
		return
	}
	tok2 := job_token(job2)
	testing.expect(t, tok2 > tok1)
	testing.expect_value(t, job_stop_source(job2) == .Pool, false)
	testing.expect_value(t, effect_pool_stop_job(pool, job2, tok1, 0), Stop_Result.Stale_Token)
	effect_pool_join(pool, job2)
	testing.expect_value(t, count.calls, 0)

	// The legacy begin still works and takes no sink.
	job3, ok3 := effect_pool_begin(pool, eff, &g)
	testing.expect(t, ok3 && job3 != nil && job3.start_sink.emit == nil)
	effect_pool_request_stop(pool)
	testing.expect(t, effect_pool_stopped(pool))
	effect_pool_drain(pool)
}
