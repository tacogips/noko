package main

import flowrun "../../flowrun"
import cli "../../specialistcli"
import host "../../specialisthost"
import "core:mem"
import "core:mem/virtual"
import "core:time"

// Coordinator state of one run. Workers touch only their own record.
@(private = "file")
Spec_Runner :: struct {
	store:      ^host.Store,
	lease:      ^Spec_Lease,
	task_id:    string,
	grant:      ^flowrun.Grant,
	allocator:  mem.Allocator,
	records:    [flowrun.MAX_CONCURRENCY]flowrun.Agent_Rec,
	polled_ms:  u64,
	stopped:    bool,
	store_lost: bool,
	// lifetime: what one poll reads, emptied after it; spec_run destroys it. A
	// run polls for up to a day, so it cannot use the temporary allocator of the
	// caller.
	poll:       virtual.Arena,
}

@(private = "file")
spec_start :: proc(ctx: rawptr, job: ^flowrun.Job) -> bool {
	runner := (^Spec_Runner)(ctx)
	for &record in runner.records {
		if record.handle != nil {continue}
		record = flowrun.Agent_Rec{job = job, effect = job.eff, grant = runner.grant, a = runner.allocator}
		return flowrun.start_agent_worker(&record)
	}
	return false
}

@(private = "file")
spec_join :: proc(ctx: rawptr, job: ^flowrun.Job) {
	runner := (^Spec_Runner)(ctx)
	for &record in runner.records {
		if record.job == job {flowrun.join_agent_worker(&record)}
	}
}

// Every store call stays on the coordinator thread.
@(private = "file")
spec_cancelled :: proc(ctx: rawptr) -> bool {
	runner := (^Spec_Runner)(ctx)
	if runner.stopped {return true}
	if flowrun.darwin_cancelled(nil) {
		runner.stopped = true
		return true
	}
	now := flowrun.darwin_now_ms(nil)
	if runner.polled_ms != 0 && now >= runner.polled_ms && now - runner.polled_ms < flowrun.POLL_MS {return false}
	runner.polled_ms = now
	// Only a boolean leaves this procedure.
	context.temp_allocator = virtual.arena_allocator(&runner.poll)
	defer virtual.arena_free_all(&runner.poll)
	requested, status := host.is_cancel_requested(runner.store, runner.task_id)
	if status != .Ok {runner.store_lost = true}
	if runner.lease != nil && !spec_lease_renew(runner.lease) {runner.store_lost = true}
	runner.stopped = requested || runner.store_lost
	return runner.stopped
}

// Joins every worker before returning an owned result to the caller.
@(private)
spec_joined_run :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, task_id: string, prepared: ^Spec_Prepared) -> (flowrun.Run_Result, bool) {
	runner := Spec_Runner {
		store     = store,
		lease     = lease,
		task_id   = task_id,
		allocator = context.allocator,
	}
	if virtual.arena_init_growing(&runner.poll) != nil {return flowrun.Run_Result{code = .Out_Of_Memory}, true}
	defer virtual.arena_destroy(&runner.poll)
	if prepared.has_grant {runner.grant = &prepared.grant}
	deadline_ms := u64(flowrun.DEFAULT_DEADLINE_MS)
	if .Deadline_Ms in ctx.command.present {
		parsed, _ := cli.parse_i64(ctx.command.values[.Deadline_Ms])
		deadline_ms = u64(parsed)
	}
	config := flowrun.Run_Config {
		run_id      = u64(time.to_unix_nanoseconds(time.now())),
		max_steps   = flowrun.MAX_BUDGET,
		deadline_ms = deadline_ms,
		grant       = runner.grant,
	}
	callbacks := flowrun.Host {
		ctx       = &runner,
		start     = spec_start,
		join      = spec_join,
		wait      = flowrun.darwin_wait,
		now_ms    = flowrun.darwin_now_ms,
		cancelled = spec_cancelled,
	}
	// run joins every worker, so each child is reaped before the store settles.
	result := flowrun.run(prepared.plan, config, callbacks, context.allocator)
	return result, runner.store_lost
}
