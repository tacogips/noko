#+test
package agentpolicy

import "core:testing"

@(test)
control_identity_cannot_be_substituted :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 c := Control{ticket = ticket}
 impostor := Control{ticket = ticket}
 g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 10}}}
 s := Lifecycle{ticket = ticket, phase = .Held, owner_grant = &g, owner_control = &c}
 control_revoke(&impostor)
 _, accepted := control_sample_flags(&impostor, &s, ticket)
 testing.expect(t, !accepted && s.phase == .Held && s.cause == .None)
 testing.expect(t, !control_begin(&impostor, &s, &g, ticket, 0) && !impostor.started)
 testing.expect(t, control_begin(&c, &s, &g, ticket, 0))
 _, cause, ok := control_sample(&c, &s, ticket, 1)
 testing.expect(t, ok && cause == .None && s.phase == .Held)
}

@(test)
control_priority_and_sticky_stop :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 s := Lifecycle{ticket = ticket, phase = .Held}
 c := Control{ticket = ticket}
 g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 10}}}
 s.owner_grant = &g
 testing.expect(t, control_begin(&c, &s, &g, ticket, 100))
 control_cancel(&c)
 control_revoke(&c)
 remaining, cause, ok := control_sample(&c, &s, ticket, 110)
 testing.expect(t, ok && remaining == 0 && cause == .Revoked && s.phase == .Stopping)
 remaining, cause, ok = control_sample(&c, &s, ticket, 100)
 testing.expect(t, ok && remaining == 0 && cause == .Revoked)
}

@(test)
control_cancellation_precedes_expiry_and_stays_latched :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 c := Control{ticket = ticket}
 g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 10}}}
 s := Lifecycle{ticket = ticket, phase = .Held, owner_grant = &g}
 testing.expect(t, control_begin(&c, &s, &g, ticket, 100))
 control_cancel(&c)
 remaining, cause, ok := control_sample(&c, &s, ticket, 110)
 testing.expect(t, ok && remaining == 0 && cause == .Cancelled && s.phase == .Stopping)
 control_revoke(&c)
 remaining, cause, ok = control_sample(&c, &s, ticket, 111)
 testing.expect(t, ok && remaining == 0 && cause == .Cancelled && s.cause == .Cancelled)
}

@(test)
control_rejects_wrong_ticket_and_expires :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 wrong := ticket; wrong.attempt.owner += 1
 s := Lifecycle{ticket = ticket, phase = .Held}
 c := Control{ticket = ticket}
 g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 3}}}
 s.owner_grant = &g
 testing.expect(t, !control_begin(&c, &s, &g, wrong, 9) && !c.started)
 stale := g; stale.serial += 1
 testing.expect(t, !control_begin(&c, &s, &stale, ticket, 9) && !c.started && s.phase == .Held)
 testing.expect(t, control_begin(&c, &s, &g, ticket, 9))
 _, _, wrong_ok := control_sample(&c, &s, wrong, 100)
 testing.expect(t, !wrong_ok && s.phase == .Held && c.deadline.last_ms == 9)
 remaining, cause, ok := control_sample(&c, &s, ticket, 11)
 testing.expect(t, ok && remaining == 1 && cause == .None)
 remaining, cause, ok = control_sample(&c, &s, ticket, 10)
 testing.expect(t, ok && remaining == 0 && cause == .Timeout && s.phase == .Stopping)
}

// A stale sample must not consume the owner's pending stop or clock budget.
@(test)
control_stale_sample_cannot_latch_cancellation :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 wrong := ticket; wrong.serial += 1
 c := Control{ticket = ticket}
 g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 10}}}
 s := Lifecycle{ticket = ticket, phase = .Held, owner_grant = &g}
 testing.expect(t, control_begin(&c, &s, &g, ticket, 100))
 control_cancel(&c)
 remaining, cause, ok := control_sample(&c, &s, wrong, 110)
 testing.expect(t, !ok && remaining == 0 && cause == .None)
 testing.expect(t, s.phase == .Held && s.cause == .None && c.deadline.last_ms == 100 && !c.deadline.expired)
 remaining, cause, ok = control_sample(&c, &s, ticket, 110)
 testing.expect(t, ok && remaining == 0 && cause == .Cancelled && s.phase == .Stopping && s.cause == .Cancelled)
 testing.expect(t, c.deadline.last_ms == 100 && !c.deadline.expired)
}

// Each ticket component protects the pending cancellation and clock budget.
@(test)
control_rejects_each_ticket_substitution :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 for field in 0..<7 {
  c := Control{ticket = ticket}
  g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 10}}}
  s := Lifecycle{ticket = ticket, phase = .Held, owner_grant = &g}
  testing.expect(t, control_begin(&c, &s, &g, ticket, 100))
  control_cancel(&c)
  wrong := ticket
  switch field {
  case 0: wrong.attempt.run += 1
  case 1: wrong.attempt.generation += 1
  case 2: wrong.attempt.owner += 1
  case 3: wrong.attempt.execution += 1
  case 4: wrong.attempt.step += 1
  case 5: wrong.attempt.node += 1
  case 6: wrong.serial += 1
  }
  remaining, cause, ok := control_sample(&c, &s, wrong, 110)
  testing.expect(t, !ok && remaining == 0 && cause == .None)
  testing.expect(t, s.phase == .Held && s.cause == .None && c.deadline.last_ms == 100 && !c.deadline.expired)
  remaining, cause, ok = control_sample(&c, &s, ticket, 110)
  testing.expect(t, ok && remaining == 0 && cause == .Cancelled && s.cause == .Cancelled)
 }
}

// A stop observed immediately after reservation must not start a clock or
// charge a dispatch, and settlement must consume the reserved grant.
@(test)
control_cancel_before_clock_settles_without_dispatch :: proc(t: ^testing.T) {
 ticket := Ticket{{1, 2, 3, 4, 5, 6}, 7}
 c := Control{ticket = ticket}
 g := Grant{state = .Held, serial = ticket.serial, route = {request = {attempt = ticket.attempt}, limits = {deadline_ms = 10}}}
 s := Lifecycle{ticket = ticket, phase = .Held, owner_grant = &g, owner_control = &c}
 control_cancel(&c)
 cause, ok := control_sample_flags(&c, &s, ticket)
 testing.expect(t, ok && cause == .Cancelled && s.phase == .Stopping && !c.started && !s.charged)
 testing.expect(t, !lifecycle_dispatch(&s, ticket))
 testing.expect(t, grant_finish(&g, &s, ticket, {}))
 testing.expect(t, g.state == .Spent && s.phase == .Done && s.verdict == .Stopped && !s.charged && !s.published && !s.unresolved)
 testing.expect(t, s.owner_grant == nil && s.owner_control == nil)
}
