#+test
package agentquota

import "core:testing"

@(test)
test_duplicate_acquire_after_running_cancellation :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 11))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 10}
 grant := Grant{key = key, id = 1, expiry_ms = 100}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 pending, _ := begin(&r, req, grant, clock)
 testing.expect(t, cancel(&r, pending))
 testing.expect(t, acquire(&r, pending, Input{transport = .Response}).code == .Cancelled)
 running, _ := begin(&r, req, grant, clock)
 index, code := claim(&r, running)
 testing.expect(t, code == .Ok)
 testing.expect(t, cancel(&r, running))
 testing.expect(t, acquire(&r, running, Input{transport = .Response}).code == .Already_Claimed)
 testing.expect(t, r.slots[index].active && read(&r, running).code == .In_Progress)
 testing.expect(t, finish(&r, index, running, Outcome{code = .Ok}).code == .Cancelled)
 testing.expect(t, acquire(&r, running, Input{transport = .Response}).code == .Already_Claimed)
 testing.expect(t, read(&r, running).code == .Cancelled)
}

@(test)
test_slot_supersession_and_capacity :: proc(t: ^testing.T) {
 r: Reader
 init(&r, 1)
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 10}
 grant := Grant{key = key, id = 1, expiry_ms = 100}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 a, _ := begin(&r, req, grant, clock)
 ai, ac := claim(&r, a)
 testing.expect(t, ac == .Ok)
 _, duplicate := claim(&r, a)
 testing.expect(t, duplicate == .Already_Claimed)
 b, _ := begin(&r, req, grant, clock)
 bi, bc := claim(&r, b)
 testing.expect(t, bc == .Ok && ai != bi)
 c, _ := begin(&r, req, grant, clock)
 _, busy := claim(&r, c)
 testing.expect(t, busy == .Busy)
 testing.expect(t, finish(&r, ai, a, Outcome{code = .Ok}).code == .Superseded)
 ci, cc := claim(&r, c)
 testing.expect(t, cc == .Ok && ci == ai)
 testing.expect(t, finish(&r, bi, b, Outcome{code = .Temporary}).code == .Superseded)
 testing.expect(t, cancel(&r, c))
 testing.expect(t, read(&r, c).code == .In_Progress)
 testing.expect(t, finish(&r, ci, c, Outcome{code = .Ok}).code == .Cancelled)
 testing.expect(t, read(&r, c).code == .Cancelled)
}

@(test)
test_settlement_expiry_and_cleanup :: proc(t: ^testing.T) {
 r: Reader
 init(&r, 2)
 key := Key{route = .Codex, source = .Wham, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 5}
 grant := Grant{key = key, id = 1, expiry_ms = 6}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 a, _ := begin(&r, req, grant, clock)
 i, _ := claim(&r, a)
 now = 6
 testing.expect(t, checkpoint(&r, i, a) == .Expired_Grant)
 testing.expect(t, !cancel(&r, a))
 testing.expect(t, finish(&r, i, a, Outcome{code = .Ok}).code == .Expired_Grant)
 now = 1
 b, _ := begin(&r, req, grant, clock)
 i, _ = claim(&r, b)
 result := finish(&r, i, b, Outcome{code = .Ok, cleanup = {overrun = true}})
 testing.expect(t, result.code == .Cleanup_Failed && read(&r, b).cleanup.overrun)
}

