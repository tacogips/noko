// Delegated leases over two topics. Tasks 0 and 1 share a topic and task 2 has
// its own. Names 0 and 1 are scoped by topic. Every operation and input is
// recorded in `inp` so a replay can drive the production decision.
module delegation {
  type Task = { phase: str, epoch: int, attempt: int, deadline: int, name: int, policy: int }
  type Input = { op: str, task: int, name: int, bad: int, stop: bool, step: int }

  var now: int
  var tasks: List[Task]
  var nextAttempt: int
  var policyRev: int
  var active: bool
  var executions: int
  var committed: int
  var status: str
  var inp: Input

  pure val TTL = 10
  pure val EMPTY = { phase: "none", epoch: 0, attempt: 0, deadline: 0, name: 0, policy: 0 }

  pure def topicOf(t: int): int = if (t == 2) 1 else 0

  def live(x: Task): bool = x.phase == "active" and now < x.deadline

  def busy(t: int, n: int): bool =
    0.to(2).exists(o => o != t and topicOf(o) == topicOf(t) and tasks[o].phase != "none"
      and tasks[o].name == n and live(tasks[o]))

  def high(t: int, n: int): int =
    0.to(2).filter(o => topicOf(o) == topicOf(t) and tasks[o].phase != "none" and tasks[o].name == n)
      .fold(0, (acc, o) => if (tasks[o].epoch > acc) tasks[o].epoch else acc)

  def newLease(i: Input): bool =
    Set("delegate", "resume", "retry").contains(i.op) or (i.op == "answer" and not(i.stop))

  def decide(i: Input): str = {
    val x = tasks[i.task]
    val managed = x.phase != "none"
    val revoking = i.op == "release" or i.op == "cancel" or (i.op == "answer" and i.stop)
    val working = Set("renew", "run", "handover", "release").contains(i.op)
    val bound = Set("renew", "run", "handover", "retry", "accept", "reject").contains(i.op)
    val named = if (managed) x.name else i.name
    if (not(active) and not(revoking)) "Inactive_Policy"
    else if (not(managed) and i.op != "delegate") "Illegal_Transition"
    else if (managed and i.op == "delegate") "Illegal_Transition"
    else if (managed and i.bad == 4) "Not_Authorized"
    else if (managed and i.bad == 1) "Scope_Mismatch"
    else if (managed and i.bad == 2) "Stale_Lease"
    else if (managed and i.bad == 3) "Stale_Lease"
    else if (managed and bound and x.policy != policyRev) "Stale_Policy"
    else if (working and x.phase != "active") "Illegal_Transition"
    else if (working and not(live(x))) "Lease_Expired"
    else if (i.op == "resume" and not(x.phase == "interrupted" or (x.phase == "active" and not(live(x))))) "Not_Interrupted"
    else if (newLease(i) and busy(i.task, named)) "Name_Busy"
    else if (i.op == "renew" and now + TTL <= x.deadline) "Invalid"
    else if (i.op == "retry" and x.phase != "returned") "Illegal_Transition"
    else if (i.op == "answer" and x.phase != "suspended") "Illegal_Transition"
    else if (i.op == "cancel" and not(Set("active", "pending", "suspended", "interrupted").contains(x.phase))) "Illegal_Transition"
    else if (Set("accept", "reject").contains(i.op) and x.phase != "pending") "Illegal_Transition"
    else "None"
  }

  def after(i: Input): Task = {
    val x = tasks[i.task]
    val n = if (x.phase == "none") i.name else x.name
    if (newLease(i))
      { phase: "active", epoch: high(i.task, n) + 1, attempt: nextAttempt, deadline: now + TTL, name: n, policy: policyRev }
    else if (i.op == "renew") x.with("deadline", now + TTL)
    else if (i.op == "run") x.with("phase", "pending").with("deadline", 0)
    else if (i.op == "handover") x.with("phase", "suspended").with("deadline", 0)
    else if (i.op == "release") x.with("phase", "interrupted").with("deadline", 0)
    else if (i.op == "cancel" or i.op == "answer") x.with("phase", "cancelled").with("deadline", 0)
    else if (i.op == "accept") x.with("phase", "accepted")
    else x.with("phase", "returned")
  }

  action init = all {
    now' = 100,
    tasks' = [EMPTY, EMPTY, EMPTY],
    nextAttempt' = 1,
    policyRev' = 1,
    active' = true,
    executions' = 0,
    committed' = 0,
    status' = "None",
    inp' = { op: "init", task: 0, name: 0, bad: 0, stop: false, step: 0 },
  }

  action submit(i: Input): bool = {
    val why = decide(i)
    val ok = why == "None"
    all {
      inp' = i,
      status' = why,
      tasks' = if (ok) tasks.replaceAt(i.task, after(i)) else tasks,
      nextAttempt' = if (ok and newLease(i)) nextAttempt + 1 else nextAttempt,
      executions' = if (ok and i.op == "run") executions + 1 else executions,
      committed' = if (ok) committed + 1 else committed,
      now' = now,
      policyRev' = policyRev,
      active' = active,
    }
  }

