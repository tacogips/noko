package flowrun

// One admitted terminal step with caller supplied incoming text
// (docs/migration/noko-catalog-single-step.md). Issue, settlement, revocation
// and drain are the runner's own. Nothing but the entry step can run.

import "core:mem"

run_seeded :: proc(plan: ^Plan, incoming: string, cfg: Run_Config, host: Host, a: mem.Allocator) -> (res: Run_Result) {
	res.a = a
	if plan == nil || !plan.admitted || cfg.run_id == 0 || host.now_ms == nil ||
	   plan.entry >= u32(len(plan.steps)) || plan.steps[plan.entry].succ != .Finish ||
	   plan.steps[plan.entry].has_q {
		res.code = .Internal
		return
	}
	if cfg.deadline_ms < 1 || cfg.deadline_ms > MAX_DEADLINE_MS || len(incoming) > MAX_TEXT_BYTES {
		res.code = .Usage
		return
	}
	sched, admitted := sched_init(plan, cfg.run_id, 1)
	if !admitted {
		res.code = .Usage
		return
	}
	// Authority is checked for the whole plan before the first effect.
	if plan.agents > 0 && cfg.grant == nil {
		res.code = .Denied
		return
	}
	if g := cfg.grant; g != nil {
		if !abs_path_ok(g.executable, MAX_PATH_BYTES) ||
		   !abs_path_ok(g.working_dir, MAX_WORKDIR_BYTES) ||
		   !abs_path_ok(g.home, MAX_HOME_BYTES) ||
		   (len(g.model) != 0 && !grant_model_ok(g)) {
			res.code = .Usage
			return
		}
	}
	rn, err := new(Runner, a)
	if err != nil {
		res.code = .Out_Of_Memory
		return
	}
	defer {
		mem.zero_explicit(rn, size_of(Runner))
		free(rn, a)
	}
	final, ferr := make([]u8, MAX_JOINED_BYTES, a)
	if ferr != nil {
		res.code = .Out_Of_Memory
		return
	}
	rn.plan, rn.sched, rn.host, rn.grant = plan, sched, host, cfg.grant
	rn.run_id, rn.budget_ms, rn.final = cfg.run_id, cfg.deadline_ms, final
	rn.cur_len = copy(rn.cur[rn.cur_idx][:], transmute([]u8)incoming)
	rn.start_ms = host.now_ms(host.ctx)

	runner_loop(rn)
	drain(rn)

	res.term = rn.sched.cause
	res.code = term_code(rn.sched.cause)
	res.used = rn.sched.used
	if rn.sched.cause == .Succeeded {
		res.output, res.len = rn.final, rn.final_len
	} else {
		mem.zero_explicit(raw_data(final), len(final))
		delete(final, a)
	}
	return
}