@(test)
test_slot_wrong_ticket_and_duplicate_return :: proc(t: ^testing.T) {
 r: Reader
 init(&r, 7)
 key := Key{route = .Gemini, source = .Status, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 3, budget_ms = 20}
 grant := Grant{key = key, id = 3, expiry_ms = 100}
 now: u64 = 1
 ticket, _ := begin(&r, req, grant, Clock{ctx = &now, sample = sample_test_clock})
 index, code := claim(&r, ticket)
 testing.expect(t, code == .Ok)
 wrong := ticket
 wrong.owner += 1
 testing.expect(t, finish(&r, index, wrong, Outcome{code = .Ok}).code == .Superseded)
 wrong = ticket
 wrong.serial += 1
 testing.expect(t, checkpoint(&r, index, wrong) == .Superseded)
 wrong = ticket
 wrong.key.route = .Antigravity
 testing.expect(t, finish(&r, index, wrong, Outcome{code = .Ok}).code == .Superseded)
 wrong = ticket
 wrong.key.account += 1
 testing.expect(t, finish(&r, index, wrong, Outcome{code = .Ok}).code == .Superseded)
 wrong = ticket
 wrong.key.generation += 1
 testing.expect(t, finish(&r, index, wrong, Outcome{code = .Ok}).code == .Superseded)
 wrong = ticket
 wrong.grant_id += 1
 testing.expect(t, finish(&r, index, wrong, Outcome{code = .Ok}).code == .Superseded)
 testing.expect(t, finish(&r, -1, ticket, Outcome{code = .Ok}).code == .Superseded)
 testing.expect(t, read(&r, ticket).code == .In_Progress && r.slots[index].active)
 testing.expect(t, finish(&r, index, ticket, Outcome{code = .Ok}).code == .Ok)
 testing.expect(t, finish(&r, index, ticket, Outcome{code = .Temporary}).code == .Superseded)
 testing.expect(t, read(&r, ticket).code == .Ok)
}

@(test)
test_slot_stop_reason_and_revoke :: proc(t: ^testing.T) {
 r: Reader
 init(&r, 9)
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 5}
 grant := Grant{key = key, id = 1, expiry_ms = 100}
 now: u64 = 10
 clock := Clock{ctx = &now, sample = sample_test_clock}
 ticket, _ := begin(&r, req, grant, clock)
 index, _ := claim(&r, ticket)
 now = 15
 testing.expect(t, checkpoint(&r, index, ticket) == .Timeout)
 testing.expect(t, !cancel(&r, ticket))
 now = 100
 testing.expect(t, finish(&r, index, ticket, Outcome{code = .Ok}).code == .Timeout)
 now = 10
 ticket, _ = begin(&r, req, grant, clock)
 index, _ = claim(&r, ticket)
 now = 9
 testing.expect(t, checkpoint(&r, index, ticket) == .Clock_Error)
 testing.expect(t, finish(&r, index, ticket, Outcome{code = .Ok}).code == .Clock_Error)
 now = 10
 ticket, _ = begin(&r, req, grant, clock)
 index, _ = claim(&r, ticket)
 testing.expect(t, revoke(&r))
 testing.expect(t, read(&r, ticket).code == .Superseded && r.slots[index].active)
 testing.expect(t, finish(&r, index, ticket, Outcome{code = .Ok}).code == .Superseded)
 testing.expect(t, !r.slots[index].active)
}

@(test)
test_cleanup_flags_and_failed_snapshot :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 10))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 10}
 grant := Grant{key = key, id = 1, expiry_ms = 100}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 flags := [?]Cleanup{{lost = true}, {overrun = true}, {reap_failed = true}}
 for flag in flags {
  ticket, _ := begin(&r, req, grant, clock)
  index, _ := claim(&r, ticket)
  result := finish(&r, index, ticket, Outcome{code = .Ok, cleanup = flag, snapshot = {window_count = 1}})
  testing.expect(t, result.code == .Cleanup_Failed && result.cleanup == flag && result.snapshot.window_count == 0)
  testing.expect(t, read(&r, ticket).code == .Cleanup_Failed && !r.slots[index].active)
 }
 ticket, _ := begin(&r, req, grant, clock)
 index, _ := claim(&r, ticket)
 result := finish(&r, index, ticket, Outcome{code = .Temporary, cleanup = {lost = true}, snapshot = {window_count = 1}})
 testing.expect(t, result.code == .Temporary && result.cleanup.lost && result.snapshot.window_count == 0)
}
