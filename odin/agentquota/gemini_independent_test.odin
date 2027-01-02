#+test
package agentquota

import "core:testing"

// Q3 literals are independent of the decoder's normalization helpers.
@(test)
test_gemini_public_boundaries_and_atomic_failures :: proc(t: ^testing.T) {
 cases := [?]struct { body: string, code: Code, used: u64, hit: bool } {
  {`{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":1}}}`, .Ok, 0, false},
  {`{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0}}}`, .Ok, 100_000_000, true},
  {`{"product":"antigravity","quota":{"gemini-5h":{"disabled":true}}}`, .Missing, 0, false},
  {`{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25},"gemini-weekly":{"remaining_fraction":-1}}}`, .Malformed, 0, false},
  {`{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25,"reset_time":"1970-01-01T00:00:03Z","reset_in_seconds":1}}}`, .Malformed, 0, false},
  {`{"product":"other","quota":{"gemini-5h":{"remaining_fraction":0}}}`, .Malformed, 0, false},
 }
 routes := [?]Route{.Gemini, .Antigravity}
 for route in routes {
  for c, i in cases {
   r: Reader
   testing.expect(t, init(&r, u64(2000+i)))
   key := Key{route = route, source = .Status, transport = .Response, account = 7, generation = 2}
   req := Request{key = key, grant_id = 4, budget_ms = 100, max_age_ms = 1000}
   grant := Grant{key = key, id = 4, expiry_ms = 200}
   now: u64 = 1
   ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
   testing.expect(t, code == .Ok)
   out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)c.body}})
   testing.expect(t, out.code == c.code)
   if c.code == .Ok {
    testing.expect(t, out.snapshot.key == key && out.snapshot.window_count == 1)
    testing.expect(t, out.snapshot.windows[0].used_percent.value == c.used && out.snapshot.windows[0].hit == c.hit)
    testing.expect(t, !out.snapshot.windows[0].reset_ms.present)
   } else {
    testing.expect(t, out.snapshot.window_count == 0 && !out.snapshot.credits.present)
   }
   testing.expect(t, read(&r, ticket).code == c.code)
  }
 }
}
