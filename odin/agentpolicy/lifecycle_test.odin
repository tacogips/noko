#+test
package agentpolicy
import "core:testing"
import agent "../../vendor/miko/agent"

// The reviewed specification retains driver uncertainty independently of
// the verdict and only records unresolved work after a charged dispatch.
@(test)
lifecycle_preserves_driver_uncertainty :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 values := [2]bool{false, true}
 for unknown in values {
  s: Lifecycle
  testing.expect(t, lifecycle_begin(&s, ticket, 1, 1))
  testing.expect(t, lifecycle_dispatch(&s, ticket))
  facts := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, unknown_outcome = unknown}
  testing.expect(t, lifecycle_finish(&s, ticket, facts))
  testing.expect(t, s.verdict == .Ok && s.published && s.unresolved == unknown)
 }
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 1, 1))
 testing.expect(t, lifecycle_stop(&s, ticket, .Revoked))
 testing.expect(t, lifecycle_finish(&s, ticket, Finish_Facts{unknown_outcome = true}))
 testing.expect(t, !s.charged && !s.published && !s.unresolved)
}

// Every component of the ticket fences all operations, even when the
// rejected event would otherwise stop or settle the run.
@(test)
lifecycle_rejects_each_ticket_component_without_mutation :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 variants := [7]Ticket{ticket, ticket, ticket, ticket, ticket, ticket, ticket}
 variants[0].attempt.run += 1
 variants[1].attempt.generation += 1
 variants[2].attempt.owner += 1
 variants[3].attempt.execution += 1
 variants[4].attempt.step += 1
 variants[5].attempt.node += 1
 variants[6].serial += 1
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 2, 5))
 for wrong in variants {
  before := s
  testing.expect(t, !lifecycle_dispatch(&s, wrong) && s == before)
 }
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 for wrong in variants {
  before := s
  testing.expect(t, !lifecycle_observe(&s, wrong, max(u64), true, true, true) && s == before)
  testing.expect(t, !lifecycle_stop(&s, wrong, .Cancelled) && s == before)
  testing.expect(t, !lifecycle_finish(&s, wrong, Finish_Facts{returned = true}) && s == before)
 }
 testing.expect(t, lifecycle_observe(&s, ticket, 1, false, false, false))
 testing.expect(t, s.events == 1 && s.bytes == 1)
}

@(test)
lifecycle_final_sample_preserves_prior_stop_and_evidence :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 2, 5))
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 testing.expect(t, lifecycle_stop(&s, ticket, .Cancelled))
 facts := Finish_Facts{returned = true, attempts = 1, primary = .Process, close = .CloseTimeout, unknown_outcome = true, final_stop = .Timeout, usage_present = true}
 testing.expect(t, lifecycle_finish(&s, ticket, facts))
 testing.expect(t, s.cause == .Cancelled && s.verdict == .Stopped)
 testing.expect(t, s.primary == .Process && s.close == .CloseTimeout && s.cleanup_failed && s.unresolved)
 testing.expect(t, !s.published && !s.usage_committed)
}

@(test)
lifecycle_error_and_terminal_evidence_matrix :: proc(t: ^testing.T) {
 good := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}
 cases := [?]struct { error: agent.Error_Kind, verdict: Verdict }{
  {.OutOfMemory, .Out_Of_Memory}, {.Cancelled, .Cancelled},
  {.EmptyResponse, .Empty_Response}, {.Protocol, .Protocol},
  {.Process, .Process}, {.Transport, .Transport},
  {.UnsupportedProtocolVersion, .Driver_Failed}, {.EnvNotProvided, .Driver_Failed},
  {.EnvConflict, .Driver_Failed}, {.InvalidParams, .Driver_Failed},
  {.UnsupportedCapability, .Driver_Failed}, {.InterruptUnsupported, .Driver_Failed},
  {.CloseTimeout, .Driver_Failed}, {.Codex, .Driver_Failed}, {.Internal, .Driver_Failed},
 }
 for c in cases {
  facts := good; facts.primary = c.error; facts.close = .CloseTimeout
  testing.expect(t, classify_facts(.None, facts) == c.verdict)
 }
 stops := [?]struct { stop: Stop_Class, verdict: Verdict }{
  {.Unknown, .Unverified}, {.Max_Tokens, .Truncated},
  {.Refusal, .Refused}, {.Tool_Use, .Tool_Stop},
 }
 for c in stops {
  facts := good; facts.stop_class = c.stop; facts.output_valid = false; facts.usage_valid = false
  testing.expect(t, classify_facts(.None, facts) == c.verdict)
 }
 facts := good; facts.attempts = 0
 testing.expect(t, classify_facts(.None, facts) == .Contract_Violation)
 facts.primary = .Process
 testing.expect(t, classify_facts(.None, facts) == .Process)
 facts.attempts = 2
 testing.expect(t, classify_facts(.None, facts) == .Contract_Violation)
}

