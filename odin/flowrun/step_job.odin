package flowrun

// What a step worker of the effect pool reads from its job.

// The clock of the run deadline; a test replaces it through effect_pool_create.
job_now_ms :: proc(job: ^Job) -> (now: u64, ok: bool) {
	if job == nil || job.owner == nil || job.owner.host.now_ms == nil {return 0, false}
	return job.owner.host.now_ms(job.owner.host.ctx), true
}

// The largest result this job may publish. A job without a recorded kind (a
// zero effect) keeps one text.
@(private)
job_result_limit :: proc "contextless" (job: ^Job) -> int {
	if !kind_traits(job.eff.kind).recorded {return MAX_TEXT_BYTES}
	return result_limit(job.eff.kind, job.eff.ticket.wave)
}
