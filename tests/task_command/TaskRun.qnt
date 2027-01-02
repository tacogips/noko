// RunCustody.qnt models the host tickets and authenticated report separately.
// One task under run: preflight refusal, atomic admission, duplicate start,
// lease renewal, expiry and loss, settlement refusals and outcomes, pending
// cancellation, abort, recovery of a fenced owner and a full rerun.
// SQLite is not modelled. run_replay runs the same inputs through Odin.
module TaskRun {
  type World = { state: str, version: int, expected: int, fence: int, preflight: bool, fenceOk: bool, secretOk: bool, live: bool, status: str, prior: bool, authorized: bool, cancel: bool, unexpired: bool, reserved: bool, reconciled: bool, superseded: int, orphan: bool, exit: int, writes: int, reason: str, selector: bool, stopped: bool, staged: bool, inputCount: int, matchedCount: int, selected: str, publications: int, closes: int }
  type Input = { op: str }

  var w: World
  var inp: Input

  pure val start: World = { state: "ready", version: 1, expected: 1, fence: 0, preflight: true, fenceOk: true, secretOk: true, live: false, status: "none", prior: false, authorized: false, cancel: false, unexpired: true, reserved: false, reconciled: true, superseded: 0, orphan: false, exit: -1, writes: 0, reason: "None", selector: false, stopped: false, staged: false, inputCount: 0, matchedCount: 0, selected: "none", publications: 0, closes: 0 }

  pure def rerunReady(o: World): bool = and { o.state == "scheduled", o.reconciled, o.superseded == o.fence, o.authorized }

  pure def admitReason(o: World): str =
    if (not(o.preflight) or o.state != "ready" and o.state != "scheduled") "Not_Runnable"
    else if (o.version != o.expected) "Version_Conflict"
    else if (o.live) "Attempt_Busy"
    else if (o.reserved) "Reservation_Pending"
    else if (o.cancel) "Cancellation_Pending"
    else if (o.prior and not(rerunReady(o))) "Rerun_Required"
    else "None"

  pure def admitWorld(o: World): World = {
    val reason = admitReason(o)
    if (reason != "None") { ...o, reason: reason }
    else { ...o, state: "running", version: o.version + 1, expected: o.version + 1, fence: o.fence + 1, live: true, fenceOk: true, secretOk: true, unexpired: true, status: "running", prior: true, authorized: false, reconciled: false, orphan: false, exit: -1, writes: o.writes + 1, reason: reason, stopped: false, staged: false, closes: 0 }
  }

  pure def owned(o: World): bool = and { o.live, o.fenceOk, o.secretOk }

  pure def stopOf(o: World): str =
    if (not(owned(o))) "Lease_Lost"
    else if (o.cancel) "Cancellation_Pending"
    else if (not(o.unexpired)) "Lease_Lost"
    else if (o.stopped) "Interrupted"
    else "None"

  pure def settledState(status: str): str =
    if (status == "completed") "needsDecision" else if (status == "suspended") "waiting" else "failed"

  pure def exitOf(status: str): int =
    if (status == "completed") 0 else if (status == "suspended") 5 else if (status == "looping") 3 else 1

  // Every close reconciles the attempt at the advanced fence.
  pure def closed(o: World, state: str): World =
    { ...o, state: state, version: o.version + 1, expected: o.version + 1, fence: o.fence + 1, live: false, reconciled: true, superseded: o.fence + 1, writes: o.writes + 1, reason: "None", closes: o.closes + 1 }

  pure def settleWorld(o: World): World =
    if (o.state != "running") { ...o, reason: "Lease_Lost" }
    else if (stopOf(o) != "None") { ...o, reason: stopOf(o) }
    else if (o.status == "running") { ...o, reason: "Not_Terminal" }
    else { ...closed(o, settledState(o.status)), exit: exitOf(o.status) }

  pure def cancelWorld(o: World): World =
    if (not(o.state == "running" and owned(o))) { ...o, reason: "Lease_Lost" }
    else if (not(o.cancel)) { ...o, reason: "Not_Terminal" }
    else { ...closed(o, "cancelled"), cancel: false, exit: 1 }