@(test)
lifecycle_ownership_and_settlement :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 other := ticket; other.attempt.generation += 1
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 2, 5))
 testing.expect(t, !lifecycle_dispatch(&s, other) && s.phase == .Held && !s.charged)
 testing.expect(t, lifecycle_dispatch(&s, ticket) && s.charged)
 testing.expect(t, !lifecycle_dispatch(&s, ticket))
 testing.expect(t, !lifecycle_observe(&s, other, max(u64), false, false, false) && s.events == 0)
 testing.expect(t, lifecycle_observe(&s, ticket, 5, false, false, false) && s.events == 1 && s.bytes == 5)
 testing.expect(t, lifecycle_observe(&s, ticket, 1, false, false, false) && s.cause == .Limit && s.events == 1 && s.bytes == 5)
 testing.expect(t, !lifecycle_stop(&s, ticket, .Cancelled) && s.cause == .Limit)
 facts := Finish_Facts{returned = false, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}
 testing.expect(t, !lifecycle_finish(&s, ticket, facts) && s.phase == .Stopping)
 facts.returned = true
 facts.primary = .Process; facts.close = .CloseTimeout
 testing.expect(t, lifecycle_finish(&s, ticket, facts))
 testing.expect(t, s.phase == .Done && s.verdict == .Stopped && s.cause == .Limit && s.primary == .Process && s.close == .CloseTimeout && s.cleanup_failed && s.unresolved && !s.published && !s.usage_committed)
 before := s
 testing.expect(t, !lifecycle_finish(&s, ticket, facts) && !lifecycle_stop(&s, ticket, .Timeout) && !lifecycle_observe(&s, ticket, 0, false, false, false) && s == before)
}

@(test)
lifecycle_success_and_prelaunch_stop :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 1, 1, 1, 1, 1}, 1}
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 1, 1))
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 facts := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}
 testing.expect(t, lifecycle_finish(&s, ticket, facts))
 testing.expect(t, s.verdict == .Ok && s.published && s.usage_committed && !s.unresolved)
 p: Lifecycle
 testing.expect(t, lifecycle_begin(&p, ticket, 1, 1) && lifecycle_stop(&p, ticket, .Revoked))
 testing.expect(t, lifecycle_finish(&p, ticket, Finish_Facts{}))
 testing.expect(t, !p.charged && !p.published && p.cause == .Revoked && p.verdict == .Stopped)
}

@(test)
lifecycle_classification_precedence :: proc(t: ^testing.T) {
 good := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}
 testing.expect(t, classify_facts(.None, good) == .Ok)
 f := good; f.final_stop = .Timeout; f.primary = .OutOfMemory
 testing.expect(t, classify_facts(.None, f) == .Stopped)
 f = good; f.attempts = 2; f.primary = .Process
 testing.expect(t, classify_facts(.None, f) == .Contract_Violation)
 f = good; f.primary = .Process; f.close = .CloseTimeout
 testing.expect(t, classify_facts(.None, f) == .Process)
 f = good; f.close = .CloseTimeout
 testing.expect(t, classify_facts(.None, f) == .Cleanup_Failed)
 f = good; f.stop_class = .Unknown
 testing.expect(t, classify_facts(.None, f) == .Unverified)
 f = good; f.output_valid = false; f.usage_valid = false
 testing.expect(t, classify_facts(.None, f) == .Invalid_Result)
 f = good; f.usage_valid = false
 testing.expect(t, classify_facts(.None, f) == .Invalid_Usage)
}

