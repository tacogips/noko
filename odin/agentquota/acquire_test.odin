package agentquota

import "core:testing"

Receipt_Clock :: struct { calls: int }
receipt_regression_clock :: proc(ctx: rawptr) -> (u64, u64, bool) {
 clock := (^Receipt_Clock)(ctx)
 clock.calls += 1
 if clock.calls == 3 { return 0, 1000, true }
 return 1, 1000, true
}

@(test)
test_receipt_clock_regression_is_latched :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 56))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 100}
 grant := Grant{key = key, id = 1, expiry_ms = 200}
 clock: Receipt_Clock
 ticket, admitted := begin(&r, req, grant, Clock{ctx = &clock, sample = receipt_regression_clock})
 testing.expect(t, admitted == .Ok)
 document: string = `{"five_hour":{"utilization":0}}`
 data := transmute([]u8)document
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = data}})
 testing.expect(t, result.code == .Clock_Error && result.snapshot.window_count == 0)
 testing.expect(t, read(&r, ticket).code == .Clock_Error)
}

@(test)
test_response_acquisition_failure_boundaries :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 41))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 2, budget_ms = 10}
 grant := Grant{key = key, id = 2, expiry_ms = 20}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 ticket, _ := begin(&r, req, grant, clock)
 wrong := ticket
 wrong.key.account += 1
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = wrong, status = .Ok}})
 testing.expect(t, result.code == .Mismatched_Response && read(&r, ticket).code == .Mismatched_Response)
 testing.expect(t, acquire(&r, ticket, Input{}).code == .Already_Claimed)
 ticket, _ = begin(&r, req, grant, clock)
 result = acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Unauthorized}})
 testing.expect(t, result.code == .Unauthorized && !result.snapshot.credits.present)
 ticket, _ = begin(&r, req, grant, clock)
 testing.expect(t, cancel(&r, ticket))
 testing.expect(t, acquire(&r, ticket, Input{}).code == .Cancelled)
 ticket, _ = begin(&r, req, grant, clock)
 now = 20
 testing.expect(t, acquire(&r, ticket, Input{}).code == .Expired_Grant)
}

// Exercise the public boundary with independent replies; no provider document
// can be published until the decoder is implemented.
@(test)
test_acquire_status_and_size_boundaries :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 42))
 key := Key{route = .Gemini, source = .Status, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 7, budget_ms = 100}
 grant := Grant{key = key, id = 7, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 codes := [?]Code{.Missing_Auth, .Unauthorized, .Rate_Limited, .Unsupported, .Temporary}
 for code in codes {
  ticket, admitted := begin(&r, req, grant, clock)
  testing.expect(t, admitted == .Ok)
  result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = code}})
  testing.expect(t, result.code == code && read(&r, ticket).code == code)
  testing.expect(t, result.snapshot.window_count == 0 && !result.snapshot.credits.present)
 }
 bytes: [65537]u8
 ticket, _ := begin(&r, req, grant, clock)
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = bytes[:65536]}})
 testing.expect(t, result.code == .Malformed)
 ticket, _ = begin(&r, req, grant, clock)
 result = acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Ok, bytes = bytes[:]}})
 testing.expect(t, result.code == .Oversize && read(&r, ticket).code == .Oversize)
}

@(test)
test_acquire_supersession_and_transport :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 43))
 key := Key{route = .Gemini, source = .Status, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 7, budget_ms = 100}
 grant := Grant{key = key, id = 7, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 old, _ := begin(&r, req, grant, clock)
 key.route = .Antigravity
 req.key = key
 grant.key = key
 current, _ := begin(&r, req, grant, clock)
 testing.expect(t, acquire(&r, old, Input{}).code == .Superseded)
 testing.expect(t, read(&r, current).code == .In_Progress)
 result := acquire(&r, current, Input{transport = .Process})
 testing.expect(t, result.code == .Invalid && read(&r, current).code == .Invalid)
}

// Independent precedence checks: ticket identity is checked before the reply
// size, and the reply size before the provider status.
@(test)
test_response_failure_precedence :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 44))
 key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 1, generation = 1}
 req := Request{key = key, grant_id = 1, budget_ms = 10}
 grant := Grant{key = key, id = 1, expiry_ms = 20}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 bytes: [65537]u8
 ticket, _ := begin(&r, req, grant, clock)
 wrong := ticket
 wrong.serial += 1
 result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = wrong, status = .Unauthorized, bytes = bytes[:]}})
 testing.expect(t, result.code == .Mismatched_Response && result.snapshot.window_count == 0)
 ticket, _ = begin(&r, req, grant, clock)
 result = acquire(&r, ticket, Input{transport = .Response, reply = {ticket = ticket, status = .Unauthorized, bytes = bytes[:]}})
 testing.expect(t, result.code == .Oversize && read(&r, ticket).code == .Oversize)
 ticket, _ = begin(&r, req, grant, clock)
 now = 20
 result = acquire(&r, ticket, Input{transport = .Response, reply = {ticket = wrong, status = .Unauthorized, bytes = bytes[:]}})
 testing.expect(t, result.code == .Expired_Grant && read(&r, ticket).code == .Expired_Grant)
}

// Each part of the echoed authority is required, even when all other fields match.
@(test)
test_response_ticket_fields_are_independently_fenced :: proc(t: ^testing.T) {
 r: Reader
 testing.expect(t, init(&r, 55))
 key := Key{route = .Gemini, source = .Status, transport = .Response, account = 4, generation = 5}
 req := Request{key = key, grant_id = 6, budget_ms = 100}
 grant := Grant{key = key, id = 6, expiry_ms = 200}
 now: u64 = 1
 clock := Clock{ctx = &now, sample = sample_test_clock}
 for field in 0..<8 {
  ticket, admitted := begin(&r, req, grant, clock)
  testing.expect(t, admitted == .Ok)
  wrong := ticket
  switch field {
  case 0: wrong.owner += 1
  case 1: wrong.serial += 1
  case 2: wrong.key.route = .Antigravity
  case 3: wrong.key.account += 1
  case 4: wrong.key.generation += 1
  case 5: wrong.key.source = .OAuth
  case 6: wrong.key.transport = .Process
  case 7: wrong.grant_id += 1
  }
  result := acquire(&r, ticket, Input{transport = .Response, reply = {ticket = wrong, status = .Unauthorized}})
  testing.expect(t, result.code == .Mismatched_Response)
  testing.expect(t, read(&r, ticket).code == .Mismatched_Response)
  testing.expect(t, result.snapshot.window_count == 0 && !result.snapshot.credits.present)
 }
}
