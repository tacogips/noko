#+test
package agentquota

import "core:testing"

// Exercise settlement's public outcome semantics with each cleanup flag.
// This does not simulate an OS-level reap failure.
@(test)
test_cleanup_uncertainty_settlement :: proc(t: ^testing.T) {
 flags := [3]Cleanup{{lost = true}, {overrun = true}, {reap_failed = true}}
 codes := [2]Code{.Ok, .Malformed}
 for cleanup in flags {
  for candidate_code in codes {
   r: Reader
   testing.expect(t, init(&r, 77))
   key := Key{route = .Claude, source = .OAuth, transport = .Process, account = 1, generation = 1}
   req := Request{key = key, grant_id = 1, budget_ms = 10}
   grant := Grant{key = key, id = 1, expiry_ms = 20, executable = "/usr/bin/true", cwd = fixture_root(), home = fixture_root()}
   now: u64 = 1
   ticket, begin_code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
   testing.expect_value(t, begin_code, Code.Ok)
   index, claim_code := claim(&r, ticket)
   testing.expect_value(t, claim_code, Code.Ok)
   result := finish(&r, index, ticket, Outcome{code = candidate_code, cleanup = cleanup, snapshot = {window_count = 1}})
   expected := candidate_code
   if candidate_code == .Ok { expected = .Cleanup_Failed }
   testing.expect_value(t, result.code, expected)
   testing.expect(t, result.cleanup == cleanup)
   testing.expect_value(t, result.snapshot.window_count, 0)
   published := read(&r, ticket)
   testing.expect_value(t, published.code, expected)
   testing.expect(t, published.cleanup == cleanup && published.snapshot.window_count == 0)
  }
 }
}
