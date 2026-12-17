package agentpolicy

import "core:testing"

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
