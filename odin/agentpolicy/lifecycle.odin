package agentpolicy

import agent "../../vendor/miko/agent"

// These single-writer transitions perform no IO. A host must bind each run
// to a grant before dispatch and retain the grant until settlement.
Attempt :: struct { run, generation, owner, execution, step, node: u64 }
Ticket :: struct { attempt: Attempt, serial: u64 }
Phase :: enum u8 { Idle, Held, Running, Stopping, Done }
Stop_Cause :: enum u8 { None, Revoked, Cancelled, Timeout, Permission_Denied, Protocol, Limit, Sink_Closed }
Stop_Class :: enum u8 { Unknown, End_Turn, Max_Tokens, Refusal, Tool_Use }
Verdict :: enum u8 { None, Ok, Stopped, Contract_Violation, Out_Of_Memory, Cancelled, Empty_Response, Protocol, Process, Transport, Driver_Failed, Cleanup_Failed, Truncated, Refused, Tool_Stop, Unverified, Invalid_Result, Invalid_Usage }
Finish_Facts :: struct {
 returned: bool,
 attempts: u32,
 primary, close: agent.Error_Kind,
 unknown_outcome: bool,
 stop_class: Stop_Class,
 output_valid, usage_valid, usage_present: bool,
 result_out_of_memory: bool,
 final_stop: Stop_Cause,
}
Lifecycle :: struct {
 ticket: Ticket,
 // The issuer keeps grants at stable addresses until settlement. Ticket
 // equality alone does not distinguish two independently issued grants.
 owner_grant: ^Grant,
 owner_control: ^Control,
 phase: Phase,
 max_events: u32,
 max_bytes: u64,
 events: u32,
 bytes: u64,
 charged, published, usage_committed, unresolved, cleanup_failed: bool,
 cause: Stop_Cause,
 verdict: Verdict,
 primary, close: agent.Error_Kind,
}

@(private)
ticket_valid :: proc(t: Ticket) -> bool {
 a := t.attempt
 return t.serial != 0 && a.run != 0 && a.generation != 0 && a.owner != 0 && a.execution != 0 && a.step != 0 && a.node != 0
}

// A held lifecycle is created only by the coupled grant reservation.
@(private)
lifecycle_begin :: proc(s: ^Lifecycle, ticket: Ticket, max_events: u32, max_bytes: u64) -> bool {
 if s == nil || s.phase != .Idle || !ticket_valid(ticket) { return false }
 s^ = {ticket = ticket, phase = .Held, max_events = max_events, max_bytes = max_bytes}
 return true
}
lifecycle_dispatch :: proc(s: ^Lifecycle, ticket: Ticket) -> bool {
 if s == nil || s.phase != .Held || s.ticket != ticket { return false }
 s.phase = .Running
 s.charged = true
 return true
}
lifecycle_stop :: proc(s: ^Lifecycle, ticket: Ticket, cause: Stop_Cause) -> bool {
 if s == nil || (s.phase != .Held && s.phase != .Running) || s.ticket != ticket || cause == .None || cause > .Sink_Closed { return false }
 s.phase = .Stopping
 s.cause = cause
 return true
}
lifecycle_observe :: proc(s: ^Lifecycle, ticket: Ticket, bytes: u64, permission_denied, invalid_kind, sink_closed: bool) -> bool {
 if s == nil || s.phase != .Running || s.ticket != ticket { return false }
 if permission_denied { s.phase = .Stopping; s.cause = .Permission_Denied; return true }
 if invalid_kind { s.phase = .Stopping; s.cause = .Protocol; return true }
 if s.events >= s.max_events || s.bytes > s.max_bytes || bytes > s.max_bytes - s.bytes {
  s.phase = .Stopping; s.cause = .Limit; return true
 }
 s.events += 1
 s.bytes += bytes
 if sink_closed { s.phase = .Stopping; s.cause = .Sink_Closed }
 return true
}
@(private)
classify_facts :: proc(cause: Stop_Cause, f: Finish_Facts) -> Verdict {
 if cause != .None || f.final_stop != .None { return .Stopped }
 if f.attempts > 1 || (f.primary == .None && f.attempts != 1) { return .Contract_Violation }
 #partial switch f.primary {
 case .None:
 case .OutOfMemory: return .Out_Of_Memory
 case .Cancelled: return .Cancelled
 case .EmptyResponse: return .Empty_Response
 case .Protocol: return .Protocol
 case .Process: return .Process
 case .Transport: return .Transport
 case: return .Driver_Failed
 }
 if f.close != .None { return .Cleanup_Failed }
 #partial switch f.stop_class {
 case .End_Turn:
 case .Max_Tokens: return .Truncated
 case .Refusal: return .Refused
 case .Tool_Use: return .Tool_Stop
 case: return .Unverified
 }
 if f.result_out_of_memory { return .Out_Of_Memory }
 if !f.output_valid { return .Invalid_Result }
 if !f.usage_valid { return .Invalid_Usage }
 return .Ok
}
// Only grant_finish may expose settlement: it spends the held grant in the
// same single-writer transition as the lifecycle update.
@(private)
lifecycle_finish :: proc(s: ^Lifecycle, ticket: Ticket, facts: Finish_Facts) -> bool {
 if s == nil || (s.phase != .Running && s.phase != .Stopping) || s.ticket != ticket || (s.charged && !facts.returned) { return false }
 if s.cause == .None { s.cause = facts.final_stop }
 s.verdict = classify_facts(s.cause, facts)
 s.primary = facts.primary
 s.close = facts.close
 s.cleanup_failed = facts.close != .None
 s.published = s.charged && s.verdict == .Ok
 s.usage_committed = s.published && facts.usage_present
 s.unresolved = s.charged && (s.verdict != .Ok || facts.unknown_outcome)
 s.phase = .Done
 return true
}
