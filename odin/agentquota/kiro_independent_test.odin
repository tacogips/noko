#+test
package agentquota

import "core:testing"

// Literal Q5 examples exercise the public acquisition boundary and atomic failure.
@(test)
test_kiro_public_fixture_matrix :: proc(t: ^testing.T) {
 cases := [?]struct { text: string, code: Code, used, limit: u64, hit, reset: bool } {
  {"Estimated usage Resets on 2024-02-29\n\x1b[32mCredits (50 of 100 covered in plan), 50%\x1b[0m\nBonus credits: 1/2", .Ok, 50_000_000, 100_000_000, false, true},
  {"Trial credits: 25/100", .Ok, 25_000_000, 100_000_000, false, false},
  {"Credits (0 of 0 covered in plan)", .Ok, 0, 0, true, false},
  {"Credits (0 of 0 covered in plan), 0%", .Ok, 0, 0, true, false},
  {"Estimated usage Resets on 2023-02-29\nTrial credits: 1/2", .Malformed, 0, 0, false, false},
  {"Trial credits: 1/2\x1b[31", .Malformed, 0, 0, false, false},
  {"Trial credits: NaN/100", .Malformed, 0, 0, false, false},
  {"Trial credits: 1/2\nmetadata: \xc2\x85", .Malformed, 0, 0, false, false},
  {"Trial credits: 1/2\nmetadata: \xc2\x9f", .Malformed, 0, 0, false, false},
  {"Credits (1 of 2 covered in plan)\nCredits (1 of 2 covered in plan)", .Malformed, 0, 0, false, false},
 }
 for c, i in cases {
  r: Reader; testing.expect(t, init(&r, u64(1100+i)))
  key := Key{route = .Kiro, source = .Text, transport = .Response, account = 11, generation = 4}
  req := Request{key = key, grant_id = 5, budget_ms = 100, max_age_ms = 1000}
  grant := Grant{key = key, id = 5, expiry_ms = 200}
  now: u64 = 1
  ticket, code := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  out := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)c.text}})
  testing.expect(t, out.code == c.code)
  if c.code == .Ok {
   testing.expect(t, out.snapshot.key == key && out.snapshot.window_count == 1)
   testing.expect(t, out.snapshot.credits.used.value == c.used && out.snapshot.credits.limit.value == c.limit)
   testing.expect(t, out.snapshot.windows[0].hit == c.hit && out.snapshot.windows[0].reset_ms.present == c.reset)
   if c.reset { testing.expect(t, out.snapshot.windows[0].reset_ms.value == 1709164800000) }
   testing.expect(t, read(&r, ticket).code == .Ok)
  } else {
   testing.expect(t, out.snapshot.window_count == 0 && read(&r, ticket).code != .Ok)
  }
 }
}

// CRLF terminators do not count towards the 1024-byte content bound.
@(test)
test_kiro_public_crlf_content_boundary :: proc(t: ^testing.T) {
 for length in 1024..=1025 {
  body: [1100]u8
  for i in 0..<length { body[i] = 'x' }
  suffix := "\r\nTrial credits: 1/2\r\n"
  copy(body[length:], transmute([]u8)suffix)
  r: Reader
  testing.expect(t, init(&r, u64(1300+length)))
  key := Key{route = .Kiro, source = .Text, transport = .Response, account = 11, generation = 4}
  now: u64 = 1
  ticket, code := begin(&r, {key = key, grant_id = 5, budget_ms = 100, max_age_ms = 1000},
   {key = key, id = 5, expiry_ms = 200}, {ctx = &now, sample = sample_test_clock})
  testing.expect(t, code == .Ok)
  out := acquire(&r, ticket, {transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = body[:length+len(suffix)]}})
  if length == 1024 {
   testing.expect(t, out.code == .Ok && out.snapshot.credits.used.value == 1_000_000)
  } else {
   testing.expect(t, out.code == .Malformed && out.snapshot.window_count == 0)
  }
  testing.expect(t, read(&r, ticket) == out)
 }
}