@(test)
result_allocation_failure_preserves_driver_evidence :: proc(t: ^testing.T) {
 ticket := Ticket{attempt = {1, 2, 3, 4, 5, 6}, serial = 7}
 state := Lifecycle{ticket = ticket, phase = .Running, charged = true}
 facts := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, result_out_of_memory = true, usage_valid = true}
 testing.expect(t, lifecycle_finish(&state, ticket, facts))
 testing.expect_value(t, state.verdict, .Out_Of_Memory)
 testing.expect_value(t, state.primary, .None)
 testing.expect(t, !state.published && state.unresolved)
 facts.primary = .Process
 testing.expect_value(t, classify_facts(.None, facts), .Process)
 facts.primary = .None
 facts.close = .CloseTimeout
 testing.expect_value(t, classify_facts(.None, facts), .Cleanup_Failed)
 facts.close = .None
 facts.stop_class = .Unknown
 testing.expect_value(t, classify_facts(.None, facts), .Unverified)
}

@(test)
lifecycle_rejects_each_wrong_ticket_field :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 variants := [7]Ticket{ticket, ticket, ticket, ticket, ticket, ticket, ticket}
 variants[0].attempt.run += 1
 variants[1].attempt.generation += 1
 variants[2].attempt.owner += 1
 variants[3].attempt.execution += 1
 variants[4].attempt.step += 1
 variants[5].attempt.node += 1
 variants[6].serial += 1
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 2, 5))
 for wrong in variants {
  before := s
  testing.expect(t, !lifecycle_dispatch(&s, wrong) && s == before)
  testing.expect(t, !lifecycle_stop(&s, wrong, .Timeout) && s == before)
 }
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 for wrong in variants {
  before := s
  testing.expect(t, !lifecycle_observe(&s, wrong, max(u64), true, true, true) && s == before)
  testing.expect(t, !lifecycle_finish(&s, wrong, Finish_Facts{returned = true}) && s == before)
  testing.expect(t, !lifecycle_stop(&s, wrong, .Timeout) && s == before)
 }
}

@(test)
lifecycle_terminal_states_are_inert :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 causes := [7]Stop_Cause{.Revoked, .Cancelled, .Timeout, .Permission_Denied, .Protocol, .Limit, .Sink_Closed}
 for cause in causes {
  s: Lifecycle
  testing.expect(t, lifecycle_begin(&s, ticket, 1, 1))
  testing.expect(t, lifecycle_dispatch(&s, ticket))
  testing.expect(t, lifecycle_stop(&s, ticket, cause))
  testing.expect(t, lifecycle_finish(&s, ticket, Finish_Facts{returned = true, final_stop = .Timeout}))
  before := s
  testing.expect(t, s.cause == cause && s.verdict == .Stopped)
  testing.expect(t, !lifecycle_dispatch(&s, ticket) && s == before)
  testing.expect(t, !lifecycle_stop(&s, ticket, .Cancelled) && s == before)
  testing.expect(t, !lifecycle_observe(&s, ticket, 0, false, false, false) && s == before)
  testing.expect(t, !lifecycle_finish(&s, ticket, Finish_Facts{returned = true}) && s == before)
 }
}

@(test)
lifecycle_stopping_blocks_actions_until_return :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 causes := [7]Stop_Cause{.Revoked, .Cancelled, .Timeout, .Permission_Denied, .Protocol, .Limit, .Sink_Closed}
 for first in causes {
  s: Lifecycle
  testing.expect(t, lifecycle_begin(&s, ticket, 2, 10))
  testing.expect(t, lifecycle_dispatch(&s, ticket))
  testing.expect(t, lifecycle_observe(&s, ticket, 3, false, false, false))
  testing.expect(t, lifecycle_stop(&s, ticket, first))
  before := s
  testing.expect(t, !lifecycle_dispatch(&s, ticket) && s == before)
  testing.expect(t, !lifecycle_observe(&s, ticket, max(u64), true, true, true) && s == before)
  for second in causes {
   testing.expect(t, !lifecycle_stop(&s, ticket, second) && s == before)
  }
  facts := Finish_Facts{attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true, final_stop = .Timeout}
  testing.expect(t, !lifecycle_finish(&s, ticket, facts) && s == before)
  facts.returned = true
  testing.expect(t, lifecycle_finish(&s, ticket, facts))
  testing.expect(t, s.phase == .Done && s.cause == first && s.verdict == .Stopped)
  testing.expect(t, s.events == 1 && s.bytes == 3 && !s.published && !s.usage_committed && s.unresolved)
 }
}

