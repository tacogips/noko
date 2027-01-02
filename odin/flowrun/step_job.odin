package flowrun

// What a step worker of the effect pool reads from its job.

// The clock of the run deadline; a test replaces it through effect_pool_create.
// ok is false when the clock could not be read, so a lost clock is never taken
// for time zero.
job_now_ms :: proc(job: ^Job) -> (now: u64, ok: bool) {
	if job == nil || job.owner == nil {return 0, false}
	host := &job.owner.host
	if host.sample != nil {return host.sample(host.ctx)}
	if host.now_ms == nil {return 0, false}
	return host.now_ms(host.ctx), true
}

// The largest result this job may publish. A job without a recorded kind (a
// zero effect) keeps one text.
@(private)
job_result_limit :: proc "contextless" (job: ^Job) -> int {
	if !kind_traits(job.eff.kind).recorded {return MAX_TEXT_BYTES}
	return result_limit(job.eff.kind, job.eff.ticket.wave)
}
