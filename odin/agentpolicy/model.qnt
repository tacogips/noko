// Partial independent lifecycle model. Admission, control sampling, usage and
// the worker are outside this model; production replay is still required.
module model {
  type State = { phase: str, charged: bool, published: bool, spent: bool, stopped: bool, op: str, owner: bool, returned: bool, valid: bool }
  var s: State
  action init = s' = { phase: "Held", charged: false, published: false, spent: false, stopped: false, op: "init", owner: true, returned: false, valid: false }
  action apply(op: str, owner: bool, returned: bool, valid: bool): bool = {
    val dispatch = owner and op == "dispatch" and s.phase == "Held"
    val stop = owner and op == "stop" and (s.phase == "Held" or s.phase == "Running")
    val finish = owner and (op == "finish" or op == "finish_stopped") and (s.phase == "Running" or s.phase == "Stopping") and (not(s.charged) or returned)
    val finalStop = finish and op == "finish_stopped"
    s' = {
      phase: if (dispatch) "Running" else if (stop) "Stopping" else if (finish) "Done" else s.phase,
      charged: s.charged or dispatch,
      published: s.published or (finish and s.charged and not(s.stopped) and not(finalStop) and valid),
      spent: s.spent or finish,
      stopped: s.stopped or stop or finalStop,
      op: op, owner: owner, returned: returned, valid: valid
    }
  }
  action step = {
    nondet op = Set("dispatch", "stop", "finish", "finish_stopped").oneOf()
    nondet owner = Set(true, false).oneOf()
    nondet returned = Set(true, false).oneOf()
    nondet valid = Set(true, false).oneOf()
    apply(op, owner, returned, valid)
  }
  val safe = (not(s.published) or (s.charged and s.spent and not(s.stopped))) and (not(s.spent) or s.phase == "Done")
  action check(c: bool): bool = all { c, s' = s }
  run success_run = init.then(apply("dispatch", true, false, false)).then(apply("finish", true, true, true)).then(check(s.published and s.spent))
  run stopped_run = init.then(apply("stop", true, false, false)).then(apply("finish", true, false, true)).then(check(s.spent and not(s.charged) and not(s.published)))
  run final_stop_run = init.then(apply("dispatch", true, false, false)).then(apply("finish_stopped", true, true, true)).then(check(s.spent and s.stopped and not(s.published)))
  run stale_run = init.then(apply("dispatch", false, false, false)).then(check(s.phase == "Held" and not(s.charged)))
}
