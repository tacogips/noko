#+test
package agentquota

import "core:testing"

@(test)
test_codex_public_overlapping_and_unknown_resets :: proc(t: ^testing.T) {
 r: Reader; testing.expect(t, init(&r, 812))
 key := Key{route = .Codex, source = .Wham, transport = .Response, account = 7, generation = 2}
 req := Request{key = key, grant_id = 4, budget_ms = 100, max_age_ms = 1000}
 grant := Grant{key = key, id = 4, expiry_ms = 200}
 now: u64 = 1
 ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
 testing.expect(t, code == .Ok)
 payload := `{"credits":{"balance":"12.5","unlimited":true},"rate_limit":{"secondary_window":{"limit_window_seconds":18000,"used_percent":100},"primary_window":{"reset_after_seconds":60,"limit_window_seconds":18000,"used_percent":25}}}`
 out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
 testing.expect(t, out.code == .Ok && out.snapshot.key == key && out.snapshot.window_count == 2)
 testing.expect(t, out.snapshot.windows[0].name == .Primary && out.snapshot.windows[1].name == .Secondary)
 testing.expect(t, out.snapshot.windows[0].reset_ms.present && out.snapshot.windows[0].reset_ms.value == 61000)
 testing.expect(t, !out.snapshot.windows[1].reset_ms.present && out.snapshot.windows[1].hit && out.snapshot.any_limit_hit)
 testing.expect(t, out.snapshot.credits.balance.present && out.snapshot.credits.balance.value == 12_500_000 && out.snapshot.credits.unlimited.value)
 testing.expect(t, read(&r, ticket).code == .Ok)
}

@(test)
test_codex_public_malformed_is_atomic :: proc(t: ^testing.T) {
 cases := [?]string{
  `{}`,
  `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000},"secondary_window":{"used_percent":1e2,"limit_window_seconds":18000}}}`,
  `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_at":1,"reset_after_seconds":1}}}`,
  `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":4294967296}}}`,
  `{"credits":{"balance":"12.5"}}`,
 }
 for payload, i in cases {
  r: Reader; testing.expect(t, init(&r, u64(900+i)))
  key := Key{route = .Codex, source = .Wham, transport = .Response, account = 7, generation = 2}
  req := Request{key = key, grant_id = 4, budget_ms = 100, max_age_ms = 1000}
  grant := Grant{key = key, id = 4, expiry_ms = 200}
  now: u64 = 1
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
  testing.expect(t, out.code == .Malformed && out.snapshot.window_count == 0 && !out.snapshot.credits.present)
  testing.expect(t, read(&r, ticket).code != .Ok)
 }
}
