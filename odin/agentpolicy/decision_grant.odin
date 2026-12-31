package agentpolicy

import "base:intrinsics"

Decision_Usage :: struct {
 present, has_cost, has_is_byok, is_byok: bool,
 input_tokens, output_tokens: u64,
 cost: f64,
}
Decision_Receipt :: struct {
 ticket: Ticket,
 engine: Decision_Provider,
 operation: Decision_Operation,
 digest: [32]u8,
 verdict: Verdict,
 cause: Stop_Cause,
 status: u16,
 sends: u32,
 possible_write, unresolved: bool,
 usage: Decision_Usage,
}
Decision_Facts :: struct {
 returned, complete, clean, answer_valid, usage_valid: bool,
 status: u16,
 sends: u32,
 possible_write: bool,
 failure: Verdict,
 usage: Decision_Usage,
}
Decision_Grant :: struct {
 state: Grant_State,
 issuer: ^Decision_Grant,
 route: Decision_Route,
 public_authority: Public_Decision_Authority,
}
Decision_Run :: struct {
 phase: Phase,
 ticket: Ticket,
 cause: Stop_Cause,
 charged, sent: bool,
 receipt: Decision_Receipt,
 owner: ^Decision_Run,
 grant: ^Decision_Grant,
 clock: Deadline_Sample,
}

// Single writer, stable addresses, immutable borrowed strings through finish.
decision_issue :: proc(g: ^Decision_Grant, route: Decision_Route) -> Grant_Result {
 return decision_issue_bound(g, route, .Loopback, {})
}

decision_issue_public :: proc(g: ^Decision_Grant, route: Decision_Route, authority: Public_Decision_Authority) -> Grant_Result {
 return decision_issue_bound(g, route, .Public, authority)
}

@(private)
decision_issue_bound :: proc(g: ^Decision_Grant, route: Decision_Route, mode: Decision_Mode, authority: Public_Decision_Authority) -> Grant_Result {
 if g == nil { return .Invalid }
 if g.state != .Invalid { return .Duplicate }
 checked, reason := resolve_decision_bound(route.request, route.policy, route.launcher, route.workspace, route.limits, mode, authority)
 if reason != .None { return .Invalid }
 b := checked.request.binding
 if b.control.ticket != b.ticket { return .Stale }
 g^ = {state = .Fresh, issuer = g, route = checked, public_authority = authority}
 return .Ok
}

decision_begin :: proc(g: ^Decision_Grant, run: ^Decision_Run, route: Decision_Route) -> Grant_Result {
 if g == nil || run == nil || g.issuer != g { return .Invalid }
 if g.state != .Fresh || run.phase != .Idle { return .Duplicate }
 // The issuer's seal selects the resolver even if the candidate claims a
 // different mode. Loopback issuance always leaves the seal zero.
 authority := g.public_authority
 mode := .Loopback if authority == (Public_Decision_Authority{}) else Decision_Mode.Public
 checked, reason := resolve_decision_bound(route.request, route.policy, route.launcher, route.workspace, route.limits, mode, authority)
 if reason != .None || checked != g.route { return .Stale }
 b := checked.request.binding
 if b.control.ticket != b.ticket { return .Stale }
 g.state = .Held
 run^ = {phase = .Held, ticket = b.ticket, owner = run, grant = g,
         clock = deadline_begin(b.start_ms, checked.limits.deadline_ms)}
 return .Ok
}

@(private)
decision_owned :: proc(run: ^Decision_Run, g: ^Decision_Grant, ticket: Ticket) -> bool {
 return run != nil && g != nil && run.owner == run && run.grant == g &&
        g.issuer == g && g.state == .Held && run.ticket == ticket
}

decision_stop :: proc(run: ^Decision_Run, g: ^Decision_Grant, ticket: Ticket, cause: Stop_Cause) -> bool {
 if !decision_owned(run, g, ticket) || (run.phase != .Held && run.phase != .Running) ||
    cause == .None || cause > .Sink_Closed { return false }
 run.phase = .Stopping
 run.cause = cause
 return true
}

