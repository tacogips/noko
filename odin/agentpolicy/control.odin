package agentpolicy

import "base:intrinsics"

// Control has one owner; only the sticky flag setters may be called concurrently.
// Its ticket is fixed before reservation and must remain live through settlement.
Control :: struct {
 ticket: Ticket,
 revoked, cancelled: u32,
 deadline: Deadline_Sample,
 started: bool,
}

control_revoke :: proc(c: ^Control) {
 if c != nil { intrinsics.atomic_store_explicit(&c.revoked, 1, .Release) }
}
control_cancel :: proc(c: ^Control) {
 if c != nil { intrinsics.atomic_store_explicit(&c.cancelled, 1, .Release) }
}

// Called after successful reservation, before invoking a clock or other callback.
// The owner supplies the first clock reading only after this transition.
control_begin :: proc(c: ^Control, s: ^Lifecycle, g: ^Grant, ticket: Ticket, now_ms: u64) -> bool {
 if c == nil || s == nil || g == nil || c.started || c.ticket != ticket || s.ticket != ticket || s.owner_grant != g || (s.owner_control != nil && s.owner_control != c) || s.phase != .Held || g.state != .Held || g.serial != ticket.serial || g.route.request.attempt != ticket.attempt || g.route.limits.deadline_ms == 0 { return false }
 s.owner_control = c
 c.deadline = deadline_begin(now_ms, g.route.limits.deadline_ms)
 c.started = true
 return true
}

// Samples flags in the specified priority before checking the clock. A latched
// stop is sticky, even if later samples would otherwise permit publication.
control_sample_flags :: proc(c: ^Control, s: ^Lifecycle, ticket: Ticket) -> (cause: Stop_Cause, accepted: bool) {
 if c == nil || s == nil || s.owner_control != c || c.ticket != ticket || s.ticket != ticket || (s.phase != .Held && s.phase != .Running && s.phase != .Stopping) || (!c.started && s.phase != .Held && s.phase != .Stopping) { return .None, false }
 if s.phase == .Stopping { return s.cause, true }
 if intrinsics.atomic_load_explicit(&c.revoked, .Acquire) != 0 { cause = .Revoked
 } else if intrinsics.atomic_load_explicit(&c.cancelled, .Acquire) != 0 { cause = .Cancelled }
 if cause != .None { _ = lifecycle_stop(s, ticket, cause) }
 return cause, true
}

control_sample :: proc(c: ^Control, s: ^Lifecycle, ticket: Ticket, now_ms: u64) -> (remaining: u64, cause: Stop_Cause, accepted: bool) {
 if c == nil || !c.started { return 0, .None, false }
 cause, accepted = control_sample_flags(c, s, ticket)
 if !accepted || cause != .None { return 0, cause, accepted }
 {
  valid: bool
  remaining, valid = deadline_remaining(&c.deadline, now_ms)
  if !valid { cause = .Timeout }
 }
 if cause != .None { _ = lifecycle_stop(s, ticket, cause) }
 return remaining, cause, true
}

// Reserve only after validating the control identity. A stale control must not
// consume the grant, because the real owner may still need to use it. This
// transition does not read the clock or invoke caller code.
controlled_begin :: proc(g: ^Grant, s: ^Lifecycle, c: ^Control, route: Route, serial: u64) -> Grant_Result {
 if g == nil || s == nil || c == nil || g.state == .Invalid { return .Invalid }
 if g.state != .Fresh || s.phase != .Idle || c.started { return .Duplicate }
 ticket := Ticket{route.request.attempt, serial}
 if serial == 0 || c.ticket != ticket || g.serial != serial || g.route.request.attempt != ticket.attempt { return .Stale }
 result := grant_begin(g, s, route, serial)
 if result == .Ok { s.owner_control = c }
 return result
}
