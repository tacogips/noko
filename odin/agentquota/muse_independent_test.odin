#+test
package agentquota

import "core:testing"

// Q4 literal outcomes exercise admission, publication, and read, not decoder helpers.
@(test)
test_muse_public_response_cases :: proc(t: ^testing.T) {
 cases := [?]struct { body: string, code: Code } {
  {`{"reason":"server_sent_no_usage"}`, .Missing},
  {`{"reason":"not_logged_in"}`, .Missing_Auth},
  {`{"reason":"api_key"}`, .Missing_Auth},
  {`{"reason":"no_allowance"}`, .Missing_Auth},
  {`{"reason":"unauthorized"}`, .Unauthorized},
  {`{"reason":"token_expired"}`, .Unauthorized},
  {`{"reason":"rate_limit"}`, .Rate_Limited},
  {`{"reason":"other"}`, .Malformed},
  {`{"allowance":{}}`, .Malformed},
  {`{"allowance":{"window":{"usedPercent":-1}}}`, .Malformed},
  {`{"allowance":{"window":{"usedPercent":0},"fiveHour":{"usedPercent":0}}}`, .Malformed},
  {`{"allowance":{"window":{"usedPercent":0,"used_percent":0}}}`, .Malformed},
  {`{"allowance":{"window":{"usedPercent":0}},"reason":"rate_limit"}`, .Malformed},
  {`{"allowance":{"window":{"usedPercent":0},"weekly":{"usedPercent":-1}}}`, .Malformed},
 }
 for c, i in cases {
  r: Reader
  testing.expect(t, init(&r, u64(3000+i)))
  key := Key{route = .Muse, source = .Allowance, transport = .Response, account = 7, generation = 2}
  req := Request{key = key, grant_id = 4, budget_ms = 100, max_age_ms = 1000}
  grant := Grant{key = key, id = 4, expiry_ms = 200}
  now: u64 = 1
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)c.body}})
  testing.expect(t, out.code == c.code)
  testing.expect(t, out.snapshot.window_count == 0 && !out.snapshot.credits.present)
  testing.expect(t, read(&r, ticket).code == c.code)
 }
}

@(test)
test_muse_public_aliases_and_unknown_reset :: proc(t: ^testing.T) {
 bodies := [?]string {
  `{"allowance":{"observedAtMs":1000,"window":{"usedPercent":0},"weekly":{"usedPercent":125,"resetsAtMs":3000}}}`,
  `{"allowance":{"observed_at_ms":1000,"five_hour":{"used_percent":0},"weekly":{"used_percent":125,"resets_at_ms":3000}}}`,
  `{"allowance":{"observedAt":1,"fiveHour":{"usedPercent":0},"weekly":{"usedPercent":125,"resetsAt":3}}}`,
 }
 for body, i in bodies {
  r: Reader
  testing.expect(t, init(&r, u64(4000+i)))
  key := Key{route = .Muse, source = .Allowance, transport = .Response, account = 9, generation = 3}
  req := Request{key = key, grant_id = 4, budget_ms = 100, max_age_ms = 1000}
  grant := Grant{key = key, id = 4, expiry_ms = 200}
  now: u64 = 1
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)body}})
  testing.expect(t, out.code == .Ok && out.snapshot.key == key && out.snapshot.window_count == 2)
  testing.expect(t, out.snapshot.observed_ms == 1000 && out.snapshot.received_ms == 1000)
  a, b := out.snapshot.windows[0], out.snapshot.windows[1]
  testing.expect(t, a.name == .Five_Hour && a.duration_seconds.value == 18000 && a.used_percent.value == 0 && a.remaining_percent.value == 100_000_000 && !a.hit && !a.reset_ms.present)
  testing.expect(t, b.name == .Seven_Day && b.duration_seconds.value == 604800 && b.used_percent.value == 125_000_000 && b.remaining_percent.value == 0 && b.hit && b.reset_ms.present && b.reset_ms.value == 3000)
  testing.expect(t, out.snapshot.any_limit_hit && out.snapshot.earliest_reset_ms.present && out.snapshot.earliest_reset_ms.value == 3000)
  testing.expect(t, read(&r, ticket).snapshot == out.snapshot)
 }
}
