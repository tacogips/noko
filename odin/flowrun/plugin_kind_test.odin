#+test
#+build darwin
package flowrun

import "core:testing"

@(private = "file")
Sized :: struct {
	bytes: []u8,
}

@(private = "file")
sized_work :: proc(ctx: rawptr, job: ^Job) {
	job_command_done(job, (^Sized)(ctx).bytes, false)
}

@(test)
a_plugin_job_has_the_declared_repeat_and_both_limits :: proc(t: ^testing.T) {
	traits := kind_traits(.Plugin)
	testing.expect(t, traits.input && traits.recorded && traits.evidence && traits.versioned)
	testing.expect(t, traits.repeat == .Declared && traits.limit == 65536)

	a := context.allocator
	plan := new(Plan, a)
	defer free(plan, a)
	plan.nodes[0].kind = .Plugin
	plan.steps[0].node = 0
	testing.expect(t, !plan_repeatable(plan, 0))
	plan.nodes[0].repeatable = true
	testing.expect(t, plan_repeatable(plan, 0))

	bytes := make([]u8, 65537, a)
	defer delete(bytes, a)
	for &b in bytes {b = 'x'}
	pool := new(Effect_Pool, a)
	defer free(pool, a)
	defer effect_pool_destroy(pool)
	if !testing.expect(t, effect_pool_create(pool, a, 9, native_now_ms(), 60000)) {return}
	Want :: struct {wave: u32, size: int, kept: bool}
	wants := [?]Want{{0, 4097, true}, {0, 65536, true}, {0, 65537, false}, {1, 4096, true}, {1, 4097, false}}
	for want in wants {
		sized := Sized{bytes[:want.size]}
		eff := Effect{kind = .Plugin, ticket = {run_id = 9, serial = 1, wave = want.wave}}
		job, started := effect_pool_begin_command(pool, eff, {ctx = &sized, run = sized_work})
		if !testing.expect(t, started) {return}
		effect_pool_join(pool, job)
		testing.expectf(t, job_verified(job) == want.kept && job.n == (want.size if want.kept else 0),
			"wave %d size %d: n %d", want.wave, want.size, job.n)
	}
}