@(test)
lifecycle_stream_small_domain :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 for event_cap in u32(0)..<4 {
  for byte_cap in u64(0)..<4 {
   for first in u64(0)..<5 {
    for second in u64(0)..<5 {
     s: Lifecycle
     testing.expect(t, lifecycle_begin(&s, ticket, event_cap, byte_cap))
     testing.expect(t, lifecycle_dispatch(&s, ticket))
     testing.expect(t, lifecycle_observe(&s, ticket, first, false, false, false))
     first_ok := event_cap >= 1 && first <= byte_cap
     if !first_ok {
      testing.expect(t, s.phase == .Stopping && s.cause == .Limit && s.events == 0 && s.bytes == 0)
      before := s
      testing.expect(t, !lifecycle_observe(&s, ticket, second, false, false, false) && s == before)
      continue
     }
     testing.expect(t, s.phase == .Running && s.events == 1 && s.bytes == first)
     testing.expect(t, lifecycle_observe(&s, ticket, second, false, false, false))
     if event_cap >= 2 && first + second <= byte_cap {
      testing.expect(t, s.phase == .Running && s.events == 2 && s.bytes == first + second)
     } else {
      testing.expect(t, s.phase == .Stopping && s.cause == .Limit && s.events == 1 && s.bytes == first)
     }
    }
   }
  }
 }
}

@(test)
lifecycle_event_boundary_and_precedence :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 2, max(u64)))
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 testing.expect(t, lifecycle_observe(&s, ticket, max(u64), false, false, false))
 testing.expect(t, s.events == 1 && s.bytes == max(u64) && s.phase == .Running)
 testing.expect(t, lifecycle_observe(&s, ticket, 1, false, false, false))
 testing.expect(t, s.events == 1 && s.bytes == max(u64) && s.cause == .Limit)

 p: Lifecycle
 testing.expect(t, lifecycle_begin(&p, ticket, 0, 0) && lifecycle_dispatch(&p, ticket))
 testing.expect(t, lifecycle_observe(&p, ticket, 1, true, true, true))
 testing.expect(t, p.cause == .Permission_Denied && p.events == 0 && p.bytes == 0)
 q: Lifecycle
 testing.expect(t, lifecycle_begin(&q, ticket, 0, 0) && lifecycle_dispatch(&q, ticket))
 testing.expect(t, lifecycle_observe(&q, ticket, 1, false, true, true))
 testing.expect(t, q.cause == .Protocol && q.events == 0 && q.bytes == 0)
 r: Lifecycle
 testing.expect(t, lifecycle_begin(&r, ticket, 1, 0) && lifecycle_dispatch(&r, ticket))
 testing.expect(t, lifecycle_observe(&r, ticket, 0, false, false, true))
 testing.expect(t, r.cause == .Sink_Closed && r.events == 1 && r.bytes == 0)
}

// Check all competing event decisions together, including the stale-ticket
// guard, so a later change cannot count a denied or malformed event.
@(test)
lifecycle_event_competing_decisions :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 choices := [2]bool{false, true}
 for stale in choices {
  for denied in choices {
   for invalid in choices {
    for full in choices {
     for closed in choices {
      s := Lifecycle{ticket = ticket, phase = .Running, max_events = 1, max_bytes = 1}
      if full { s.events = 1 }
      before := s
      supplied := ticket
      if stale { supplied.serial += 1 }
      accepted := lifecycle_observe(&s, supplied, 1, denied, invalid, closed)
      if stale {
       testing.expect(t, !accepted && s == before)
       continue
      }
      testing.expect(t, accepted)
      expected := Stop_Cause.None
      if denied { expected = .Permission_Denied
      } else if invalid { expected = .Protocol
      } else if full { expected = .Limit
      } else if closed { expected = .Sink_Closed }
      testing.expect(t, s.cause == expected)
      if denied || invalid || full {
       testing.expect(t, s.events == before.events && s.bytes == before.bytes && s.phase == .Stopping)
      } else {
       testing.expect(t, s.events == 1 && s.bytes == 1)
       testing.expect(t, s.phase == (.Running if expected == .None else .Stopping))
      }
     }
    }
   }
  }
 }
}

