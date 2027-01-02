#+test
package agentquota

import "core:testing"

@(test)
test_claude_response_windows :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 81))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 3, generation = 4}
 req := Request{key = key, grant_id = 2, budget_ms = 100, max_age_ms = 50}
 grant := Grant{key = key, id = 2, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 ticket, code := begin(&r, req, grant, clock)
 testing.expect(t, code == .Ok)
 payload := `{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":125,"resets_at":"1970-01-01T00:00:02Z"}}`
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
 testing.expect(t, result.code == .Ok && result.snapshot.key == key && result.snapshot.window_count == 2)
 testing.expect(t, result.snapshot.windows[0].remaining_percent.value == 100_000_000 && !result.snapshot.windows[0].reset_ms.present)
 testing.expect(t, result.snapshot.windows[1].used_percent.value == 125_000_000 && result.snapshot.windows[1].hit && result.snapshot.earliest_reset_ms.value == 2000)
 testing.expect(t, result.snapshot.any_limit_hit && read(&r, ticket).code == .Ok)
 ticket, _ = begin(&r, req, grant, clock)
 payload = `{"five_hour":{"utilization":0},"five_\u0068our":{"utilization":1}}`
 result = acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
 testing.expect(t, result.code == .Malformed && result.snapshot.window_count == 0)
}

@(test)
test_claude_credit_only :: proc(t: ^testing.T) {
 key := Key{route = .Claude, source = .OAuth}
 data := `{"extra_usage":{"is_enabled":false,"used_credits":125,"monthly_limit":500}}`
 result := claude_decode(transmute([]u8)data, key, 1, 1, 50)
 testing.expect(t, result.code == .Ok && result.snapshot.credits.present)
 testing.expect(t, !result.snapshot.credits.enabled.value && result.snapshot.credits.used.value == 1_250_000)
 testing.expect(t, result.snapshot.credits.limit.value == 5_000_000 && !result.snapshot.credits.used_percent.present)
}

// Exercise malformed provider data through the public acquisition boundary.
@(test)
test_claude_public_rejects_bad_measurements :: proc(t: ^testing.T) {
 bad := [?]string{
  `{}`,
  `{"five_hour":{"utilization":-1}}`,
  `{"five_hour":{"utilization":1e2}}`,
  `{"five_hour":{"utilization":"1"}}`,
  `{"five_hour":{"utilization":1,"resets_at":"2023-02-29T00:00:00Z"}}`,
  `{"five_hour":{"utilization":1},"seven_day":{"utilization":null}}`,
  `{"extra_usage":{"is_enabled":true,"used_credits":-1}}`,
  `{"extra_usage":{"is_enabled":"true"}}`,
  `{"five_hour":{"utilization":1}} trailing`,
 }
 for payload in bad {
  r: Reader
  testing.expect(t, init(&r, 91))
  key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 7, generation = 2}
  req := Request{key = key, grant_id = 3, budget_ms = 100, max_age_ms = 50}
  grant := Grant{key = key, id = 3, expiry_ms = 200}
  now: u64 = 1
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
  testing.expectf(t, result.code == .Malformed, "payload %s returned %v", payload, result.code)
  testing.expect(t, result.snapshot.window_count == 0 && !result.snapshot.credits.present)
  testing.expect(t, read(&r, ticket).code == .Malformed)
 }
}