decision_sample :: proc(run: ^Decision_Run, g: ^Decision_Grant, ticket: Ticket, now: u64, external: Stop_Cause) -> Stop_Cause {
 if !decision_owned(run, g, ticket) { return .Permission_Denied }
 if run.phase == .Stopping { return run.cause }
 c := g.route.request.binding.control
 cause := external
 if c.ticket != ticket { cause = .Permission_Denied
 } else if intrinsics.atomic_load_explicit(&c.revoked, .Acquire) != 0 { cause = .Revoked
 } else if intrinsics.atomic_load_explicit(&c.cancelled, .Acquire) != 0 { cause = .Cancelled }
 if cause == .None {
  if _, live := deadline_remaining(&run.clock, now); !live { cause = .Timeout }
 }
 if cause != .None { _ = decision_stop(run, g, ticket, cause) }
 return run.cause
}

decision_dispatch :: proc(run: ^Decision_Run, g: ^Decision_Grant, ticket: Ticket, now: u64, external: Stop_Cause) -> bool {
 if !decision_owned(run, g, ticket) || run.phase != .Held ||
    decision_sample(run, g, ticket, now, external) != .None { return false }
 run.phase = .Running
 run.charged = true
 return true
}

decision_route_live :: proc(run: ^Decision_Run, g: ^Decision_Grant, route: Decision_Route) -> bool {
 return decision_owned(run, g, route.request.binding.ticket) && run.phase == .Running && g.route == route
}

decision_send :: proc(run: ^Decision_Run, g: ^Decision_Grant, route: Decision_Route, now: u64, external: Stop_Cause) -> bool {
 if !decision_route_live(run, g, route) || run.sent ||
    decision_sample(run, g, route.request.binding.ticket, now, external) != .None { return false }
 run.sent = true
 return true
}

@(private)
decision_usage_valid :: proc(usage: Decision_Usage, engine: Decision_Provider) -> bool {
 if !usage.present { return engine == .TypeSafe && usage == (Decision_Usage{}) }
 if usage.input_tokens > max(u64) - usage.output_tokens { return false }
 if usage.has_cost && (usage.cost < 0 || usage.cost - usage.cost != 0) { return false }
 return (usage.has_cost || usage.cost == 0) && (usage.has_is_byok || !usage.is_byok)
}

decision_finish :: proc(run: ^Decision_Run, g: ^Decision_Grant, ticket: Ticket, facts: Decision_Facts, now: u64, external: Stop_Cause) -> bool {
 if !decision_owned(run, g, ticket) || (run.phase != .Running && run.phase != .Stopping) ||
    (run.charged && !facts.returned) { return false }
 cause := decision_sample(run, g, ticket, now, external)
 verdict := facts.failure
 if verdict == .Ok || facts.sends != u32(run.sent) || (facts.possible_write && !run.sent) {
  verdict = .Contract_Violation
 }
 if cause != .None && (cause != .Protocol || verdict == .None) { verdict = .Stopped
 } else if verdict == .None {
  verdict = .Invalid_Result
  if run.charged && run.sent && facts.status == 200 && facts.complete &&
     facts.clean && facts.answer_valid && facts.usage_valid &&
     decision_usage_valid(facts.usage, g.route.request.binding.destination.engine) {
   verdict = .Ok
  }
 }
 b := g.route.request.binding
 run.receipt = {ticket = ticket, engine = b.destination.engine, operation = b.destination.operation,
                digest = b.digest, verdict = verdict, cause = cause, status = facts.status, sends = u32(run.sent),
                possible_write = run.sent && facts.possible_write, unresolved = run.sent && facts.possible_write && !(facts.complete && facts.clean)}
 if verdict == .Ok { run.receipt.usage = facts.usage }
 run.phase = .Done
 run.owner = nil
 run.grant = nil
 g.state = .Spent
 g.issuer = nil
 g.route = {}
 g.public_authority = {}
 return true
}
