#+test
package agentquota
import "core:testing"

@(test)
test_muse_response :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 77))
 key := Key{route = .Muse, source = .Allowance, transport = .Response, account = 3, generation = 4}
 req := Request{key = key, grant_id = 2, budget_ms = 100, max_age_ms = 1000}
 grant := Grant{key = key, id = 2, expiry_ms = 200}
 now: u64 = 1
 ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
 testing.expect(t, code == .Ok)
 payload := `{"allowance":{"observedAtMs":1000,"five_hour":{"used_percent":0},"weekly":{"usedPercent":125,"resetsAtMs":3000}}}`
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
 testing.expect(t, result.code == .Ok && result.snapshot.window_count == 2 && result.snapshot.key == key)
 testing.expect(t, result.snapshot.windows[0].duration_seconds.value == 18000 && result.snapshot.windows[0].used_percent.value == 0)
 testing.expect(t, result.snapshot.windows[1].duration_seconds.value == 604800 && result.snapshot.windows[1].hit && result.snapshot.windows[1].reset_ms.value == 3000)
}

@(test)
test_muse_rejections :: proc(t: ^testing.T) {
 key := Key{route = .Muse, source = .Allowance}
 invalid := [?]string{`{"allowance":{"window":{"usedPercent":-1}}}`, `{"allowance":{"window":{"usedPercent":0},"fiveHour":{"usedPercent":1}}}`, `{"allowance":{"window":{"usedPercent":0,"used_percent":0}}}`, `{"allowance":{"window":{"usedPercent":0}},"reason":"rate_limit"}`}
 for p in invalid { testing.expect(t, muse_decode(transmute([]u8)p, key, {}, 1000, 1000).code == .Malformed) }
 reasons := [?]string{"server_sent_no_usage", "not_logged_in", "token_expired", "rate_limit"}
 codes := [?]Code{.Missing, .Missing_Auth, .Unauthorized, .Rate_Limited}
 for reason, i in reasons {
  // Construct fixed JSON without depending on the decoder for the oracle.
  _ = reason
  p := [?]string{`{"reason":"server_sent_no_usage"}`, `{"reason":"not_logged_in"}`, `{"reason":"token_expired"}`, `{"reason":"rate_limit"}`}
  testing.expect(t, muse_decode(transmute([]u8)p[i], key, {}, 1000, 1000).code == codes[i])
 }
}
