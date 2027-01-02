module model {
  // Storage inspection with reclaim gating, and setup mode decisions. Each step
  // is one complete command. `inp` carries the observations the host would make
  // and `s` is the expected decision, stated independently of production.
  // A capacity of -1 is a failed measurement. A budget of 0 is absent.
  type S = {
    status: str, decision: str, pruned: bool, exit: int,
    setupAction: str, opened: bool, asJson: bool
  }
  type Inp = {
    op: str, engine: str, reclaim: bool, cliKeep: int, policyKeep: int, probe: str,
    minMib: int, engineMib: int, workMib: int, afterMib: int, pruneOk: bool,
    dry: bool, print: bool, yes: bool, opener: bool, json: bool
  }
  var s: S
  var inp: Inp

  pure val quiet: S = {
    status: "", decision: "", pruned: false, exit: 0, setupAction: "", opened: false, asJson: false
  }

  pure val blank: Inp = {
    op: "start", engine: "none", reclaim: false, cliKeep: 0, policyKeep: 0, probe: "supported",
    minMib: 0, engineMib: 100, workMib: 100, afterMib: 100, pruneOk: true,
    dry: false, print: false, yes: false, opener: false, json: false
  }

  pure def observe(mib: int, minimum: int): str =
    if (mib < 0) "unknown" else if (minimum > 0 and mib < minimum) "low" else "ok"

  pure def worst(a: str, b: str): str =
    if (a == "low" or b == "low") "low"
    else if (a == "unknown" or b == "unknown") "unknown"
    else "ok"

  pure def before(i: Inp): str =
    if (i.engine == "admitted") worst(observe(i.engineMib, i.minMib), observe(i.workMib, i.minMib))
    else if (i.engine == "unreachable") worst("unknown", observe(i.workMib, i.minMib))
    else observe(i.workMib, i.minMib)

  pure def decisionOf(i: Inp): str =
    if (not(i.reclaim)) "skip_read_only"
    else if (i.engine != "admitted") "unavailable"
    else if (i.cliKeep == 0 and i.policyKeep == 0) "skip_no_budget"
    else if (i.probe != "supported") "unsupported"
    else "prune"

  pure def storageResult(i: Inp): S = {
    val d = decisionOf(i)
    val st = if (d == "prune") worst(observe(i.afterMib, i.minMib), observe(i.workMib, i.minMib)) else before(i)
    val done = d == "prune" and i.pruneOk
    { ...quiet, status: st, decision: d, pruned: d == "prune",
      exit: if (st == "low") 3 else if (i.reclaim and not(done)) 1 else 0 }
  }

  pure def setupResult(i: Inp): S = {
    val count = (if (i.dry) 1 else 0) + (if (i.print) 1 else 0) + (if (i.yes) 1 else 0) + (if (i.opener) 1 else 0)
    val chosen =
      if (count > 1) "conflict"
      else if (i.yes) "refuse"
      else if (i.opener) "launch"
      else if (i.print) "print_script"
      else "render_plan"
    { ...quiet, setupAction: chosen, opened: chosen == "launch",
      asJson: chosen == "render_plan" and i.json,
      exit: if (chosen == "conflict") 2 else if (chosen == "refuse") 1 else 0 }
  }

  action init: bool = all {
    s' = quiet,
    inp' = blank
  }

  action storageCommand(i: Inp): bool = all {
    s' = storageResult(i),
    inp' = i
  }

  action setupCommand(i: Inp): bool = all {
    s' = setupResult(i),
    inp' = i
  }

  pure val store: Inp = { ...blank, op: "storage", engine: "admitted", minMib: 10 }
  pure val reclaiming: Inp = { ...store, reclaim: true, policyKeep: 64 }
  pure val plan: Inp = { ...blank, op: "setup" }

  action step: bool = {
    nondet engine = Set("none", "apple", "unreachable", "admitted").oneOf()
    nondet reclaim = Set(false, true).oneOf()
    nondet cliKeep = Set(0, 5).oneOf()
    nondet policyKeep = Set(0, 7).oneOf()
    nondet probe = Set("supported", "unsupported").oneOf()
    nondet minMib = Set(0, 10).oneOf()
    nondet engineMib = Set(-1, 1, 100).oneOf()
    nondet workMib = Set(-1, 1, 100).oneOf()
    nondet afterMib = Set(-1, 1, 100).oneOf()
    nondet pruneOk = Set(false, true).oneOf()
    nondet dry = Set(false, true).oneOf()
    nondet print = Set(false, true).oneOf()
    nondet yes = Set(false, true).oneOf()
    nondet opener = Set(false, true).oneOf()
    nondet json = Set(false, true).oneOf()
    any {
      storageCommand({ ...blank, op: "storage", engine: engine, reclaim: reclaim, cliKeep: cliKeep,
        policyKeep: policyKeep, probe: probe, minMib: minMib, engineMib: engineMib,
        workMib: workMib, afterMib: afterMib, pruneOk: pruneOk }),
      setupCommand({ ...plan, dry: dry, print: print, yes: yes, opener: opener, json: json })
    }
  }

  val safe: bool = and {
    s.pruned implies (inp.reclaim and inp.engine == "admitted" and inp.probe == "supported"),
    s.status == "low" implies s.exit == 3,
    (inp.op == "storage" and inp.reclaim and not(s.pruned and inp.pruneOk)) implies s.exit != 0,
    s.opened implies (inp.opener and not(inp.yes) and not(inp.dry) and not(inp.print)),
    (inp.op == "setup" and inp.yes) implies s.exit != 0
  }

  run storage_ok_run = init.then(storageCommand({ ...store, cliKeep: 5 }))
  run storage_low_run = init.then(storageCommand({ ...store, workMib: 1 }))
  run storage_unknown_run = init.then(storageCommand({ ...store, engineMib: -1 }))
  run unreachable_run = init.then(storageCommand({ ...reclaiming, engine: "unreachable" }))
  run no_runtime_run = init.then(storageCommand({ ...store, engine: "none" }))
    .then(storageCommand({ ...reclaiming, engine: "none" }))
  run apple_run = init.then(storageCommand({ ...store, engine: "apple" }))
    .then(storageCommand({ ...reclaiming, engine: "apple" }))
  run no_budget_run = init.then(storageCommand({ ...reclaiming, policyKeep: 0 }))
  run unsupported_run = init.then(storageCommand({ ...reclaiming, probe: "unsupported" }))
  run recovery_run = init.then(storageCommand({ ...reclaiming, engineMib: 1, afterMib: 100 }))
  run still_low_run = init.then(storageCommand({ ...reclaiming, engineMib: 1, afterMib: 1 }))
    .then(storageCommand({ ...reclaiming, pruneOk: false }))
  run setup_default_run = init.then(setupCommand({ ...plan, json: true }))
  run setup_dry_run = init.then(setupCommand({ ...plan, dry: true }))
  run setup_print_run = init.then(setupCommand({ ...plan, print: true, json: true }))
  run setup_yes_run = init.then(setupCommand({ ...plan, yes: true }))
  run setup_open_run = init.then(setupCommand({ ...plan, opener: true }))
  run setup_conflict_run = init.then(setupCommand({ ...plan, yes: true, opener: true }))
}