@(test)
lifecycle_invalid_identity_never_opens :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 invalid := [7]Ticket{ticket, ticket, ticket, ticket, ticket, ticket, ticket}
 invalid[0].attempt.run = 0
 invalid[1].attempt.generation = 0
 invalid[2].attempt.owner = 0
 invalid[3].attempt.execution = 0
 invalid[4].attempt.step = 0
 invalid[5].attempt.node = 0
 invalid[6].serial = 0
 for candidate in invalid {
  s: Lifecycle
  before := s
  testing.expect(t, !lifecycle_begin(&s, candidate, 1, 1) && s == before)
 }
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 1, 1))
 before := s
 testing.expect(t, !lifecycle_stop(&s, ticket, .None) && s == before)
 testing.expect(t, !lifecycle_finish(&s, ticket, Finish_Facts{returned = true}) && s == before)
}

// The reviewed publication invariant requires every success fact together.
@(test)
lifecycle_publication_requires_all_evidence :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 good := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}
 cases := [?]struct { facts: Finish_Facts, verdict: Verdict }{
  {Finish_Facts{returned = true, attempts = 0, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}, .Contract_Violation},
  {Finish_Facts{returned = true, attempts = 1, primary = .Process, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}, .Process},
  {Finish_Facts{returned = true, attempts = 1, close = .CloseTimeout, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}, .Cleanup_Failed},
  {Finish_Facts{returned = true, attempts = 1, stop_class = .Unknown, output_valid = true, usage_valid = true, usage_present = true}, .Unverified},
  {Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, usage_valid = true, usage_present = true}, .Invalid_Result},
  {Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_present = true}, .Invalid_Usage},
  {Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true, final_stop = .Revoked}, .Stopped},
 }
 for c in cases {
  s: Lifecycle
  testing.expect(t, lifecycle_begin(&s, ticket, 1, 1) && lifecycle_dispatch(&s, ticket))
  testing.expect(t, lifecycle_finish(&s, ticket, c.facts))
  testing.expect(t, s.verdict == c.verdict && !s.published && !s.usage_committed)
 }
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 1, 1) && lifecycle_dispatch(&s, ticket))
 good.usage_present = false
 testing.expect(t, lifecycle_finish(&s, ticket, good))
 testing.expect(t, s.verdict == .Ok && s.published && !s.usage_committed)
}

@(test)
lifecycle_rejects_each_ticket_field_without_mutation :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 variants := [?]Ticket{ticket, ticket, ticket, ticket, ticket, ticket, ticket}
 variants[0].attempt.run += 1
 variants[1].attempt.generation += 1
 variants[2].attempt.owner += 1
 variants[3].attempt.execution += 1
 variants[4].attempt.step += 1
 variants[5].attempt.node += 1
 variants[6].serial += 1
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, ticket, 2, 10))
 for wrong in variants {
  before := s
  testing.expect(t, !lifecycle_dispatch(&s, wrong) && s == before)
  testing.expect(t, !lifecycle_stop(&s, wrong, .Cancelled) && s == before)
 }
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 for wrong in variants {
  before := s
  testing.expect(t, !lifecycle_observe(&s, wrong, 11, true, true, true) && s == before)
  testing.expect(t, !lifecycle_stop(&s, wrong, .Cancelled) && s == before)
  testing.expect(t, !lifecycle_finish(&s, wrong, Finish_Facts{returned = true}) && s == before)
 }
}

// A settled lifecycle is absorbing even for the original owner and late input.
@(test)
lifecycle_done_rejects_all_late_actions :: proc(t: ^testing.T) {
 ticket := Ticket{Attempt{1, 2, 3, 4, 5, 6}, 7}
 facts := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}
 cases := [2]bool{false, true}
 for stopped in cases {
  s: Lifecycle
  testing.expect(t, lifecycle_begin(&s, ticket, 2, 10))
  testing.expect(t, lifecycle_dispatch(&s, ticket))
  if stopped { testing.expect(t, lifecycle_stop(&s, ticket, .Cancelled)) }
  testing.expect(t, lifecycle_finish(&s, ticket, facts))
  before := s
  testing.expect(t, !lifecycle_begin(&s, ticket, 2, 10) && s == before)
  testing.expect(t, !lifecycle_dispatch(&s, ticket) && s == before)
  testing.expect(t, !lifecycle_observe(&s, ticket, 1, false, false, false) && s == before)
  testing.expect(t, !lifecycle_stop(&s, ticket, .Timeout) && s == before)
  testing.expect(t, !lifecycle_finish(&s, ticket, facts) && s == before)
 }
}
