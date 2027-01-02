#+test
package agentquota

import "core:testing"

@(test)
test_codex_public_response :: proc(t: ^testing.T) {
 r: Reader; testing.expect(t, init(&r, 123))
 key := Key{route = .Codex, source = .Wham, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100, max_age_ms = 50}
 grant := Grant{key = key, id = 1, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 ticket, code := begin(&r, req, grant, clock); testing.expect(t, code == .Ok)
 payload := `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":60}},"credits":{"unlimited":true,"balance":"12.5"}}`
 out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
 testing.expect(t, out.code == .Ok && out.snapshot.window_count == 1 && out.snapshot.key == key)
 testing.expect(t, out.snapshot.windows[0].remaining_percent.value == 75_000_000 && out.snapshot.windows[0].reset_ms.value == 61000)
 testing.expect(t, out.snapshot.credits.balance.value == 12_500_000 && out.snapshot.credits.unlimited.value && read(&r, ticket).code == .Ok)
}

@(test)
test_codex_session_and_rejection :: proc(t: ^testing.T) {
 key := Key{route = .Codex, source = .Session}
 payload := `{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}`
 out := codex_decode(transmute([]u8)payload, key, {}, 2000, 5000)
 testing.expect(t, out.code == .Ok && out.snapshot.freshness == .Stale && out.snapshot.any_limit_hit)
 testing.expect(t, out.snapshot.windows[0].duration_seconds.value == 18000 && out.snapshot.windows[0].reset_ms.value == 61000)
 testing.expect(t, codex_decode(transmute([]u8)payload, key, {true, 999}, 2000, 5000).code == .Malformed)
 bad := [?]string{`{}`, `{"primary":{"used_percent":0,"window_minutes":300}}`, `{"observed_ms":1000,"primary":{"used_percent":0,"window_minutes":0}}`, `{"observed_ms":1000,"primary":{"used_percent":0,"window_minutes":300,"resets_at":1,"resets_in_seconds":1}}`}
 for item in bad { testing.expect(t, codex_decode(transmute([]u8)item, key, {}, 2000, 5000).code == .Malformed) }
}
