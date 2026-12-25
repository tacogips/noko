#+test
package agentquota

import "core:testing"

// A completed claim cannot be repeated, and an earlier selection of the same
// account cannot publish into a later selection of that account.
@(test)
test_public_claim_and_reselection :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 1201))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100}
 grant := Grant{key = key, id = 1, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 first, code := begin(&r, req, grant, clock)
 testing.expect_value(t, code, Code.Ok)
 document: string = `{"five_hour":{"utilization":25}}`
 input := Input{transport = .Response, reply = {ticket = first, status = .Ok, bytes = transmute([]u8)document}}
 outcome := acquire(&r, first, input)
 testing.expect(t, outcome.code == .Ok && outcome.snapshot.window_count == 1)
 testing.expect_value(t, acquire(&r, first, input).code, Code.Already_Claimed)
 testing.expect(t, read(&r, first).code == .Ok && read(&r, first).snapshot.windows[0].used_percent.value == 25000000)
 key.account = 2
 req.key = key
 grant.key = key
 second, second_code := begin(&r, req, grant, clock)
 testing.expect_value(t, second_code, Code.Ok)
 key.account = 1
 req.key = key
 grant.key = key
 third, third_code := begin(&r, req, grant, clock)
 testing.expect_value(t, third_code, Code.Ok)
 testing.expect(t, third.serial != first.serial)
 testing.expect_value(t, acquire(&r, first, input).code, Code.Superseded)
 testing.expect_value(t, read(&r, second).code, Code.Superseded)
 testing.expect_value(t, read(&r, third).code, Code.In_Progress)
 input.reply.ticket = third
 outcome = acquire(&r, third, input)
 testing.expect(t, outcome.code == .Ok && outcome.snapshot.key == key && outcome.snapshot.window_count == 1)
 testing.expect_value(t, acquire(&r, third, input).code, Code.Already_Claimed)
 testing.expect_value(t, read(&r, third).code, Code.Ok)
}
