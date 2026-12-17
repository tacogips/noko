// Partial independent lifecycle model. Admission, control sampling, usage and
// the worker are outside this model; production replay is still required.
module model {
  type State = { phase: str, charged: bool, published: bool, spent: bool, stopped: bool, usage: bool, unresolved: bool, events: int, bytes: int, op: str, owner: bool, returned: bool, valid: bool }
  var s: State
  action init = s' = { phase: "Held", charged: false, published: false, spent: false, stopped: false, usage: false, unresolved: false, events: 0, bytes: 0, op: "init", owner: true, returned: false, valid: false }
  action apply(op: str, owner: bool, returned: bool, valid: bool): bool = {
    val dispatch = owner and op == "dispatch" and s.phase == "Held"
    val stop = owner and ((op == "stop" and (s.phase == "Held" or s.phase == "Running")) or ((op == "invalid_event" or op == "permission" or op == "sink_closed") and s.phase == "Running"))
    val event = owner and op == "event" and s.phase == "Running"
    val sinkEvent = owner and op == "sink_closed" and s.phase == "Running"
    val overflow = event and s.bytes + 1048576 > 1048576
    val finish = owner and (op == "finish" or op == "finish_stopped" or op == "finish_usage" or op == "finish_unknown" or op == "finish_invalid_usage" or op == "finish_cleanup" or op == "finish_refusal" or op == "finish_truncated" or op == "finish_unverified" or op == "finish_tool") and (s.phase == "Running" or s.phase == "Stopping") and (not(s.charged) or returned)
    val finalStop = finish and op == "finish_stopped"
    val success = valid and op != "finish_invalid_usage" and op != "finish_cleanup" and op != "finish_refusal" and op != "finish_truncated" and op != "finish_unverified" and op != "finish_tool"
    s' = {
      phase: if (dispatch) "Running" else if (stop or overflow) "Stopping" else if (finish) "Done" else s.phase,
      charged: s.charged or dispatch,
      published: s.published or (finish and s.charged and not(s.stopped) and not(finalStop) and success),
      spent: s.spent or finish,
      stopped: s.stopped or stop or overflow or finalStop,
      usage: s.usage or (finish and s.charged and not(s.stopped) and not(finalStop) and success and op == "finish_usage"),
      unresolved: s.unresolved or (finish and s.charged and (s.stopped or finalStop or not(success) or op == "finish_unknown")),
      events: if ((event and not(overflow)) or sinkEvent) s.events + 1 else s.events,
      bytes: if (event and not(overflow)) s.bytes + 1048576 else s.bytes,
      op: op, owner: owner, returned: returned, valid: valid
    }
  }
  action step = {
    nondet op = Set("dispatch", "stop", "invalid_event", "permission", "sink_closed", "event", "finish", "finish_stopped", "finish_usage", "finish_unknown", "finish_invalid_usage", "finish_cleanup", "finish_refusal", "finish_truncated", "finish_unverified", "finish_tool").oneOf()
    nondet owner = Set(true, false).oneOf()
    nondet returned = Set(true, false).oneOf()
    nondet valid = Set(true, false).oneOf()
    apply(op, owner, returned, valid)
  }
  val safe = (not(s.published) or (s.charged and s.spent and not(s.stopped))) and (not(s.spent) or s.phase == "Done") and (not(s.usage) or s.published)
  action check(c: bool): bool = all { c, s' = s }
  run success_run = init.then(apply("dispatch", true, false, false)).then(apply("finish", true, true, true)).then(check(s.published and s.spent))
  run usage_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_usage", true, true, true)).then(check(s.published and s.usage and not(s.unresolved)))
  run unknown_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_unknown", true, true, true)).then(check(s.published and s.unresolved and not(s.usage)))
  run stopped_run = init.then(apply("stop", true, false, false)).then(apply("finish", true, false, true)).then(check(s.spent and not(s.charged) and not(s.published)))
  run final_stop_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_stopped", true, true, true)).then(check(s.spent and s.stopped and not(s.published)))
  run duplicate_finish_run = init.then(apply("dispatch", true, false, false)).then(apply("finish", true, true, true)).then(apply("finish", true, true, false)).then(apply("stop", true, false, false)).then(apply("dispatch", true, false, false)).then(check(s.phase == "Done" and s.charged and s.published and s.spent and not(s.stopped)))
  run event_limit_run = init.then(apply("dispatch", true, false, false)).then(apply("event", true, false, false)).then(apply("event", false, false, false)).then(check(s.events == 1 and s.bytes == 1048576 and not(s.stopped))).then(apply("event", true, false, false)).then(check(s.events == 1 and s.bytes == 1048576 and s.stopped))
  run permission_run = init.then(apply("dispatch", true, false, false)).then(apply("permission", true, false, false)).then(apply("finish", true, true, true)).then(check(s.stopped and s.spent and s.events == 0 and not(s.published)))
  run permission_after_full_budget_run = init.then(apply("dispatch", true, false, false)).then(apply("event", true, false, false)).then(apply("permission", true, false, false)).then(apply("event", true, false, false)).then(apply("finish", true, true, true)).then(check(s.stopped and s.spent and s.events == 1 and s.bytes == 1048576 and not(s.published) and not(s.usage) and s.unresolved))
  run sink_closed_run = init.then(apply("dispatch", true, false, false)).then(apply("sink_closed", true, false, false)).then(apply("finish", true, true, true)).then(check(s.stopped and s.spent and s.events == 1 and not(s.published)))
  run invalid_usage_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_invalid_usage", true, true, true)).then(check(s.spent and s.unresolved and not(s.published) and not(s.usage)))
  run cleanup_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_cleanup", true, true, true)).then(check(s.spent and s.unresolved and not(s.published) and not(s.usage)))
  run terminal_evidence_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_unverified", true, true, true)).then(check(s.spent and s.unresolved and not(s.published)))
  run refusal_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_refusal", true, true, true)).then(check(s.spent and s.unresolved and not(s.published)))
  run truncated_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_truncated", true, true, true)).then(check(s.spent and s.unresolved and not(s.published)))
  run tool_stop_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_tool", true, true, true)).then(check(s.spent and s.unresolved and not(s.published)))
  run stale_run = init.then(apply("dispatch", false, false, false)).then(check(s.phase == "Held" and not(s.charged)))
  run invalid_event_run = init.then(apply("dispatch", true, false, false)).then(apply("invalid_event", true, false, false)).then(apply("finish", true, true, true)).then(check(s.spent and s.stopped and not(s.published)))
  run stale_invalid_event_run = init.then(apply("dispatch", true, false, false)).then(apply("invalid_event", false, false, false)).then(check(s.phase == "Running" and s.charged and not(s.stopped) and not(s.spent))).then(apply("finish", true, true, true)).then(check(s.spent and s.published and not(s.stopped)))
}