  action op(o: str, t: int, n: int): bool = submit({ op: o, task: t, name: n, bad: 0, stop: false, step: 0 })
  action stale(o: str, t: int, b: int): bool = submit({ op: o, task: t, name: 0, bad: b, stop: false, step: 0 })
  action stopAnswer(t: int): bool = submit({ op: "answer", task: t, name: 0, bad: 0, stop: true, step: 0 })

  action environment(i: Input, later: int, rev: int, on: bool): bool = all {
    inp' = i,
    status' = "None",
    now' = later,
    policyRev' = rev,
    active' = on,
    tasks' = tasks,
    nextAttempt' = nextAttempt,
    executions' = executions,
    committed' = committed,
  }

  action tick(n: int): bool = environment({ op: "tick", task: 0, name: 0, bad: 0, stop: false, step: n }, now + n, policyRev, active)
  action toggle = environment({ op: "toggle", task: 0, name: 0, bad: 0, stop: false, step: 0 }, now, policyRev, not(active))
  action bump = environment({ op: "bump", task: 0, name: 0, bad: 0, stop: false, step: 0 }, now, policyRev + 1, active)

  // The exact bytes of the last committed request, sent again.
  action repeat = all {
    committed > 0,
    inp' = { op: "repeat", task: 0, name: 0, bad: 0, stop: false, step: 0 },
    status' = "Replayed",
    now' = now,
    policyRev' = policyRev,
    active' = active,
    tasks' = tasks,
    nextAttempt' = nextAttempt,
    executions' = executions,
    committed' = committed,
  }

  action step = {
    nondet t = 0.to(2).oneOf()
    nondet n = 0.to(1).oneOf()
    nondet b = 1.to(4).oneOf()
    nondet o = Set("delegate", "renew", "run", "handover", "release", "resume", "retry", "answer", "cancel", "accept", "reject").oneOf()
    any {
      op(o, t, n),
      op("delegate", t, n),
      stale(o, t, b),
      stopAnswer(t),
      tick(1),
      tick(10),
      toggle,
      bump,
      repeat,
    }
  }

  // No two live leases share one scoped name.
  val exclusive = 0.to(2).forall(a => 0.to(2).forall(b =>
    (a != b and topicOf(a) == topicOf(b) and tasks[a].phase != "none" and tasks[b].phase != "none"
      and tasks[a].name == tasks[b].name and live(tasks[a])) implies not(live(tasks[b]))))
  val onlyRunningHoldsDeadline = 0.to(2).forall(t => (tasks[t].phase != "active") implies (tasks[t].deadline == 0))
  val safe = exclusive and onlyRunningHoldsDeadline

  run success_run = init.then(op("delegate", 0, 0)).then(op("renew", 0, 0)).then(tick(1)).then(op("renew", 0, 0))
    .then(op("run", 0, 0)).then(op("accept", 0, 0)).then(op("cancel", 0, 0))
  run review_run = init.then(op("delegate", 0, 0)).then(op("run", 0, 0)).then(op("reject", 0, 0))
    .then(op("retry", 0, 0)).then(op("run", 0, 0)).then(op("accept", 0, 0)).then(op("accept", 0, 0))
  run expiry_run = init.then(op("delegate", 0, 0)).then(tick(10)).then(op("renew", 0, 0)).then(op("resume", 0, 0))
    .then(stale("run", 0, 2))
  run adoption_run = init.then(op("delegate", 0, 0)).then(op("resume", 0, 0)).then(op("release", 0, 0))
    .then(op("run", 0, 0)).then(op("resume", 0, 0)).then(op("run", 0, 0))
  run names_run = init.then(op("delegate", 0, 0)).then(op("delegate", 1, 0)).then(op("delegate", 2, 0))
    .then(tick(10)).then(op("delegate", 1, 0))
  run binding_run = init.then(op("delegate", 0, 0)).then(stale("run", 0, 1)).then(stale("renew", 0, 2))
    .then(stale("run", 0, 3)).then(stale("run", 0, 4)).then(op("run", 0, 0))
  run epoch_run = init.then(op("delegate", 0, 0)).then(stale("run", 0, 2))
  run snapshot_run = init.then(op("delegate", 0, 0)).then(stale("run", 0, 3))
  run owner_run = init.then(op("delegate", 0, 0)).then(stale("run", 0, 4))
  run drift_run = init.then(op("delegate", 0, 0)).then(toggle).then(op("renew", 0, 0)).then(bump)
    .then(op("release", 0, 0)).then(toggle).then(op("resume", 0, 0)).then(bump).then(op("run", 0, 0))
  run cancel_run = init.then(op("delegate", 0, 0)).then(op("cancel", 0, 0)).then(op("run", 0, 0))
    .then(op("resume", 0, 0))
  run answer_run = init.then(op("delegate", 0, 0)).then(op("handover", 0, 0)).then(op("answer", 0, 0))
    .then(stopAnswer(0)).then(op("handover", 0, 0)).then(stopAnswer(0)).then(op("answer", 0, 0))
  run replay_run = init.then(op("delegate", 0, 0)).then(repeat).then(op("run", 0, 0)).then(repeat).then(repeat)
}
