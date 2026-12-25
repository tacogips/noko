// Specialist intake, preparation, launch, finish, cancel, cancel settlement and
// reconciliation over two independent jobs
// (docs/migration/noko-legacy-specialist-compatibility.md and
// docs/migration/noko-specialist-serve.md).
// The state keeps the inputs of the action that produced it, so a replay uses
// inputs alone.
module specialist_lifecycle {
  type Task = {
    present: bool, request: int, status: str, version: int, recovery: bool,
    receipt: bool, receiptVersion: int, receiptEvidence: int,
    owner: str, dispatchState: str, launchPhase: int
  }
  type State = {
    tasks: int -> Task,
    effects: int,
    outcome: str,
    op: str,
    job: int,
    arg: int,
    evidence: int
  }

  pure val JOBS: Set[int] = Set(1, 2)
  pure val RUNNER: str = "specialist-runner"
  pure val LAUNCHED_PHASE: int = 3

  var s: State

  pure def absent: Task = {
    present: false, request: 0, status: "queued", version: 0, recovery: false,
    receipt: false, receiptVersion: 0, receiptEvidence: 0,
    owner: "", dispatchState: "none", launchPhase: 0
  }

  pure def initial: State = {
    tasks: JOBS.mapBy(_ => absent), effects: 0, outcome: "ok",
    op: "init", job: 0, arg: 0, evidence: 0
  }

  pure def began(x: State, name: str, j: int, a: int, e: int): State =
    { ...x, op: name, job: j, arg: a, evidence: e, outcome: "ok" }

  pure def active(t: Task): bool =
    t.status == "queued" or t.status == "running" or t.status == "needs_clarification"

  pure def submitted(x: State, j: int, request: int): State =
    val base = began(x, "submit", j, request, 0)
    val t = x.tasks.get(j)
    if (not(t.present)) { ...base, outcome: "created",
      tasks: x.tasks.set(j, { ...t, present: true, request: request }) }
    else if (t.request == request) { ...base, outcome: "reused" }
    else { ...base, outcome: "conflict" }

  pure def cancelled(x: State, j: int): State =
    val base = began(x, "cancel", j, 0, 0)
    val t = x.tasks.get(j)
    if (not(t.present)) { ...base, outcome: "missing" }
    else if (not(active(t))) { ...base, outcome: "invalid" }
    else { ...base, tasks: x.tasks.set(j, { ...t, status: "cancel_requested", version: t.version + 1 }) }

  // A launch claims an unowned task before it starts it.
  pure def launched(x: State, j: int): State =
    val base = began(x, "launch", j, 0, 0)
    val t = x.tasks.get(j)
    if (not(t.present)) { ...base, outcome: "missing" }
    else if (not(t.status == "queued" and (t.owner == "" or t.owner == RUNNER)
        and (t.dispatchState == "none" or t.dispatchState == "prepared"))) {
      { ...base, outcome: "refused" }
    }
    else { ...base, tasks: x.tasks.set(j, { ...t, status: "running", owner: RUNNER,
      version: t.version + (if (t.owner == "") 2 else 1),
      dispatchState: "running", launchPhase: LAUNCHED_PHASE }) }

  // A reservation that has not started yet.
  pure def preparedState(x: State, j: int): State =
    val base = began(x, "prepare", j, 0, 0)
    val t = x.tasks.get(j)
    if (not(t.present)) { ...base, outcome: "missing" }
    else if (not(t.status == "queued" and t.dispatchState == "none")) { ...base, outcome: "refused" }
    else { ...base, tasks: x.tasks.set(j, { ...t, dispatchState: "prepared" }) }

  // A cancel is settled only while nothing has started.
  pure def settled(x: State, j: int): State =
    val base = began(x, "settle", j, 0, 0)
    val t = x.tasks.get(j)
    val started = t.recovery or (t.dispatchState != "none" and t.dispatchState != "prepared")
    if (not(t.present)) { ...base, outcome: "missing" }
    else if (not(t.status == "cancel_requested" and not(started))) { ...base, outcome: "refused" }
    else { ...base, tasks: x.tasks.set(j, { ...t, status: "cancelled", version: t.version + 1,
      dispatchState: if (t.dispatchState == "prepared") "completed" else t.dispatchState }) }

  pure def finished(x: State, j: int, v: int, succeeded: bool): State =
    val base = began(x, "finish", j, v, if (succeeded) 1 else 0)
    val t = x.tasks.get(j)
    if (not(t.present)) { ...base, outcome: "missing" }
    else if (not(t.status == "running" and t.owner == RUNNER and t.version == v
        and t.dispatchState == "running")) {
      { ...base, outcome: "refused" }
    }
    else { ...base, tasks: x.tasks.set(j, { ...t,
      status: if (succeeded) "completed" else "failed", version: v + 1,
      recovery: not(succeeded),
      dispatchState: if (succeeded) "completed" else "recovery_required" }) }

