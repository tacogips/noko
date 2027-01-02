#+build darwin
package workflow_usage_native

// Independent consumer of the public durable worker API. It drives
// Effect_Pool and the real agent worker against the offline Claude fixture
// prepared by prepare.py. WFU_FIXTURE names the fixture directory. The
// environment holds no credential and there is no network or provider.
// Reply usage of the fixture is input 12, output 2, cached 5 and cost 0.5.

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import fr "../../../odin/flowrun"
import fu "../../../odin/flowusage"

READY_POLLS :: 4000

wait_ready :: proc(pool: ^fr.Effect_Pool) -> ^fr.Job {
	for _ in 0 ..< READY_POLLS {
		if j := fr.effect_pool_take_ready(pool); j != nil { return j }
		time.sleep(5 * time.Millisecond)
	}
	return nil
}

effect_for :: proc(serial: u32, input: string) -> fr.Effect {
	return fr.Effect{ticket = tk(serial), kind = .Agent, step_id = "a", node_id = "ag", input = input}
}

@(test)
durable_worker_handoff_over_offline_fixture :: proc(t: ^testing.T) {
	dir := os.get_env("WFU_FIXTURE", context.allocator)
	defer delete(dir)
	if !testing.expect(t, len(dir) > 0, "WFU_FIXTURE is required") { return }
	exe := fmt.aprintf("%s/claude", dir)
	defer delete(exe)
	home := fmt.aprintf("%s/home", dir)
	defer delete(home)
	g := fr.Grant{executable = exe, working_dir = dir, home = home, model = "claude-test-1"}

	pool := new(fr.Effect_Pool)
	defer free(pool)
	if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, RUN, fr.native_now_ms(), 60000)) { return }
	defer fr.effect_pool_destroy(pool)

	// Ready is not authority. Only the physical join opens the copy.
	job, started := fr.effect_pool_begin(pool, effect_for(1, "one"), &g)
	if !testing.expect(t, started && job != nil) { return }
	ready := wait_ready(pool)
	if !testing.expect(t, ready == job) { return }
	_, early := fr.job_usage_copy(job, tk(1))
	testing.expect(t, !early)
	fr.effect_pool_join(pool, job)
	first, ok1 := fr.job_usage_copy(job, tk(1))
	testing.expect(t, ok1 && first.valid && first.route == .Claude_Code)
	testing.expect_value(t, first.usage.input_tokens, u64(12))
	testing.expect_value(t, first.usage.output_tokens, u64(2))
	testing.expect_value(t, first.usage.cached_input_tokens, u64(5))
	_, wrong := fr.job_usage_copy(job, tk(2))
	testing.expect(t, !wrong)

	// The slot is reused. The earlier copy stays isolated and exact.
	job2, started2 := fr.effect_pool_begin(pool, effect_for(2, "two"), &g)
	if !testing.expect(t, started2 && job2 == job) { return }
	_, stale := fr.job_usage_copy(job2, tk(1))
	testing.expect(t, !stale)
	testing.expect(t, wait_ready(pool) == job2)
	fr.effect_pool_join(pool, job2)
	second, ok2 := fr.job_usage_copy(job2, tk(2))
	testing.expect(t, ok2 && second.ticket.serial == 2)
	testing.expect_value(t, first.ticket.serial, u32(1))
	testing.expect_value(t, first.usage.input_tokens, u64(12))

	// The two copies settle through the public collector, in any order.
	c := new(fr.Usage_Collector)
	defer free(c)
	fr.usage_collect(c, RUN, second.ticket, second, false)
	fr.usage_collect(c, RUN, first.ticket, first, false)
	totals, code := fu.settle(c, RUN, context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, totals.attempts, u32(2))
	testing.expect(t, totals.input.known && totals.input.sum == 24)
	testing.expect(t, totals.cost_nano.known && totals.cost_nano.sum == 1_000_000_000)

	// Cancellation after readiness: a revoked result gives no usage.
	job3, started3 := fr.effect_pool_begin(pool, effect_for(3, "three"), &g)
	if !testing.expect(t, started3 && job3 != nil) { return }
	testing.expect(t, wait_ready(pool) == job3)
	fr.effect_pool_request_stop(pool)
	fr.effect_pool_join(pool, job3)
	_, revoked := fr.job_usage_copy(job3, tk(3))
	testing.expect(t, !revoked)
	fr.effect_pool_drain(pool)
	_, drained := fr.job_usage_copy(job3, tk(3))
	testing.expect(t, !drained)
	testing.expect(t, job3.usage == fr.Usage_Snapshot{})
}
