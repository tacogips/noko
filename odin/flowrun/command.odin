#+build darwin
package flowrun

// The effect seam of the durable effect pool
// (docs/migration/noko-command-steps.md section 6.3). The host injects the
// worker, so this package never runs a program itself. A later effect kind
// supplies another worker and keeps the pool, stop and completion handling.

// run executes on the job's worker thread and ends with exactly one of
// job_command_done, job_command_lost or job_command_stopped.
Command_Worker :: struct {
	ctx: rawptr,
	run: proc(ctx: rawptr, job: ^Job),
	stop: proc(ctx: rawptr), // coordinator-only, may be invoked repeatedly until join
}

effect_pool_begin_command :: proc(pool: ^Effect_Pool, eff: Effect, w: Command_Worker) -> (^Job, bool) {
	if pool == nil || pool.rn == nil || w.run == nil || !kind_traits(eff.kind).recorded || eff.kind == .Agent ||
	   pool.last_token == max(u64) || len(eff.input) > MAX_JOINED_BYTES {
		return nil, false
	}
	for k in 0 ..< len(pool.rn.jobs) {
		job := &pool.rn.jobs[k]
		if job.used {
			continue
		}
		copy(pool.inputs[k][:], eff.input)
		eff2 := eff
		eff2.input = string(pool.inputs[k][:len(eff.input)])
		job.grant = nil
		job.turn = nil
		job.bind = nil
		job.command = w
		job.command_failed = false
		job.owner = pool.rn
		job.used = true
		job.done = 0
		job.n = 0
		job.status = .Internal
		job.verified = false
		job.nonlaunch = false
		job.usage = {}
		job.recovery = false
		job.eff = eff2
		job_reset_monitor(job, pool.last_token + 1, {})
		job.turn_ms = 0
		if w.stop != nil && effect_pool_stopped(pool) {w.stop(w.ctx)}
		if !host_start(&pool.rc, job) {
			job_retire_monitor(job)
			job.used = false
			job.command = {}
			return nil, false
		}
		pool.last_token += 1
		return job, true
	}
	return nil, false
}

// The cancel poll of a command worker: ctx is the job. True once this attempt,
// the pool or the process was told to stop.
job_cancelled :: proc(ctx: rawptr) -> bool {
	return job_cancel_requested(ctx)
}

// The command ended. text is the step text, or the report when it failed.
job_command_done :: proc(job: ^Job, text: []u8, failed: bool) {
	job.command_failed = failed
	job_complete(job, .Failed if failed else .Ok, text)
}

// No result. nonlaunch means the program certainly did not run.
job_command_lost :: proc(job: ^Job, nonlaunch: bool) {
	job.nonlaunch = nonlaunch
	job_complete(job, .Failed, nil)
}

// Stopped here: the coordinator's cancel sample decides the run.
job_command_stopped :: proc(job: ^Job) {
	job_complete(job, .Cancelled, nil)
}