  pure def abortWorld(o: World): World =
    if (not(o.state == "running" and owned(o))) { ...o, reason: "Lease_Lost" }
    else if (o.cancel) { ...o, reason: "Cancellation_Pending" }
    else { ...closed(o, "needsDecision"), exit: 1 }

  // An external reconcile fences an expired owner and leaves the task running.
  pure def orphanWorld(o: World): World =
    if (and { o.state == "running", o.live, not(o.unexpired), not(o.cancel) })
      { ...o, live: false, orphan: true, version: o.version + 1, expected: o.version + 1, fence: o.fence + 1, superseded: o.fence + 1, writes: o.writes + 1, reason: "None" }
    else { ...o, reason: "None" }

  pure def recoverable(o: World): bool = and { o.state == "running", o.orphan, not(o.live), o.superseded == o.fence }

  pure def rerunWorld(o: World): World =
    if ((o.state == "needsDecision" or recoverable(o)) and not(o.cancel))
      { ...o, state: "scheduled", version: o.version + 1, expected: o.version + 1, authorized: true, reconciled: true, orphan: false, reason: "None" }
    else { ...o, reason: "None" }

  pure def publishWorld(o: World, committed: bool): World =
    if (committed and o.staged and o.state == "running" and stopOf(o) == "None")
      { ...o, staged: false, inputCount: 4, matchedCount: 3, selected: "3,4", publications: o.publications + 1, reason: "None" }
    else { ...o, staged: false, reason: "None" }

  pure def runStep(o: World, i: Input): World =
    if (i.op == "unregistered" or i.op == "badCallee") { ...o, preflight: false, reason: "None" }
    else if (i.op == "validSelect" or i.op == "invalidConfig" or i.op == "shadowSelect")
      if (o.writes == 0) { ...o, selector: i.op == "validSelect", preflight: i.op == "validSelect", reason: "None" }
      else { ...o, reason: "None" }
    else if (i.op == "select" or i.op == "badShape")
      { ...o, staged: i.op == "select" and o.selector and o.state == "running" and stopOf(o) == "None", reason: "None" }
    else if (i.op == "interrupt") { ...o, stopped: true, reason: "None" }
    else if (i.op == "publish" or i.op == "recordRefused") publishWorld(o, i.op == "publish")
    else if (i.op == "admit") admitWorld(o)
    else if (i.op == "renew") { ...o, reason: stopOf(o) }
    else if (i.op == "loseLease") { ...o, live: false, reason: "None" }
    else if (i.op == "expire") { ...o, unexpired: false, reason: "None" }
    else if (i.op == "wrongFence") { ...o, fenceOk: false, reason: "None" }
    else if (i.op == "wrongSecret") { ...o, secretOk: false, reason: "None" }
    else if (i.op == "cancel") { ...o, cancel: true, reason: "None" }
    else if (i.op == "reserve") { ...o, reserved: true, reason: "None" }
    else if (i.op == "unreconciled") { ...o, reconciled: false, reason: "None" }
    else if (i.op == "stalePrior") { ...o, superseded: o.superseded - 1, reason: "None" }
    else if (i.op == "complete") { ...o, status: "completed", reason: "None" }
    else if (i.op == "suspend") { ...o, status: "suspended", reason: "None" }
    else if (i.op == "diverge") { ...o, status: "looping", reason: "None" }
    else if (i.op == "settle") settleWorld(o)
    else if (i.op == "cancelSettle") cancelWorld(o)
    else if (i.op == "abort") abortWorld(o)
    else if (i.op == "orphan") orphanWorld(o)
    else if (i.op == "rerun") rerunWorld(o)
    else { ...o, reason: "None" }

  action init = all { w' = start, inp' = { op: "init" } }

  action perform(name: str): bool = all { w' = runStep(w, { op: name }), inp' = { op: name } }

  action step = {
    nondet verb = Set("validSelect", "invalidConfig", "shadowSelect", "select", "badShape", "interrupt", "publish", "recordRefused", "unregistered", "badCallee", "admit", "renew", "loseLease", "expire", "wrongFence", "wrongSecret", "cancel", "reserve", "unreconciled", "stalePrior", "complete", "suspend", "diverge", "settle", "cancelSettle", "abort", "orphan", "rerun").oneOf()
    perform(verb)
  }

