#+test
package agentquota

import "core:testing"

// A published result owns its values; selecting another account invalidates
// only the reader's current view, not previously returned value copies.
@(test)
test_session_public_identity_and_borrowed_response :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 1001))
 key := Key{route = .Codex, source = .Session, transport = .Response, account = 10, generation = 2}
 req := Request{key = key, grant_id = 4, budget_ms = 100, max_age_ms = 5000}
 grant := Grant{key = key, id = 4, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 first, code := begin(&r, req, grant, clock)
 testing.expect(t, code == .Ok)
 document := `{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}`
 storage: [256]u8
 copy(storage[:], transmute([]u8)document)
 result := acquire(&r, first, Input{transport = .Response, reply = {ticket = first, status = .Ok, bytes = storage[:len(document)]}})
 for &byte in storage { byte = 0 }
 testing.expect(t, result.code == .Ok && result.snapshot.key == key)
 testing.expect(t, result.snapshot.observed_ms == 1000 && result.snapshot.freshness == .Stale)
 testing.expect(t, result.snapshot.window_count == 1 && result.snapshot.windows[0].name == .Primary)
 testing.expect(t, result.snapshot.windows[0].duration_seconds.value == 18000 && result.snapshot.windows[0].reset_ms.value == 61000)
 testing.expect(t, result.snapshot.windows[0].hit && read(&r, first).snapshot.windows[0].hit)
 key.account = 11
 req.key = key
 grant.key = key
 second, admitted := begin(&r, req, grant, clock)
 testing.expect(t, admitted == .Ok && second.serial > first.serial)
 testing.expect(t, read(&r, first).code == .Superseded && read(&r, second).code == .In_Progress)
 testing.expect(t, result.snapshot.key.account == 10 && result.snapshot.windows[0].reset_ms.value == 61000)
 testing.expect(t, cancel(&r, second) && read(&r, second).code == .Cancelled)
}