  pure def reconciled(x: State, j: int, v: int, e: int): State =
    val base = began(x, "reconcile", j, v, e)
    val t = x.tasks.get(j)
    if (t.receipt) {
      { ...base, outcome: if (t.receiptVersion == v and t.receiptEvidence == e) "replayed" else "conflict" }
    }
    else if (not(t.recovery)) { ...base, outcome: "missing" }
    else if (t.version != v) { ...base, outcome: "version" }
    else { ...base, effects: x.effects + 1,
      tasks: x.tasks.set(j, { ...t, status: "failed", version: v + 1, recovery: false,
        receipt: true, receiptVersion: v, receiptEvidence: e }) }

  action init = s' = initial

  action submitRequest(j: int, request: int): bool = s' = submitted(s, j, request)

  action cancelJob(j: int): bool = s' = cancelled(s, j)

  action launchJob(j: int): bool = s' = launched(s, j)

  action prepareJob(j: int): bool = s' = preparedState(s, j)

  action settleJob(j: int): bool = s' = settled(s, j)

  action finishJob(j: int, v: int, succeeded: bool): bool = s' = finished(s, j, v, succeeded)

  // A run that lost its monitor. The launch itself is outside this action.
  action interruptRun(j: int): bool = all {
    s.tasks.get(j).present,
    s.tasks.get(j).status == "queued",
    s' = { ...began(s, "interrupt", j, 0, 0),
      tasks: s.tasks.set(j, { ...s.tasks.get(j), status: "running", version: 2, recovery: true }) }
  }

  action reconcileJob(j: int, v: int, e: int): bool = s' = reconciled(s, j, v, e)

  action step = {
    nondet j = JOBS.oneOf()
    nondet request = 1.to(2).oneOf()
    nondet v = 0.to(3).oneOf()
    nondet succeeded = Set(true, false).oneOf()
    any {
      submitRequest(j, request), cancelJob(j), interruptRun(j), reconcileJob(j, v, request),
      launchJob(j), finishJob(j, v, succeeded), prepareJob(j), settleJob(j)
    }
  }

  val inv = and {
    s.effects == JOBS.filter(j => s.tasks.get(j).receipt).size(),
    JOBS.forall(j => s.tasks.get(j).receipt implies s.tasks.get(j).status != "running"),
    JOBS.forall(j => s.tasks.get(j).recovery implies s.tasks.get(j).present),
    // Settlement is reached only by work that never started.
    JOBS.forall(j => s.tasks.get(j).status == "cancelled" implies and {
      s.tasks.get(j).launchPhase == 0, not(s.tasks.get(j).recovery), not(s.tasks.get(j).receipt)
    })
  }

  run intake_run =
    init.then(submitRequest(1, 1)).then(submitRequest(1, 1)).then(submitRequest(1, 2))
      .then(submitRequest(2, 2))

  run racing_run =
    init.then(submitRequest(1, 1)).then(submitRequest(2, 1)).then(cancelJob(1)).then(cancelJob(1))
      .then(submitRequest(1, 1)).then(cancelJob(2))

  run missing_run =
    init.then(cancelJob(1)).then(reconcileJob(2, 0, 1))

  run replay_run =
    init.then(submitRequest(1, 1)).then(submitRequest(2, 1)).then(interruptRun(1))
      .then(reconcileJob(1, 1, 1)).then(reconcileJob(1, 2, 1)).then(reconcileJob(1, 2, 1))
      .then(reconcileJob(1, 2, 2)).then(cancelJob(1))

  run cancelled_run =
    init.then(submitRequest(1, 1)).then(interruptRun(1)).then(cancelJob(1))
      .then(reconcileJob(1, 2, 1)).then(reconcileJob(1, 3, 1))

  run launch_finish_run =
    init.then(submitRequest(1, 1)).then(submitRequest(2, 1)).then(launchJob(1)).then(launchJob(1))
      .then(finishJob(1, 2, true)).then(finishJob(1, 2, true)).then(launchJob(2))
      .then(finishJob(2, 2, false))

  run cancel_race_run =
    init.then(submitRequest(1, 1)).then(launchJob(1)).then(cancelJob(1))
      .then(finishJob(1, 2, true)).then(finishJob(1, 3, true))

  run settle_run =
    init.then(submitRequest(1, 1)).then(submitRequest(2, 1)).then(prepareJob(1)).then(cancelJob(1))
      .then(settleJob(1)).then(launchJob(1)).then(settleJob(1)).then(launchJob(2)).then(cancelJob(2))
      .then(settleJob(2))
}
