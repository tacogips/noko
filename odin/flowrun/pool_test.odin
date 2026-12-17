#+build darwin
package flowrun

// Pool authority isolation: each begun job carries its own grant copy, so
// beginning a second effect (even with a different grant) must not change
// the authority the first live worker reads. The executable is /bin/false,
// so each worker terminates promptly with no protocol success; the test
// only inspects the per-job grant bindings and then drains the pool.

import "core:testing"

@(test)
pool_per_job_grant_isolation :: proc(t: ^testing.T) {
	a := context.allocator
	pool, perr := new(Effect_Pool, a)
	testing.expect(t, perr == nil && pool != nil)
	if pool == nil {
		return
	}
	defer {
		effect_pool_destroy(pool)
		free(pool, a)
	}
	testing.expect(t, effect_pool_create(pool, a, 9, 0, 60000))
	testing.expect(t, pool.rn.grant == nil)

	ga := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "model-a"}
	gb := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "model-b"}
	effa := Effect{
		ticket = {run_id = 9, serial = 1},
		kind = .Agent, step_id = "a", node_id = "ag", input = "one",
	}
	effb := Effect{
		ticket = {run_id = 9, serial = 2, item = 1},
		kind = .Agent, step_id = "a", node_id = "ag", input = "two",
	}
	job_a, started_a := effect_pool_begin(pool, effa, &ga)
	testing.expect(t, started_a && job_a != nil)
	job_b, started_b := effect_pool_begin(pool, effb, &gb)
	testing.expect(t, started_b && job_b != nil)
	if job_a != nil && job_b != nil {
		testing.expect(t, job_a != job_b)
		testing.expect(t, job_a.grant != nil && job_b.grant != nil)
		testing.expect(t, job_a.grant != job_b.grant)
		if job_a.grant != nil {
			testing.expect(t, job_a.grant.model == "model-a")
			testing.expect(t, job_a.grant.executable == "/bin/false")
		}
		if job_b.grant != nil {
			testing.expect(t, job_b.grant.model == "model-b")
		}
	}
	// The shared Runner authority must stay unset: jobs carry their own.
	testing.expect(t, pool.rn.grant == nil)
	effect_pool_request_stop(pool)
	effect_pool_drain(pool)
}
