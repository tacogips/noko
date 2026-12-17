// Independent lifecycle model mirroring the pure production transitions in
// lifecycle.odin and grant.odin. Starts Fresh/Idle, models begin
// (Fresh -> Held) with two owners (1/2) and two serials (42/43), tiny caps
// (max_events = 2, max_bytes = 3 event byte deltas 0/1/2), every finish
// settlement row, and independent history witnesses (dispatches, finishes,
// stutter_ok) for at-most-once dispatch/finish and terminal stuttering.
// Admission, control sampling, usage accounting and the worker process
// boundary are outside this model; production replay is still required.
module model {
  type State = { phase: str, grant_state: str, charged: bool, published: bool, spent: bool, usage: bool, unresolved: bool, cleanup_failed: bool, cause: str, verdict: str, accepted: bool, events: int, bytes: int, dispatches: int, finishes: int, stutter_ok: bool, op: str, owner: int, serial: int, returned: bool, valid: bool, nbytes: int }
  var s: State
  val maxEvents = 2
  val maxBytes = 3
  action init = s' = { phase: "Idle", grant_state: "Fresh", charged: false, published: false, spent: false, usage: false, unresolved: false, cleanup_failed: false, cause: "None", verdict: "None", accepted: true, events: 0, bytes: 0, dispatches: 0, finishes: 0, stutter_ok: true, op: "init", owner: 1, serial: 42, returned: false, valid: false, nbytes: 0 }
  action apply(op: str, owner: int, serial: int, returned: bool, valid: bool, nbytes: int): bool = {
    val ticketOk = owner == 1 and serial == 42
    val beginOk = ticketOk and op == "begin" and s.phase == "Idle" and s.grant_state == "Fresh"
    val dispatchOk = ticketOk and op == "dispatch" and s.phase == "Held"
    val stopOk = ticketOk and op == "stop" and (s.phase == "Held" or s.phase == "Running")
    val eventRunning = ticketOk and s.phase == "Running"
    val overflow = eventRunning and op == "event" and (s.events >= maxEvents or s.bytes + nbytes > maxBytes)
    val counted = eventRunning and op == "event" and not(overflow)
    val sinkCounted = eventRunning and op == "sink_closed" and not(s.events >= maxEvents or s.bytes > maxBytes)
    val permissionOk = eventRunning and op == "permission"
    val invalidOk = eventRunning and op == "invalid_event"
    val sinkOk = eventRunning and op == "sink_closed"
    val isFinish = op == "finish" or op == "finish_stopped" or op == "finish_usage" or op == "finish_unknown" or op == "finish_invalid_usage" or op == "finish_cleanup" or op == "finish_refusal" or op == "finish_truncated" or op == "finish_unverified" or op == "finish_tool" or op == "finish_oom" or op == "finish_primary" or op == "finish_contract0" or op == "finish_contract2"
    val finishOk = ticketOk and isFinish and s.grant_state == "Held" and (s.phase == "Running" or s.phase == "Stopping") and (not(s.charged) or returned)
    val finalStop = op == "finish_stopped"
    val causeAfter = if (s.cause != "None") s.cause else if (finalStop) "Timeout" else "None"
    val verdictAfter =
      if (causeAfter != "None") "Stopped"
      else if (op == "finish_contract0" or op == "finish_contract2") "Contract_Violation"
      else if (op == "finish_primary") "Process"
      else if (op == "finish_cleanup") "Cleanup_Failed"
      else if (op == "finish_refusal") "Refused"
      else if (op == "finish_truncated") "Truncated"
      else if (op == "finish_unverified") "Unverified"
      else if (op == "finish_tool") "Tool_Stop"
      else if (op == "finish_oom") "Out_Of_Memory"
      else if (not(valid)) "Invalid_Result"
      else if (op == "finish_invalid_usage") "Invalid_Usage"
      else "Ok"
    val publishedAfter = s.charged and verdictAfter == "Ok"
    val phaseAfter =
      if (beginOk) "Held"
      else if (dispatchOk) "Running"
      else if (stopOk or permissionOk or invalidOk or sinkOk or overflow) "Stopping"
      else if (finishOk) "Done"
      else s.phase
    val grantAfter = if (beginOk) "Held" else if (finishOk) "Spent" else s.grant_state
    val chargedAfter = s.charged or dispatchOk
    val causeFinal =
      if (finishOk) causeAfter
      else if (stopOk) "Cancelled"
      else if (permissionOk) "Permission_Denied"
      else if (invalidOk) "Protocol"
      else if (sinkOk and sinkCounted) "Sink_Closed"
      else if (overflow or (sinkOk and not(sinkCounted))) "Limit"
      else s.cause
    val acceptedAfter = beginOk or dispatchOk or stopOk or counted or overflow or permissionOk or invalidOk or sinkOk or finishOk
    val eventsAfter = s.events + (if (counted or sinkCounted) 1 else 0)
    val bytesAfter = if (counted) s.bytes + nbytes else s.bytes
    val dispatchesAfter = s.dispatches + (if (dispatchOk) 1 else 0)
    val finishesAfter = s.finishes + (if (finishOk) 1 else 0)
    val observablesSame = phaseAfter == s.phase and grantAfter == s.grant_state and chargedAfter == s.charged and causeFinal == s.cause and eventsAfter == s.events and bytesAfter == s.bytes and dispatchesAfter == s.dispatches and finishesAfter == s.finishes and (if (finishOk) publishedAfter else s.published) == s.published and (if (finishOk) verdictAfter else s.verdict) == s.verdict and (if (finishOk) (op == "finish_cleanup") else s.cleanup_failed) == s.cleanup_failed and (if (finishOk) (publishedAfter and op == "finish_usage") else s.usage) == s.usage and (if (finishOk) (s.charged and (verdictAfter != "Ok" or op == "finish_unknown")) else s.unresolved) == s.unresolved
    s' = {
      phase: phaseAfter,
      grant_state: grantAfter,
      charged: chargedAfter,
      published: if (finishOk) publishedAfter else s.published,
      spent: grantAfter == "Spent",
      usage: if (finishOk) (publishedAfter and op == "finish_usage") else s.usage,
      unresolved: if (finishOk) (s.charged and (verdictAfter != "Ok" or op == "finish_unknown")) else s.unresolved,
      cleanup_failed: if (finishOk) (op == "finish_cleanup") else s.cleanup_failed,
      cause: causeFinal,
      verdict: if (finishOk) verdictAfter else s.verdict,
      accepted: acceptedAfter,
      events: eventsAfter,
      bytes: bytesAfter,
      dispatches: dispatchesAfter,
      finishes: finishesAfter,
      stutter_ok: s.stutter_ok and (s.phase != "Done" or observablesSame),
      op: op, owner: owner, serial: serial, returned: returned, valid: valid, nbytes: nbytes
    }
  }
  action step = {
    nondet op = Set("begin", "dispatch", "stop", "invalid_event", "permission", "sink_closed", "event", "finish", "finish_stopped", "finish_usage", "finish_unknown", "finish_invalid_usage", "finish_cleanup", "finish_refusal", "finish_truncated", "finish_unverified", "finish_tool", "finish_oom", "finish_primary", "finish_contract0", "finish_contract2").oneOf()
    nondet owner = Set(1, 2).oneOf()
    nondet serial = Set(42, 43).oneOf()
    nondet returned = Set(true, false).oneOf()
    nondet valid = Set(true, false).oneOf()
    nondet nbytes = Set(0, 1, 2).oneOf()
    apply(op, owner, serial, returned, valid, nbytes)
  }
  val safe = (not(s.published) or (s.charged and s.spent and s.cause == "None" and s.verdict == "Ok")) and (not(s.usage) or s.published) and s.dispatches <= 1 and s.finishes <= 1 and s.events <= maxEvents and s.bytes <= maxBytes and (s.spent == (s.phase == "Done")) and ((s.grant_state == "Fresh") == (s.phase == "Idle")) and (s.stutter_ok) and (not(s.cleanup_failed) or s.phase == "Done") and (not(s.charged) or s.dispatches == 1) and ((s.finishes == 1) == (s.phase == "Done")) and (s.phase != "Done" or s.verdict != "Ok" or not(s.charged) or s.published)
  action check(c: bool): bool = all { c, s' = s }
  run fresh_run = init.then(check(s.phase == "Idle" and s.grant_state == "Fresh" and s.accepted and not(s.charged)))
  run begin_run = init.then(apply("begin", 1, 42, false, false, 0)).then(check(s.phase == "Held" and s.grant_state == "Held" and s.accepted))
  run begin_stale_serial_run = init.then(apply("begin", 1, 43, false, false, 0)).then(check(s.phase == "Idle" and s.grant_state == "Fresh" and not(s.accepted)))
  run success_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish", 1, 42, true, true, 0)).then(check(s.published and s.spent and s.verdict == "Ok" and s.grant_state == "Spent"))
  run usage_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_usage", 1, 42, true, true, 0)).then(check(s.published and s.usage and not(s.unresolved) and s.verdict == "Ok"))
  run unknown_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_unknown", 1, 42, true, true, 0)).then(check(s.published and s.unresolved and not(s.usage) and s.verdict == "Ok"))
  run stopped_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("stop", 1, 42, false, false, 0)).then(apply("finish", 1, 42, false, true, 0)).then(check(s.spent and not(s.charged) and not(s.published) and s.cause == "Cancelled" and s.verdict == "Stopped"))
  run final_stop_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_stopped", 1, 42, true, true, 0)).then(check(s.spent and s.cause == "Timeout" and s.verdict == "Stopped" and not(s.published)))
  run duplicate_finish_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish", 1, 42, true, true, 0)).then(apply("finish", 1, 42, true, false, 0)).then(apply("stop", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("event", 1, 42, false, false, 1)).then(check(s.phase == "Done" and s.charged and s.published and s.spent and s.cause == "None" and s.dispatches == 1 and s.finishes == 1 and s.stutter_ok and not(s.accepted)))
  run event_limit_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("event", 1, 42, false, false, 1)).then(apply("event", 2, 42, false, false, 1)).then(check(s.events == 1 and s.bytes == 1 and not(s.accepted))).then(apply("event", 1, 42, false, false, 1)).then(check(s.events == 2 and s.bytes == 2 and s.phase == "Running")).then(apply("event", 1, 42, false, false, 1)).then(check(s.events == 2 and s.bytes == 2 and s.phase == "Stopping" and s.cause == "Limit" and s.accepted)).then(apply("finish", 1, 42, true, true, 0)).then(check(s.spent and s.cause == "Limit" and s.verdict == "Stopped" and not(s.published)))
  run event_byte_overflow_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("event", 1, 42, false, false, 2)).then(check(s.events == 1 and s.bytes == 2)).then(apply("event", 1, 42, false, false, 2)).then(check(s.events == 1 and s.bytes == 2 and s.phase == "Stopping" and s.cause == "Limit"))
  run permission_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("permission", 1, 42, false, false, 0)).then(apply("finish", 1, 42, true, true, 0)).then(check(s.cause == "Permission_Denied" and s.spent and s.events == 0 and not(s.published)))
  run permission_after_full_budget_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("event", 1, 42, false, false, 1)).then(apply("event", 1, 42, false, false, 1)).then(apply("permission", 1, 42, false, false, 1)).then(apply("event", 1, 42, false, false, 1)).then(apply("finish", 1, 42, true, true, 0)).then(check(s.cause == "Permission_Denied" and s.spent and s.events == 2 and s.bytes == 2 and not(s.published) and not(s.usage) and s.unresolved))
  run sink_closed_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("sink_closed", 1, 42, false, false, 0)).then(apply("finish", 1, 42, true, true, 0)).then(check(s.cause == "Sink_Closed" and s.spent and s.events == 1 and not(s.published)))
  run invalid_usage_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_invalid_usage", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and not(s.usage) and s.verdict == "Invalid_Usage"))
  run cleanup_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_cleanup", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and not(s.usage) and s.cleanup_failed and s.verdict == "Cleanup_Failed"))
  run terminal_evidence_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_unverified", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Unverified"))
  run refusal_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_refusal", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Refused" and s.cause == "None"))
  run truncated_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_truncated", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Truncated"))
  run tool_stop_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_tool", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Tool_Stop"))
  run oom_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_oom", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Out_Of_Memory"))
  run primary_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_primary", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Process"))
  run contract0_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_contract0", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Contract_Violation"))
  run contract2_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("finish_contract2", 1, 42, true, true, 0)).then(check(s.spent and s.unresolved and not(s.published) and s.verdict == "Contract_Violation"))
  run stale_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 2, 42, false, false, 0)).then(check(s.phase == "Held" and not(s.charged) and not(s.accepted)))
  run stale_serial_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 43, false, false, 0)).then(check(s.phase == "Held" and not(s.charged) and not(s.accepted)))
  run invalid_event_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("invalid_event", 1, 42, false, false, 0)).then(apply("finish", 1, 42, true, true, 0)).then(check(s.spent and s.cause == "Protocol" and not(s.published)))
  run stale_invalid_event_run = init.then(apply("begin", 1, 42, false, false, 0)).then(apply("dispatch", 1, 42, false, false, 0)).then(apply("invalid_event", 2, 42, false, false, 0)).then(check(s.phase == "Running" and s.charged and s.cause == "None" and not(s.spent))).then(apply("finish", 1, 42, true, true, 0)).then(check(s.spent and s.published and s.cause == "None"))
}
