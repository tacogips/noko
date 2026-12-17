package agentpolicy

// The trusted issuer must supply unique serials, keep grants at stable addresses,
// serialize access, and keep the borrowed route inputs immutable.
Grant_State :: enum u8 { Invalid, Fresh, Held, Spent }
Grant :: struct { state: Grant_State, route: Route, serial: u64 }
Grant_Result :: enum u8 { Ok, Invalid, Duplicate, Stale }

// Re-resolve instead of trusting caller-constructed Route values.
grant_issue :: proc(g: ^Grant, route: Route, serial: u64) -> Grant_Result {
 if g == nil || serial == 0 { return .Invalid }
 if g.state != .Invalid { return .Duplicate }
 checked, reason := resolve(route.request, route.policy, route.launcher, route.workspace, route.limits)
 if reason != .None || checked != route { return .Invalid }
 g^ = {state = .Fresh, route = checked, serial = serial}
 return .Ok
}

// A mismatched caller never consumes another owner's grant.
@(private)
grant_reserve :: proc(g: ^Grant, route: Route, serial: u64) -> Grant_Result {
 if g == nil || g.state == .Invalid { return .Invalid }
 if g.state != .Fresh { return .Duplicate }
 if serial == 0 || serial != g.serial { return .Stale }
 checked, reason := resolve(route.request, route.policy, route.launcher, route.workspace, route.limits)
 if reason != .None || checked != route || checked != g.route { return .Stale }
 g.state = .Held
 return .Ok
}

@(private)
grant_spend :: proc(g: ^Grant, serial: u64) -> Grant_Result {
 if g == nil || g.state == .Invalid { return .Invalid }
 if g.state != .Held { return .Duplicate }
 if serial == 0 || serial != g.serial { return .Stale }
 g.state = .Spent
 return .Ok
}

// Reserve and initialize together: a rejected binding or a non-idle run must
// leave both objects untouched.  The caller serializes access to both objects.
grant_begin :: proc(g: ^Grant, s: ^Lifecycle, route: Route, serial: u64) -> Grant_Result {
 if g == nil || s == nil { return .Invalid }
 if s.phase != .Idle { return .Duplicate }
 result := grant_reserve(g, route, serial)
 if result != .Ok { return result }
 ticket := Ticket{route.request.attempt, serial}
 // A successfully resolved route and nonzero serial guarantee a valid ticket.
 begun := lifecycle_begin(s, ticket, route.limits.events, route.limits.stream_bytes)
 assert(begun)
 s.owner_grant = g
 return .Ok
}

// Settlement and spending form one single-writer transition. Validate every
// guard before either mutation, including the return of a dispatched driver.
grant_finish :: proc(g: ^Grant, s: ^Lifecycle, ticket: Ticket, facts: Finish_Facts) -> bool {
 if g == nil || s == nil || g.state != .Held || g.serial != ticket.serial || g.route.request.attempt != ticket.attempt { return false }
 if s.owner_grant != g || (s.phase != .Running && s.phase != .Stopping) || s.ticket != ticket || (s.charged && !facts.returned) || facts.final_stop > .Sink_Closed { return false }
 finished := lifecycle_finish(s, ticket, facts)
 spent := grant_spend(g, ticket.serial)
 assert(finished && spent == .Ok)
 // The borrow ends at settlement. Do not leave dangling owner addresses in
 // a terminal lifecycle that the caller may retain after destroying them.
 s.owner_grant = nil
 s.owner_control = nil
 return true
}
