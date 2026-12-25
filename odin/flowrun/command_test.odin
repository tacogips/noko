#+test
#+build darwin
package flowrun

import "core:testing"
import "core:time"

@(private = "file")
Probe :: struct {
	seen: [16]u8,
	n:    int,
	mode: int,
}

@(private = "file")
probe_work :: proc(ctx: rawptr, job: ^Job) {
	p := (^Probe)(ctx)
	p.n = copy(p.seen[:], job.eff.input)
	switch p.mode {
	case 0: job_command_done(job, transmute([]u8)string("out"), false)
	case 1: job_command_done(job, transmute([]u8)string("report"), true)
	case 2: job_command_lost(job, true)
	case 3: job_command_lost(job, false)
	case: job_command_stopped(job)
	}
}

@(private = "file")
settle :: proc(pool: ^Effect_Pool) -> ^Job {
	for _ in 0 ..< 3000 {
		if job := effect_pool_take_ready(pool); job != nil {return job}
		time.sleep(time.Millisecond)
	}
	return nil
}

@(test)
a_command_job_reports_each_end_and_copies_its_input :: proc(t: ^testing.T) {
	a := context.allocator
	pool := new(Effect_Pool, a)
	defer free(pool, a)
	defer effect_pool_destroy(pool)
	if !testing.expect(t, effect_pool_create(pool, a, 9, native_now_ms(), 60000)) {return}
	Want :: struct {status: Status, verified, failed, nonlaunch: bool, text: string}
	wants := [?]Want{
		{.Ok, true, false, false, "out"},
		{.Failed, false, true, false, "report"},
		{.Failed, false, false, true, ""},
		{.Failed, false, false, false, ""},
		{.Cancelled, false, false, false, ""},
	}
	for want, mode in wants {
		probe := Probe{mode = mode}
		input := [2]u8{'i', 'n'}
		job, started := effect_pool_begin_command(pool, {kind = .Command, input = string(input[:])}, {ctx = &probe, run = probe_work})
		if !testing.expect(t, started) {return}
		input = {'x', 'x'} // the worker reads the pool's own copy
		done := settle(pool)
		if !testing.expect(t, done == job) {return}
		effect_pool_join(pool, job)
		testing.expect_value(t, job.status, want.status)
		testing.expect(t, job_verified(job) == want.verified && job.command_failed == want.failed && job.nonlaunch == want.nonlaunch)
		testing.expect_value(t, string(job.out[:job.n]), want.text)
		testing.expect_value(t, string(probe.seen[:probe.n]), "in")
	}
	// Only a command effect with a worker starts here.
	_, started := effect_pool_begin_command(pool, {kind = .Agent}, {run = probe_work})
	testing.expect(t, !started)
	_, started = effect_pool_begin_command(pool, {kind = .Command}, {})
	testing.expect(t, !started)
}
