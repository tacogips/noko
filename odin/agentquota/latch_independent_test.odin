#+test
package agentquota

import "core:testing"

// Model the ordering at the cleanup boundary with production transitions.
// The actual process/cleanup rendezvous remains a separate consumer test.
@(test)
test_latched_failure_during_cleanup_and_supersession :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 31))
 key := Key{route = .Claude, source = .OAuth, transport = .Process, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 10}
 grant := Grant{key = key, id = 1, expiry_ms = 20, executable = "/usr/bin/true", cwd = fixture_root(), home = fixture_root()}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 ticket, code := begin(&r, req, grant, clock)
 testing.expect_value(t, code, Code.Ok)
 index, claim_code := claim(&r, ticket)
 testing.expect_value(t, claim_code, Code.Ok)
 latch_failure(&r, index, ticket, .Unauthorized)
 testing.expect(t, !cancel(&r, ticket))
 now = 20
 result := finish(&r, index, ticket, Outcome{code = .Unauthorized, cleanup = {overrun = true}, snapshot = {window_count = 1}})
 testing.expect_value(t, result.code, Code.Unauthorized)
 testing.expect(t, result.cleanup.overrun && result.snapshot.window_count == 0)
 testing.expect_value(t, read(&r, ticket).code, Code.Unauthorized)

 now = 1
 old, _ := begin(&r, req, grant, clock)
 index, _ = claim(&r, old)
 latch_failure(&r, index, old, .Rate_Limited)
 current, current_code := begin(&r, req, grant, clock)
 testing.expect_value(t, current_code, Code.Ok)
 result = finish(&r, index, old, Outcome{code = .Rate_Limited, cleanup = {lost = true}})
 testing.expect_value(t, result.code, Code.Superseded)
 testing.expect(t, result.cleanup.lost && !r.slots[index].active)
 testing.expect_value(t, read(&r, current).code, Code.In_Progress)
}