  val safe = and {
    w.live implies w.state == "running",
    w.writes > 0 implies w.preflight or w.state != "ready",
    w.publications > 0 implies and { w.inputCount == 4, w.matchedCount == 3, w.selected == "3,4" },
    w.closes <= 1,
  }

  run unregistered_run = init.then(perform("unregistered")).then(perform("admit"))
  run callee_run = init.then(perform("badCallee")).then(perform("admit"))
  run duplicate_run = init.then(perform("admit")).then(perform("admit")).then(perform("renew"))
  run lost_run = init.then(perform("admit")).then(perform("complete")).then(perform("loseLease")).then(perform("renew")).then(perform("settle"))
  run premature_run = init.then(perform("admit")).then(perform("settle"))
  run fence_run = init.then(perform("admit")).then(perform("complete")).then(perform("wrongFence")).then(perform("settle"))
  run secret_run = init.then(perform("admit")).then(perform("complete")).then(perform("wrongSecret")).then(perform("settle"))
  run complete_run = init.then(perform("admit")).then(perform("renew")).then(perform("complete")).then(perform("settle")).then(perform("settle"))
  run suspend_run = init.then(perform("admit")).then(perform("suspend")).then(perform("settle"))
  run diverge_run = init.then(perform("admit")).then(perform("diverge")).then(perform("settle"))
  run full_rerun_run = init.then(perform("admit")).then(perform("complete")).then(perform("settle")).then(perform("admit")).then(perform("rerun")).then(perform("admit"))
  run reserved_run = init.then(perform("reserve")).then(perform("admit"))
  run pending_run = init.then(perform("cancel")).then(perform("admit"))
  run cancelled_run = init.then(perform("admit")).then(perform("cancel")).then(perform("renew")).then(perform("abort")).then(perform("cancelSettle")).then(perform("admit"))
  run stranger_run = init.then(perform("admit")).then(perform("cancel")).then(perform("wrongSecret")).then(perform("cancelSettle"))
  run abort_run = init.then(perform("admit")).then(perform("abort")).then(perform("admit")).then(perform("rerun")).then(perform("admit"))
  run expired_run = init.then(perform("admit")).then(perform("complete")).then(perform("expire")).then(perform("renew")).then(perform("settle")).then(perform("abort"))
  run orphan_run = init.then(perform("admit")).then(perform("expire")).then(perform("orphan")).then(perform("admit")).then(perform("rerun")).then(perform("admit"))
  run unreconciled_run = init.then(perform("admit")).then(perform("abort")).then(perform("rerun")).then(perform("unreconciled")).then(perform("admit"))
  run superseded_run = init.then(perform("admit")).then(perform("abort")).then(perform("rerun")).then(perform("stalePrior")).then(perform("admit"))
  run invalid_config_run = init.then(perform("invalidConfig")).then(perform("admit")).expect(not(w.preflight) and w.writes == 0)
  run shadow_selector_run = init.then(perform("shadowSelect")).then(perform("admit"))
  run selector_run = init.then(perform("validSelect")).then(perform("admit")).then(perform("select")).then(perform("publish")).expect(w.publications == 1 and w.selected == "3,4" and w.version == 2 and w.fence == 1).then(perform("complete")).then(perform("settle")).then(perform("settle")).expect(w.closes == 1 and w.publications == 1)
  run selector_loss_run = init.then(perform("validSelect")).then(perform("admit")).then(perform("select")).then(perform("loseLease")).then(perform("publish")).expect(not(w.staged) and w.publications == 0 and w.selected == "none")
  run selector_cancel_run = init.then(perform("validSelect")).then(perform("admit")).then(perform("select")).then(perform("cancel")).then(perform("publish")).expect(not(w.staged) and w.publications == 0 and w.selected == "none")
  run selector_stop_run = init.then(perform("validSelect")).then(perform("admit")).then(perform("select")).then(perform("interrupt")).then(perform("publish")).expect(not(w.staged) and w.publications == 0 and w.selected == "none")
  run selector_refused_run = init.then(perform("validSelect")).then(perform("admit")).then(perform("select")).then(perform("recordRefused")).expect(not(w.staged) and w.publications == 0 and w.selected == "none")
  run selector_shape_run = init.then(perform("validSelect")).then(perform("admit")).then(perform("badShape")).then(perform("publish")).expect(not(w.staged) and w.publications == 0 and w.selected == "none")
}
