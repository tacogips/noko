package workflowhttp

import "core:mem"
import fr "../flowrun"
import "../httpturns"

// The real host. The pool is used only as the owner of the native worker host
// of odin/flowrun: its Runner never starts a job of its own.
run_native :: proc(plan: ^fr.Plan, cfg: fr.Run_Config, g: Grant, credential: string, revoke: httpturns.Revoke, a: mem.Allocator) -> fr.Run_Result {
	bound: Bound
	if code := bind_plan(plan, g, &bound); code != .None {
		return {code = code, a = a}
	}
	return run_native_bound(plan, &bound, cfg, g, credential, revoke, a)
}

@(private)
run_native_bound :: proc(plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, g: Grant, credential: string, revoke: httpturns.Revoke, a: mem.Allocator) -> fr.Run_Result {
	pool, err := new(fr.Effect_Pool, a)
	if err != nil {
		return {code = .Out_Of_Memory, a = a}
	}
	defer free(pool, a)
	if !fr.effect_pool_create(pool, a, RUN_ID, fr.native_now_ms(), cfg.deadline_ms) {
		return {code = .Out_Of_Memory, a = a}
	}
	defer fr.effect_pool_destroy(pool)
	return run_bound(plan, bound, cfg, pool.rn.host, g, credential, revoke, a)
}
