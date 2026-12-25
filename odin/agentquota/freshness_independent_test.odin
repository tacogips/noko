#+test
package agentquota

import "core:testing"

// Receipt freshness is independent of exhaustion and of an unknown reset.
@(test)
test_public_freshness_boundaries :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 1101))
 key := Key{route = .Codex, source = .Wham, transport = .Response, account = 8, generation = 3}
 req := Request{key = key, grant_id = 5, budget_ms = 100, max_age_ms = 100}
 grant := Grant{key = key, id = 5, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 documents := [?]string{
  `{"rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":60}}}`,
  `{"rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":60}}}`,
  `{"rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":60,"reset_at":1}}}`,
 }
 observations := [?]u64{900, 899, 900}
 expected := [?]Freshness{.Fresh, .Stale, .Stale}
 for document, i in documents {
  ticket, code := begin(&r, req, grant, clock)
  testing.expect(t, code == .Ok)
  result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, observed_ms = {true, observations[i]}, bytes = transmute([]u8)document}})
  testing.expect(t, result.code == .Ok && result.snapshot.key == key)
  testing.expect(t, result.snapshot.observed_ms == observations[i] && result.snapshot.received_ms == 1000)
  testing.expect(t, result.snapshot.freshness == expected[i] && result.snapshot.any_limit_hit)
  testing.expect(t, result.snapshot.window_count == 1 && result.snapshot.windows[0].hit)
  testing.expect(t, result.snapshot.windows[0].reset_ms.present == (i == 2))
  if i == 2 { testing.expect(t, result.snapshot.windows[0].reset_ms.value == 1000) }
  testing.expect(t, read(&r, ticket).snapshot.freshness == expected[i])
 }
}

// One known reset must not manufacture a reset for the other window.
@(test)
test_public_overlapping_windows_keep_unknown_reset :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 1102))
 key := Key{route = .Codex, source = .Wham, transport = .Response, account = 9, generation = 4}
 req := Request{key = key, grant_id = 6, budget_ms = 100, max_age_ms = 100}
 grant := Grant{key = key, id = 6, expiry_ms = 200}
 now: u64 = 1
 ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
 testing.expect_value(t, code, Code.Ok)
 document: string = `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":60,"reset_at":2},"secondary_window":{"used_percent":100,"limit_window_seconds":60}}}`
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, observed_ms = {true, 1000}, bytes = transmute([]u8)document}})
 testing.expect_value(t, result.code, Code.Ok)
 testing.expect(t, result.snapshot.key == key && result.snapshot.window_count == 2)
 testing.expect(t, result.snapshot.windows[0].reset_ms.present && result.snapshot.windows[0].reset_ms.value == 2000)
 testing.expect(t, !result.snapshot.windows[1].reset_ms.present && result.snapshot.windows[1].hit)
 testing.expect(t, result.snapshot.any_limit_hit && result.snapshot.freshness == .Fresh)
 saved := read(&r, ticket)
 testing.expect(t, saved.code == .Ok && !saved.snapshot.windows[1].reset_ms.present)
}
