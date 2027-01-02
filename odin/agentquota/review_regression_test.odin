#+test
package agentquota

import "core:testing"

@(test)
test_review_decoder_regressions :: proc(t: ^testing.T) {
 wham := Key{route = .Codex, source = .Wham}
 session := Key{route = .Codex, source = .Session}
 good := " \n{\"rate_limit\":{\"primary_window\":{\"used_percent\":100,\"limit_window_seconds\":60}}}"
 result := codex_decode(transmute([]u8)good, wham, {}, 1000, 100)
 testing.expect(t, result.code == .Ok && result.snapshot.any_limit_hit)
 bad_wham := [?]string{`{"primary":{"used_percent":100,"window_minutes":5},"credits":{"has_credits":true}}`, `{"rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":60,"resets_at":2}}}`}
 bad_session := [?]string{`{"rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":60}},"credits":{"has_credits":true}}`, `{"primary":{"used_percent":100,"window_minutes":5,"reset_at":2}}`}
 for s in bad_wham { testing.expect_value(t, codex_decode(transmute([]u8)s, wham, {}, 1000, 100).code, Code.Malformed) }
 for s in bad_session { testing.expect_value(t, codex_decode(transmute([]u8)s, session, {true, 1000}, 1000, 100).code, Code.Malformed) }
 muse := `{"allowance":{"window":{"usedPercent":50,"windowDurationMins":null}}}`
 m := muse_decode(transmute([]u8)muse, Key{route = .Muse, source = .Allowance}, {}, 1000, 100)
 testing.expect(t, m.code == .Ok && m.snapshot.windows[0].duration_seconds.value == 18000)
 headers := [?]string{"Estimated usage | Resets on 2025-01-01 | Pro\nTrial credits: 1/2\n", "Estimated usage | Resets on 2025-01-01junk\nTrial credits: 1/2\n"}
 for s, i in headers {
  k := kiro_decode(transmute([]u8)s, Key{route = .Kiro, source = .Text}, 1000, 1000, 100)
  if i == 0 { testing.expect(t, k.code == .Ok && k.snapshot.windows[0].reset_ms.present) } else { testing.expect_value(t, k.code, Code.Malformed) }
 }
}

@(test)
test_review_invalid_enum_bounds :: proc(t: ^testing.T) {
 r: Reader
 _ = init(&r, 31)
 keys := [?]Key{{route = Route(99), source = .OAuth, transport = .Response, account = 1, generation = 1}, {route = .Claude, source = Source(99), transport = .Response, account = 1, generation = 1}}
 for k in keys {
  _, code := begin(&r, Request{key = k, grant_id = 1, budget_ms = 1}, {}, {})
  testing.expect_value(t, code, Code.Invalid)
 }
}

@(test)
test_codex_mixed_window_names_with_credits :: proc(t: ^testing.T) {
 wham := Key{route = .Codex, source = .Wham}
 session := Key{route = .Codex, source = .Session}
 for s in ([?]string{
  `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":60},"primary":{"used_percent":50,"window_minutes":1}},"credits":{"has_credits":true}}`,
  `{"rate_limit":{"secondary":null},"credits":{"has_credits":true}}`,
 }) {
  testing.expect_value(t, codex_decode(transmute([]u8)s, wham, {}, 1000, 100).code, Code.Malformed)
 }
 for s in ([?]string{
  `{"primary_window":{"used_percent":25,"limit_window_seconds":60},"credits":{"has_credits":true}}`,
  `{"secondary_window":null,"credits":{"has_credits":true}}`,
 }) {
  testing.expect_value(t, codex_decode(transmute([]u8)s, session, {true, 1000}, 1000, 100).code, Code.Malformed)
 }
}
