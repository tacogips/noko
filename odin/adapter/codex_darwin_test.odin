#+test
#+build darwin
package adapter

import "core:testing"
import agent "../../vendor/miko/agent"

@(test)
test_codex_wrapper_reserves_before_clock :: proc(t: ^testing.T) {
 r := valid_req()
 r.step.route = .Codex
 r.step.model = "gpt-test-1"
 r.auth = authorize(test_identity(), .Codex, .Deny_All)
 env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
 r.launch.env = env[:]
 r.launch.trusted_profile = true
 p := Probe{}
 e := Reentry{req = &r, outer = &p, cancel_outer = true}
 r.limits.clock = Clock{ctx = &e, now_ms = reentry_clock}
 out := run_codex_step(r.step, &r.auth, r.launch, r.limits, {}, agent.Cancel{ctx = &p, requested = probe_cancelled}, context.allocator)
 expect_nested_refused(t, &e)
 testing.expect_value(t, out.reason, Reason.Cancelled)
 free_step_outcome(&out, context.allocator)
 free_step_outcome(&e.result, context.allocator)
 e.calls = 0
 out = run_codex_step(r.step, &r.auth, r.launch, r.limits, {}, {}, context.allocator)
 testing.expect_value(t, out.reason, Reason.Duplicate_Dispatch)
 testing.expect_value(t, e.calls, 0)
 free_step_outcome(&out, context.allocator)
}
