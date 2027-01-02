#+test
#+build darwin
package flowrun

import "core:testing"

@(test)
kind_traits_keep_the_agent_and_command_rules :: proc(t: ^testing.T) {
	agent := kind_traits(.Agent)
	testing.expect(t, agent.input && agent.recorded && !agent.evidence && !agent.versioned)
	testing.expect(t, agent.repeat == .Never && agent.limit == 4096)
	command := kind_traits(.Command)
	testing.expect(t, command.input && command.recorded && command.evidence && command.versioned)
	testing.expect(t, command.repeat == .Declared && command.limit == 4096)
	nap := kind_traits(.Sleep)
	testing.expect(t, !nap.input && nap.recorded && !nap.evidence && nap.versioned)
	testing.expect(t, nap.repeat == .Always && nap.limit == 4096)
	step := kind_traits(.Data)
	testing.expect(t, step.input && step.recorded && step.evidence && step.versioned)
	testing.expect(t, step.repeat == .Always && step.limit == 65536)
	for kind in ([?]Node_Kind{.Literal, .Pass, .Fail}) {
		testing.expect(t, kind_traits(kind) == Kind_Traits{})
	}
}

@(private = "file")
Sized :: struct {
	bytes: []u8,
}

@(private = "file")
sized_work :: proc(ctx: rawptr, job: ^Job) {
	job_command_done(job, (^Sized)(ctx).bytes, false)
}

@(test)
a_data_job_keeps_its_larger_result_only_outside_a_wave :: proc(t: ^testing.T) {
	a := context.allocator
	bytes := make([]u8, 65537, a)
	defer delete(bytes, a)
	for &b in bytes {b = 'x'}
	pool := new(Effect_Pool, a)
	defer free(pool, a)
	defer effect_pool_destroy(pool)
	if !testing.expect(t, effect_pool_create(pool, a, 9, native_now_ms(), 60000)) {return}
	Want :: struct {kind: Node_Kind, wave: u32, size: int, kept: bool}
	wants := [?]Want{
		{.Data, 0, 4097, true},
		{.Data, 0, 65536, true},
		{.Data, 0, 65537, false},
		{.Data, 1, 4096, true},
		{.Data, 1, 4097, false},
		{.Command, 0, 4097, false},
	}
	for want in wants {
		sized := Sized{bytes[:want.size]}
		eff := Effect{kind = want.kind, ticket = {run_id = 9, serial = 1, wave = want.wave}}
		job, started := effect_pool_begin_command(pool, eff, {ctx = &sized, run = sized_work})
		if !testing.expect(t, started) {return}
		effect_pool_join(pool, job)
		testing.expectf(t, job_verified(job) == want.kept && job.n == (want.size if want.kept else 0),
			"kind %v wave %d size %d: n %d", want.kind, want.wave, want.size, job.n)
	}
}

@(private = "file")
nothing_work :: proc(ctx: rawptr, job: ^Job) {
	job_command_stopped(job)
}

@(test)
the_pool_starts_every_recorded_kind_but_agent :: proc(t: ^testing.T) {
	a := context.allocator
	pool := new(Effect_Pool, a)
	defer free(pool, a)
	defer effect_pool_destroy(pool)
	if !testing.expect(t, effect_pool_create(pool, a, 9, native_now_ms(), 60000)) {return}
	for kind in ([?]Node_Kind{.Command, .Sleep, .Data}) {
		job, started := effect_pool_begin_command(pool, {kind = kind}, {run = nothing_work})
		if !testing.expect(t, started) {return}
		effect_pool_join(pool, job)
	}
	for kind in ([?]Node_Kind{.Literal, .Pass, .Fail, .Agent}) {
		_, started := effect_pool_begin_command(pool, {kind = kind}, {run = nothing_work})
		testing.expectf(t, !started, "kind %v started", kind)
	}
}

@(private = "file")
Clock :: struct {
	seen: u64,
	ok:   bool,
}

@(private = "file")
fixed_now :: proc(ctx: rawptr) -> u64 {
	return 1234
}

@(private = "file")
clock_work :: proc(ctx: rawptr, job: ^Job) {
	c := (^Clock)(ctx)
	c.seen, c.ok = job_now_ms(job)
	job_command_stopped(job)
}

@(test)
job_clock_is_the_pool_clock :: proc(t: ^testing.T) {
	a := context.allocator
	pool := new(Effect_Pool, a)
	defer free(pool, a)
	defer effect_pool_destroy(pool)
	if !testing.expect(t, effect_pool_create(pool, a, 9, 1000, 60000, fixed_now)) {return}
	clock: Clock
	job, started := effect_pool_begin_command(pool, {kind = .Sleep}, {ctx = &clock, run = clock_work})
	if !testing.expect(t, started) {return}
	// The join orders the worker's writes before these reads.
	effect_pool_join(pool, job)
	testing.expect(t, clock.ok && clock.seen == 1234)
	_, known := job_now_ms(nil)
	testing.expect(t, !known)

	// A checked clock decides validity: a lost read is not time zero, and a
	// real zero is a time. now_fn stays the run's clock.
	for valid in ([2]bool{false, true}) {
		reading := Clock{ok = valid}
		lost := new(Effect_Pool, a)
		defer free(lost, a)
		defer effect_pool_destroy(lost)
		if !testing.expect(t, effect_pool_create(lost, a, 9, 1000, 60000, fixed_now, &reading, checked_now)) {return}
		clock = {seen = 7, ok = !valid}
		job, started = effect_pool_begin_command(lost, {kind = .Sleep}, {ctx = &clock, run = clock_work})
		if !testing.expect(t, started) {return}
		effect_pool_join(lost, job)
		testing.expectf(t, clock.ok == valid && clock.seen == 0, "valid %v: %v %d", valid, clock.ok, clock.seen)
	}
}

@(private = "file")
checked_now :: proc(ctx: rawptr) -> (u64, bool) {
	return 0, (^Clock)(ctx).ok
}

@(test)
records_steps_repeat_only_when_marked :: proc(t: ^testing.T) {
	traits := kind_traits(.Records)
	testing.expect(t, traits.input && traits.recorded && traits.evidence && traits.versioned)
	testing.expect(t, traits.repeat == .Declared && traits.limit == 65536)
	plan := new(Plan)
	defer free(plan)
	plan.nodes[0] = {kind = .Records}
	plan.nodes[1] = {kind = .Records, repeatable = true}
	plan.steps[1].node = 1
	testing.expect(t, !plan_repeatable(plan, 0))
	testing.expect(t, plan_repeatable(plan, 1))
}

@(test)
git_traits_and_limit :: proc(t: ^testing.T) {
	step := kind_traits(.Git)
	testing.expect(t, step.input && step.recorded && step.evidence && step.versioned)
	// Declared: it has outside effects and repeats only because it reconciles.
	testing.expect(t, step.repeat == .Declared && step.limit == 65536)
	testing.expect_value(t, result_limit(.Git, 0), 65536)
	testing.expect_value(t, result_limit(.Git, 1), 4096)
}
