#+test
package agentquota
import "core:testing"

@(test)
test_kiro_response :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 71))
 key := Key{route = .Kiro, source = .Text, transport = .Response, account = 3, generation = 4}
 req := Request{key = key, grant_id = 2, budget_ms = 100, max_age_ms = 1000}
 grant := Grant{key = key, id = 2, expiry_ms = 200}
 now: u64 = 1
 ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
 testing.expect(t, code == .Ok)
 payload := "Estimated usage | Resets on 2025-01-01\nTrial credits: 1/2\nCredits (3 of 4 covered in plan), 75%\n"
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
 testing.expect(t, result.code == .Ok && result.snapshot.key == key && result.snapshot.window_count == 1)
 testing.expect(t, result.snapshot.windows[0].used_percent.value == 75_000_000 && result.snapshot.windows[0].reset_ms.value == 1735689600000)
 testing.expect(t, result.snapshot.credits.balance.value == 1_000_000 && !result.snapshot.windows[0].hit)
}

@(test)
test_kiro_invalid_and_zero :: proc(t: ^testing.T) {
 key := Key{route = .Kiro, source = .Text}
 bad := [?]string{"Credits (1 of 2 covered in plan)\nCredits (1 of 2 covered in plan)", "Trial credits: 1/-2", "Trial credits: 1/2\x1b[2J", "Estimated usage Resets on 2025-02-30\nBonus credits: 1/2", "Estimated usage Resets on 2025-01-01junk\nTrial credits: 1/2", "\xc2\x85\nTrial credits: 1/2", "Trial credits: 1/2\xc2\x9f"}
 for p in bad { testing.expect(t, kiro_decode(transmute([]u8)p, key, 1, 1, 1).code == .Malformed) }
 p := "Bonus credits: 0/0"
 result := kiro_decode(transmute([]u8)p, key, 1, 1, 1)
 testing.expect(t, result.code == .Ok && result.snapshot.windows[0].hit && !result.snapshot.credits.used_percent.present && !result.snapshot.windows[0].reset_ms.present)
}

// A malformed higher-priority row must not be silently replaced by a
// valid fallback row. Exercise the complete response acquisition path.
@(test)
test_kiro_malformed_label_cannot_fall_back :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 72))
 key := Key{route = .Kiro, source = .Text, transport = .Response, account = 3, generation = 4}
 req := Request{key = key, grant_id = 2, budget_ms = 100}
 grant := Grant{key = key, id = 2, expiry_ms = 200}
 now: u64 = 1
 payloads := [?]string{"Credits 3 of 4 covered in plan\nTrial credits: 1/2", "Trial credits 1/2\nBonus credits: 1/2"}
 for payload in payloads {
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)payload}})
  testing.expect(t, result.code == .Malformed && result.snapshot.window_count == 0)
  testing.expect(t, read(&r, ticket).code == .Malformed)
 }
}
