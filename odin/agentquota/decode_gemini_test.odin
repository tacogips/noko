#+test
package agentquota
import "core:testing"

@(test)
test_gemini_routes :: proc(t: ^testing.T) {
 routes := [?]Route{.Gemini, .Antigravity}
 for route in routes {
  r: Reader
  testing.expect(t, init(&r, 88))
  key := Key{route = route, source = .Status, transport = .Response, account = 3, generation = 4}
  req := Request{key = key, grant_id = 2, budget_ms = 100, max_age_ms = 50}
  grant := Grant{key = key, id = 2, expiry_ms = 200}
  now: u64 = 1
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  payload := `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25},"gemini-weekly":{"remaining_fraction":0,"reset_in_seconds":2}}}`
  result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
  testing.expect(t, result.code == .Ok && result.snapshot.key == key && result.snapshot.window_count == 2)
  testing.expect(t, result.snapshot.windows[0].used_percent.value == 75_000_000 && !result.snapshot.windows[0].reset_ms.present)
  testing.expect(t, result.snapshot.windows[1].hit && result.snapshot.windows[1].reset_ms.value == 3000)
 }
}

@(test)
test_gemini_invalid_and_disabled :: proc(t: ^testing.T) {
 key := Key{route = .Gemini, source = .Status}
 payloads := [?]string{`{"product":"wrong","quota":{}}`, `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":2}}}`, `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.5,"reset_time":"1970-01-01T00:00:03Z","reset_in_seconds":1}}}`}
 for payload in payloads {
  testing.expect(t, gemini_decode(transmute([]u8)payload, key, 0, 0, 0).code == .Malformed)
 }
 payload := `{"product":"antigravity","quota":{"gemini-5h":{"disabled":true}}}`
 testing.expect(t, gemini_decode(transmute([]u8)payload, key, 0, 0, 0).code == .Missing)
}
