module model {
  // One invocation of standalone node execution. `s` is the observable state.
  // `inp` records every operation and its inputs, so the replay in
  // odin/noderun/replay drives the production decisions from the trace alone.
  type State = {
    phase: str, supported: bool, unchanged: bool, cancelled: bool, spent: bool,
    creates: int, outcome: str, output: bool
  }
  type Input = { op: str, kind: str, grant: bool, cause: str, stale: bool, verified: bool }
  var s: State
  var inp: Input

  pure def mk(name: str): Input = { op: name, kind: "none", grant: false, cause: "none", stale: false, verified: false }
  pure val fresh: State = {
    phase: "init", supported: false, unchanged: true, cancelled: false, spent: false,
    creates: 0, outcome: "none", output: false
  }

  action init: bool = all { s' = fresh, inp' = mk("start") }

  action pick_kind(kind: str): bool = all {
    s.phase == "init",
    s' = { ...s, phase: "selected", supported: (kind == "literal" or kind == "pass" or kind == "fail") },
    inp' = { ...mk("select"), kind: kind }
  }

  action change: bool = all {
    s.phase == "selected",
    s' = { ...s, unchanged: false },
    inp' = mk("change")
  }

  action cancel: bool = all {
    s.phase == "selected",
    s' = { ...s, cancelled: true },
    inp' = mk("cancel")
  }

  action consume(grant: bool): bool = all {
    s.phase == "selected" or s.phase == "refused" or s.phase == "claimed",
    s' = if (s.spent) s
         else if (s.supported and s.unchanged and not(s.cancelled) and not(grant))
           { ...s, phase: "claimed", spent: true, creates: s.creates + 1 }
         else { ...s, phase: "refused", spent: true },
    inp' = { ...mk("consume"), grant: grant }
  }

  action reload(cause: str, stale: bool, verified: bool): bool = all {
    s.phase == "claimed",
    s' = if (stale or cause == "none" or (cause == "succeeded" and not(verified)))
           { ...s, phase: "projected", outcome: "unconfirmed", output: false }
         else { ...s, phase: "projected", output: (cause == "succeeded"),
                outcome: if (cause == "succeeded") "completed" else cause },
    inp' = { ...mk("reload"), cause: cause, stale: stale, verified: verified }
  }

  // A fresh invocation recovers with a new permission. Nothing is resumed.
  action recover: bool = all {
    s.phase == "projected" or s.phase == "refused",
    s' = fresh,
    inp' = mk("recover")
  }

  action step: bool = any {
    nondet kind = Set("literal", "pass", "fail", "agent").oneOf()
    pick_kind(kind),
    change,
    cancel,
    nondet grant = Set(false, true).oneOf()
    consume(grant),
    nondet cause = Set("none", "succeeded", "failed", "cancelled").oneOf()
    nondet stale = Set(false, true).oneOf()
    nondet verified = Set(false, true).oneOf()
    reload(cause, stale, verified),
    recover
  }

  val invariant: bool = and {
    s.creates <= 1,
    (s.creates == 1) implies (s.spent and s.supported and s.unchanged),
    s.output implies (s.outcome == "completed"),
    (s.outcome == "completed") implies s.output
  }

  run success_run = init
    .then(pick_kind("pass")).then(consume(false)).then(consume(false)).then(reload("succeeded", false, true))
  run failed_run = init
    .then(pick_kind("fail")).then(consume(false)).then(reload("failed", false, false))
  run agent_run = init
    .then(pick_kind("agent")).then(consume(false)).then(consume(false))
  run grant_run = init
    .then(pick_kind("literal")).then(consume(true)).then(consume(false))
  run changed_run = init
    .then(pick_kind("literal")).then(change).then(consume(false))
  run cancel_before_run = init
    .then(pick_kind("pass")).then(cancel).then(consume(false))
  run cancelled_terminal_run = init
    .then(pick_kind("pass")).then(consume(false)).then(reload("cancelled", false, false))
  run stale_receipt_run = init
    .then(pick_kind("literal")).then(consume(false)).then(reload("succeeded", true, true))
  run unverified_run = init
    .then(pick_kind("literal")).then(consume(false)).then(reload("succeeded", false, false))
  run recovery_run = init
    .then(pick_kind("literal")).then(change).then(consume(false)).then(recover)
    .then(pick_kind("literal")).then(consume(false)).then(reload("succeeded", false, true))
}
