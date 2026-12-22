module profile_history {
  // Workflow CLI reads over stores that sealed a Claude profile. Independent of
  // production code. A fixture is one synthetic store.
  // 1 completed pre-plan run with the earlier model, 2 the same with a stray
  // pin, 3 live, 4 receipt missing, 5 receipt damaged, 6 history damaged,
  // 7 owner lock missing, 8 completed plan run with the earlier model,
  // 9 completed current run.
  type State = { outcome: str, writes: int, launches: int }
  type Inp = { op: str, fx: int }
  var s: State
  var inp: Inp

  pure val fixtures = Set(1, 2, 3, 4, 5, 6, 7, 8, 9)

  // Only status and resume see a completed intact earlier run.
  pure def visible(op: str, fx: int): bool =
    fx == 9 or (Set("status", "resume").contains(op) and Set(1, 2).contains(fx))

  pure def answer(op: str, fx: int): State =
    { outcome: if (visible(op, fx)) "view" else "refused", writes: 0, launches: 0 }

  action init = all {
    s' = { outcome: "blank", writes: 0, launches: 0 },
    inp' = { op: "init", fx: 0 }
  }

  action observe(op: str, fx: int): bool = all {
    s' = answer(op, fx),
    inp' = { op: op, fx: fx }
  }

  // Cancel is replayed only where the lock exists and the run is not repairable.
  action step = {
    nondet fx = oneOf(fixtures)
    nondet op = oneOf(if (Set(1, 3, 9).contains(fx)) Set("status", "resume", "cancel") else Set("status", "resume"))
    observe(op, fx)
  }

  def safe = and {
    s.writes == 0,
    s.launches == 0,
    s.outcome != "view" or inp.fx == 9 or (inp.op != "cancel" and inp.fx <= 2)
  }

  run read_run = init.then(observe("status", 1)).then(observe("resume", 1))
    .then(observe("status", 2)).then(observe("resume", 2)).expect(s.outcome == "view" and safe)
  run control_run = init.then(observe("cancel", 1)).expect(s.outcome == "refused" and safe)
  run live_run = init.then(observe("status", 3)).then(observe("resume", 3))
    .then(observe("cancel", 3)).expect(s.outcome == "refused" and safe)
  run receipt_run = init.then(observe("status", 4)).then(observe("resume", 4))
    .then(observe("resume", 5)).expect(s.outcome == "refused" and safe)
  run history_run = init.then(observe("status", 6)).then(observe("resume", 6))
    .expect(s.outcome == "refused" and safe)
  run lock_run = init.then(observe("status", 7)).then(observe("resume", 7))
    .expect(s.outcome == "refused" and safe)
  run plan_run = init.then(observe("status", 8)).then(observe("resume", 8))
    .expect(s.outcome == "refused" and safe)
  run current_run = init.then(observe("status", 9)).then(observe("resume", 9))
    .then(observe("cancel", 9)).expect(s.outcome == "view" and safe)
}
