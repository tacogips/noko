#+test
package agentquota

import "core:testing"

// Superseded acquisitions retain their slots until their own physical return.
@(test)
test_slot_pressure_and_stale_cleanup :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 42))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100}
 grant := Grant{key = key, id = 1, expiry_ms = 1000}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 a, code := begin(&r, req, grant, clock)
 testing.expect_value(t, code, Code.Ok)
 slot_a, code_a := claim(&r, a)
 testing.expect_value(t, code_a, Code.Ok)
 key.account = 2
 req.key = key
 grant.key = key
 b, code_beg_b := begin(&r, req, grant, clock)
 testing.expect_value(t, code_beg_b, Code.Ok)
 slot_b, code_b := claim(&r, b)
 testing.expect_value(t, code_b, Code.Ok)
 testing.expect(t, slot_a != slot_b)
 key.account = 1
 req.key = key
 grant.key = key
 c, code_beg_c := begin(&r, req, grant, clock)
 testing.expect_value(t, code_beg_c, Code.Ok)
 _, busy := claim(&r, c)
 testing.expect_value(t, busy, Code.Busy)
 testing.expect_value(t, read(&r, c).code, Code.In_Progress)
 stale := finish(&r, slot_a, a, Outcome{code = .Ok, snapshot = {window_count = 1}})
 testing.expect_value(t, stale.code, Code.Superseded)
 testing.expect(t, !r.slots[slot_a].active && r.slots[slot_b].active)
 slot_c, retry := claim(&r, c)
 testing.expect_value(t, retry, Code.Ok)
 testing.expect_value(t, slot_c, slot_a)
 stale = finish(&r, slot_b, b, Outcome{code = .Malformed})
 testing.expect_value(t, stale.code, Code.Superseded)
 testing.expect_value(t, read(&r, c).code, Code.In_Progress)
 testing.expect(t, cancel(&r, c))
 result := finish(&r, slot_c, c, Outcome{code = .Ok, snapshot = {window_count = 1}})
 testing.expect_value(t, result.code, Code.Cancelled)
 testing.expect_value(t, result.snapshot.window_count, u8(0))
 testing.expect_value(t, read(&r, c).code, Code.Cancelled)
 testing.expect(t, !r.slots[slot_a].active && !r.slots[slot_b].active)
}
