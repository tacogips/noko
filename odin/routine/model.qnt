// Independent model of the local routine registry. It restates the admission,
// visibility, lifecycle, receipt, rollback, due and overlap rules. The replay
// package drives the production decisions from `inp` alone and compares `s`
// after every step.
module routine_model {
  type Cmd = {
    verb: str, expected: int, status: str, policy: str, cap: int,
    hasNote: bool, stepMinutes: int,
  }

  type Inp = {
    op: str, cmd: Cmd, req: int, now: int, approved: bool, stored: bool,
    active: int, queued: int, actor: str, auth: bool, scope: str,
    granted: bool, bound: BoundInput,
  }

  type State = {
    owner: str, present: bool, deleted: bool, status: str, policy: str, cap: int,
    stepMinutes: int, revision: int, createdMs: int, updatedMs: int,
    completedMs: int, anchorMs: int, hasNote: bool, receiptCount: int,
    outcome: str, active: int, queued: int,
  }

  pure val NONE: Cmd = {
    verb: "none", expected: 0, status: "active", policy: "none", cap: 0,
    hasNote: false, stepMinutes: 0,
  }
  pure val EMPTY: State = {
    owner: "", present: false, deleted: false, status: "active", policy: "none", cap: 0,
    stepMinutes: 0, revision: 0, createdMs: 0, updatedMs: 0, completedMs: 0,
    anchorMs: 0, hasNote: false, receiptCount: 0, outcome: "init",
    active: 0, queued: 0,
  }
  pure val MAX_MS = 253402300799999
  pure val MAX_U32 = 4294967295
  pure val STEPS = Set(1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60)

  type BoundInput = { operation: str, project: int, actor: str, revision: int, desire: bool, stored: bool }
  type BoundState = {
    desire: bool, project: int, grantProject: int, grantActor: str, grantRevision: int,
    live: bool, serial: int, approvedSerial: int, phase: str, receipt: bool, attempts: int, active: bool, head: int, diagnostic: str,
  }
  pure val BOUND_NONE: BoundInput =
    { operation: "none", project: 1, actor: "local", revision: 1, desire: true, stored: true }
  pure val BOUND_EMPTY: BoundState = {
    desire: false, project: 0, grantProject: 0, grantActor: "", grantRevision: 0,
    live: false, serial: 0, approvedSerial: 0, phase: "empty", receipt: false, attempts: 0, active: true, head: 1, diagnostic: "init",
  }

  var bound: BoundState
  var inp: Inp
  var s: State
  // Keyed by the caller and its request ID.
  var receipts: (str, int) -> Cmd

  pure def input(op: str, cmd: Cmd, req: int, now: int): Inp =
    { op: op, cmd: cmd, req: req, now: now, approved: true, stored: true, active: 0, queued: 0,
      actor: "local", auth: true, scope: "operate", granted: true, bound: BOUND_NONE }

  pure def rank(scope: str): int =
    if (scope == "admin") 3 else if (scope == "operate") 2 else if (scope == "read") 1 else 0

  // Identity, then scope, then the launch grant.
  pure def admission(i: Inp, need: str): str =
    if (not(i.auth)) "unauthenticated"
    else if (rank(i.scope) < rank(need)) "scope"
    else if (not(i.granted)) "grant"
    else "none"

  // The owner, or an explicit admin. Admin never takes ownership.
  pure def sees(st: State, i: Inp): bool = st.owner == i.actor or i.scope == "admin"

  pure def capsFit(policy: str, cap: int): bool =
    policy == "queue" or policy == "concurrent" or cap == 0

  pure def commandValid(c: Cmd): bool =
    if (c.verb == "create")
      c.expected == 0 and STEPS.contains(c.stepMinutes) and capsFit(c.policy, c.cap)
    else and {
      c.expected >= 1,
      c.verb != "setStatus" or c.status != "completed",
      c.verb != "setOverlap" or capsFit(c.policy, c.cap),
    }

  pure def refuse(st: State, why: str): State = { ...st, outcome: why }

  pure def accept(st: State, i: Inp): State =
    { ...st, updatedMs: i.now, revision: st.revision + 1, outcome: "ok" }

  pure def decideCommand(st: State, i: Inp): State = {
    val c = i.cmd
    if (i.now < 0 or i.now > MAX_MS) refuse(st, "time")
    else if (c.verb == "create")
      if (st.present) refuse(st, "transition")
      else if (not(i.approved)) refuse(st, "unapproved")
      else { ...st, owner: i.actor, present: true, status: "active", policy: c.policy, cap: c.cap,
             stepMinutes: c.stepMinutes, revision: 1, createdMs: i.now,
             updatedMs: i.now, anchorMs: i.now, outcome: "ok" }
    else if (not(st.present) or st.deleted or not(sees(st, i))) refuse(st, "missing")
    else if (c.expected != st.revision) refuse(st, "stale")
    else if (i.now < st.updatedMs) refuse(st, "time")
    else if (c.verb == "setStatus")
      if (st.status == "completed" or c.status == st.status) refuse(st, "transition")
      else if (c.status == "active" and not(i.approved)) refuse(st, "unapproved")
      else if (c.status == "active") { ...accept(st, i), status: "active", anchorMs: i.now }
      else { ...accept(st, i), status: c.status }
    else if (c.verb == "setOverlap")
      if (st.status == "completed" or (c.policy == st.policy and c.cap == st.cap)) refuse(st, "transition")
      else { ...accept(st, i), policy: c.policy, cap: c.cap }
    else if (c.verb == "complete")
      if (st.status == "completed") refuse(st, "transition")
      else { ...accept(st, i), status: "completed", completedMs: i.now, hasNote: c.hasNote }
    else { ...accept(st, i), deleted: true }
  }

  action keep(after: State): bool = all {
    bound' = bound,
    s' = after,
    receipts' = receipts,
  }

  action write(i: Inp): bool = all {
    inp' = i,
    if (admission(i, "operate") != "none") keep(refuse(s, admission(i, "operate")))
    else if (not(commandValid(i.cmd))) keep(refuse(s, "invalid"))
    else if (receipts.keys().contains((i.actor, i.req)))
      keep(refuse(s,
        if (receipts.get((i.actor, i.req)) != i.cmd) "conflict"
        else if (sees(s, i)) "replay"
        else "missing"))
    else {
      val decided = decideCommand(s, i)
      if (decided.outcome != "ok") keep(decided)
      else if (not(i.stored)) keep(refuse(s, "storage"))
      else all {
        bound' = bound,
        s' = { ...decided, receiptCount: s.receiptCount + 1 },
        receipts' = receipts.put((i.actor, i.req), i.cmd),
      }
    },
  }

  action readRow(i: Inp): bool = all {
    inp' = i,
    if (admission(i, "read") != "none") keep(refuse(s, admission(i, "read")))
    else keep(refuse(s, if (s.present and not(s.deleted) and sees(s, i)) "visible" else "missing")),
  }

  pure def due(st: State): int = {
    val period = st.stepMinutes * 60000
    (st.anchorMs / period + 1) * period
  }

  pure def overlapResult(st: State, a: int, q: int): State = {
    val start = { ...st, outcome: "start", active: if (a < MAX_U32) a + 1 else a, queued: q }
    val same = { ...st, active: a, queued: q }
    val limit = if (st.cap == 0) 1 else st.cap
    if (st.policy == "concurrent")
      if (st.cap != 0 and a >= st.cap) { ...same, outcome: "skip" } else start
    else if (a == 0) start
    else if (st.policy == "cancelRunning") { ...same, outcome: "replace", active: 1 }
    else if (st.policy == "queue")
      if (q >= limit) { ...same, outcome: "full" }
      else { ...same, outcome: "enqueue", queued: q + 1 }
    else { ...same, outcome: "skip" }
  }

  action simulate(i: Inp): bool = all {
    inp' = i,
    if (not(s.present) or s.deleted or s.status != "active" or not(i.approved) or i.now < due(s))
      keep({ ...s, outcome: "ineligible", active: i.active, queued: i.queued })
    else keep(overlapResult(s, i.active, i.queued)),
  }

  action finishOne: bool = all {
    inp' = input("finish", NONE, 0, 0),
    keep(
      if (s.active == 0) { ...s, outcome: "finished" }
      else if (s.queued > 0) { ...s, outcome: "finished", queued: s.queued - 1 }
      else { ...s, outcome: "finished", active: s.active - 1 }
    ),
  }

  // Durable state and receipts survive. Simulated counts were never stored.
  action restartHost: bool = all {
    inp' = input("restart", NONE, 0, 0),
    keep({ ...s, outcome: "restarted", active: 0, queued: 0 }),
  }

  action init: bool = all {
    inp' = input("init", NONE, 0, 0),
    s' = EMPTY,
    bound' = BOUND_EMPTY,
    receipts' = Map(),
  }

  action ordinaryStep: bool = {
    nondet op = Set("write", "write", "write", "read", "simulate", "finish", "restart").oneOf()
    nondet pick = 0.to(7).oneOf()
    nondet gate = 0.to(11).oneOf()
    nondet name = Set("create", "setStatus", "setOverlap", "complete", "delete").oneOf()
    nondet expected = Set(0, 1, s.revision - 1, s.revision, s.revision, s.revision + 1).oneOf()
    nondet status = Set("active", "disabled", "completed").oneOf()
    nondet policy = Set("none", "skip", "cancelRunning", "queue", "concurrent").oneOf()
    nondet cap = Set(0, 0, 1, 2).oneOf()
    nondet note = Bool.oneOf()
    nondet every = Set(7, 1, 30, 60).oneOf()
    nondet req = 1.to(8).oneOf()
    nondet delta = Set(-1, 0, 1, 1799999, 1800000, 3600000).oneOf()
    nondet approved = Set(true, true, false).oneOf()
    nondet stored = Set(true, true, true, false).oneOf()
    nondet a = Set(0, 1, 2, MAX_U32).oneOf()
    nondet q = Set(0, 1, 2).oneOf()
    val cmd = {
      verb: name,
      expected: if (name == "create") 0 else expected,
      status: if (name == "setStatus") status else "active",
      policy: if (name == "create" or name == "setOverlap") policy else "none",
      cap: if (name == "create" or name == "setOverlap") cap else 0,
      hasNote: name == "complete" and note,
      stepMinutes: if (name == "create") every else 0,
    }
    val now = s.updatedMs + delta
    val caller = {
      ...input(op, if (op == "write") cmd else NONE, if (op == "write") req else 0, now),
      actor: if (pick < 5) "local" else if (pick < 7) "bob" else "root",
      auth: gate != 0,
      scope: if (gate == 1) "none" else if (gate == 2) "read" else if (gate == 3) "admin" else "operate",
      granted: gate != 4,
    }
    if (op == "write") write({ ...caller, approved: approved, stored: stored })
    else if (op == "read") readRow(caller)
    else if (op == "simulate") simulate({ ...input("simulate", NONE, 0, now), approved: approved, active: a, queued: q })
    else if (op == "finish") finishOne
    else restartHost
  }

  pure def boundDecide(b: BoundState, i: BoundInput): BoundState =
    if (i.operation == "create" and b.phase == "empty")
      { ...b, desire: i.desire, project: i.project, phase: "pending", diagnostic: "created" }
    else if (i.operation == "issue")
      { ...b, live: true, serial: b.serial + 1, grantProject: i.project, grantActor: i.actor, grantRevision: i.revision }
    else if (i.operation == "revoke") { ...b, live: false }
    else if (i.operation == "cancel") { ...b, live: false, phase: if (b.phase == "fresh") "settled" else b.phase }
    else if (i.operation == "crash") { ...b, phase: if (b.phase == "fresh") "settled" else b.phase }
    else if (i.operation == "advance") { ...b, head: 2 }
    else if (i.operation == "reactivate") { ...b, active: true }
    else if (i.operation == "complete")
      if (b.receipt and i.project == b.project and i.actor == "local" and i.revision == 1)
        { ...b, diagnostic: "unknown" }
      else if (b.phase != "pending" or not(b.desire) or not(b.live) or i.actor != "local"
        or i.project != b.project or i.project != b.grantProject or i.actor != b.grantActor
        or i.revision != 1 or i.revision != b.grantRevision)
        { ...b, diagnostic: "denied" }
      else if (not(i.stored)) { ...b, diagnostic: "rollback" }
      else { ...b, phase: "fresh", approvedSerial: b.serial, receipt: true, diagnostic: "committed" }
    else if (i.operation == "toggle" and b.phase == "fresh")
      if (not(b.live) or b.serial != b.approvedSerial or b.grantProject != b.project or b.grantActor != "local" or b.grantRevision != 1
          or i.project != b.project or b.head != 1 or not(b.active))
        { ...b, phase: "settled", diagnostic: "failed" }
      else { ...b, phase: "settled", live: false, attempts: b.attempts + 1,
        active: not(i.stored), diagnostic: if (i.stored) "deactivated" else "failed" }
    else b

  action boundStep(i: BoundInput): bool = all {
    inp' = { ...input("bound", NONE, 0, 0), bound: i },
    s' = s,
    receipts' = receipts,
    bound' = boundDecide(bound, i),
  }
  action step: bool = any {
    ordinaryStep,
    {
      nondet op = Set("create", "issue", "revoke", "cancel", "crash", "advance", "reactivate", "complete", "toggle").oneOf()
      nondet project = Set(1, 2).oneOf()
      nondet actor = Set("local", "bob").oneOf()
      nondet revision = Set(1, 2).oneOf()
      nondet desire = Bool.oneOf()
      nondet stored = Bool.oneOf()
      boundStep({ operation: op, project: project, actor: actor, revision: revision, desire: desire, stored: stored })
    },
  }

  val inv: bool = and {
    s.present implies s.revision >= 1,
    s.present iff s.owner != "",
    s.deleted implies s.present,
    s.hasNote implies s.status == "completed",
    s.status != "completed" implies s.completedMs == 0,
    s.status == "completed" implies and { s.anchorMs <= s.completedMs, s.completedMs <= s.updatedMs },
    s.status == "completed" and not(s.deleted) implies s.completedMs == s.updatedMs,
    s.receiptCount == receipts.keys().size(),
    bound.attempts <= 1,
    bound.receipt implies (bound.approvedSerial > 0 and bound.approvedSerial <= bound.serial),
    bound.receipt iff (bound.phase == "fresh" or bound.phase == "settled"),
    bound.attempts > 0 implies bound.receipt,
    not(bound.active) implies bound.attempts == 1,
  }

  // ---- deterministic witnesses ----

  pure def createCmd(policy: str, cap: int): Cmd =
    { ...NONE, verb: "create", policy: policy, cap: cap, stepMinutes: 30 }
  pure def statusCmd(v: int, status: str): Cmd =
    { ...NONE, verb: "setStatus", expected: v, status: status }
  pure def overlapCmd(v: int, policy: str, cap: int): Cmd =
    { ...NONE, verb: "setOverlap", expected: v, policy: policy, cap: cap }
  pure def completeCmd(v: int): Cmd =
    { ...NONE, verb: "complete", expected: v, hasNote: true }
  pure def deleteCmd(v: int): Cmd =
    { ...NONE, verb: "delete", expected: v }

  action send(cmd: Cmd, req: int, now: int): bool = write(input("write", cmd, req, now))
  action probe(now: int, a: int, q: int): bool =
    simulate({ ...input("simulate", NONE, 0, now), active: a, queued: q })
  action created(policy: str, cap: int): bool = send(createCmd(policy, cap), 1, 1000)

  pure def callerWrite(cmd: Cmd, req: int, now: int, actor: str, scope: str): Inp =
    { ...input("write", cmd, req, now), actor: actor, scope: scope }
  pure def callerRead(actor: str, scope: str): Inp =
    { ...input("read", NONE, 0, 0), actor: actor, scope: scope }

  // Another owner can neither read nor write. An admin can, without taking the
  // row, and loses its replay with the scope. Restart keeps all of it.
  run crossOwnerTest = init.then(created("none", 0))
    .then(readRow(callerRead("bob", "operate")))
    .then(write(callerWrite(statusCmd(1, "disabled"), 2, 2000, "bob", "operate")))
    .then(readRow(callerRead("root", "admin")))
    .then(write(callerWrite(statusCmd(1, "disabled"), 2, 2000, "root", "admin")))
    .then(restartHost)
    .then(readRow(callerRead("local", "read")))
    .then(write(callerWrite(statusCmd(1, "disabled"), 2, 3000, "root", "admin")))
    .then(write(callerWrite(statusCmd(1, "disabled"), 2, 3000, "root", "operate")))
    .then(write(callerWrite(completeCmd(1), 2, 3000, "root", "admin")))

  // Every admission refusal keeps the row and receipts. The valid retry works.
  run admissionTest = init.then(created("none", 0))
    .then(write(callerWrite(statusCmd(1, "disabled"), 2, 2000, "local", "read")))
    .then(readRow(callerRead("local", "none")))
    .then(write({ ...callerWrite(statusCmd(1, "disabled"), 2, 2000, "local", "admin"), auth: false }))
    .then(write({ ...callerWrite(statusCmd(1, "disabled"), 2, 2000, "local", "operate"), granted: false }))
    .then(readRow({ ...callerRead("local", "admin"), auth: false }))
    .then(readRow({ ...callerRead("local", "read"), granted: false }))
    .then(write(callerWrite(statusCmd(1, "disabled"), 2, 2000, "local", "operate")))

  run disableReactivateTest = init.then(created("none", 0))
    .then(send(statusCmd(1, "disabled"), 2, 2000))
    .then(probe(1800000, 0, 0))
    .then(send(statusCmd(2, "active"), 3, 1800000))
    .then(probe(3599999, 0, 0))
    .then(probe(3600000, 0, 0))

  run overlapSetClearTest = init.then(created("skip", 0))
    .then(send(overlapCmd(1, "queue", 2), 2, 2000))
    .then(send(overlapCmd(2, "none", 0), 3, 3000))
    .then(send(overlapCmd(3, "none", 0), 4, 4000))

  run terminalTest = init.then(created("none", 0))
    .then(send(completeCmd(1), 2, 2000))
    .then(send(statusCmd(2, "active"), 3, 3000))
    .then(send(completeCmd(2), 4, 3000))
    .then(send(overlapCmd(2, "queue", 0), 5, 3000))
    .then(probe(1800000, 0, 0))
    .then(send(deleteCmd(2), 6, 4000))
    .then(send(statusCmd(3, "active"), 7, 5000))

  run staleTest = init.then(created("none", 0))
    .then(send(statusCmd(1, "disabled"), 2, 2000))
    .then(send(completeCmd(1), 3, 3000))
    .then(send(completeCmd(3), 4, 3000))

  run retryTest = init.then(created("none", 0))
    .then(send(statusCmd(1, "disabled"), 2, 2000))
    .then(restartHost)
    .then(send(statusCmd(1, "disabled"), 2, 3000))
    .then(send(completeCmd(1), 2, 3000))
    .then(send(deleteCmd(2), 3, 4000))
    .then(restartHost)
    .then(send(statusCmd(1, "disabled"), 2, 5000))
    .then(send(createCmd("none", 0), 1, 6000))

  run rollbackTest = init.then(created("none", 0))
    .then(write({ ...input("write", completeCmd(1), 2, 2000), stored: false }))
    .then(send(completeCmd(1), 2, 3000))

  run refusalTest = init
    .then(send(completeCmd(1), 1, 1000))
    .then(write({ ...input("write", createCmd("none", 0), 2, 1000), approved: false }))
    .then(send({ ...createCmd("none", 0), stepMinutes: 7 }, 3, 1000))
    .then(send(createCmd("skip", 1), 4, 1000))
    .then(created("none", 0))
    .then(send(createCmd("none", 0), 5, 1000))
    .then(send(statusCmd(1, "active"), 6, 2000))
    .then(send(statusCmd(1, "completed"), 7, 2000))
    .then(send(statusCmd(1, "disabled"), 8, 999))
    .then(send(statusCmd(1, "disabled"), 9, MAX_MS + 1))
    .then(send(statusCmd(1, "disabled"), 10, 2000))
    .then(write({ ...input("write", statusCmd(2, "active"), 11, 3000), approved: false }))

  run earlyDueTest = init.then(created("none", 0))
    .then(probe(1799999, 0, 0))
    .then(probe(1800000, 0, 0))
    .then(simulate({ ...input("simulate", NONE, 0, 1800000), approved: false }))

  run skipTest = init.then(created("skip", 0))
    .then(probe(1800000, 1, 0))
    .then(finishOne)
    .then(finishOne)

  run replaceTest = init.then(created("cancelRunning", 0))
    .then(probe(1800000, 0, 0))
    .then(probe(1800000, 3, 0))

  run queueTest = init.then(created("queue", 0))
    .then(probe(1800000, 0, 0))
    .then(probe(1800000, 1, 0))
    .then(probe(1800000, 1, 1))
    .then(finishOne)
    .then(restartHost)

  run promotionTest = init.then(created("queue", 2))
    .then(probe(1800000, 1, 1))
    .then(finishOne)
    .then(finishOne)
    .then(finishOne)

  run concurrentTest = init.then(created("concurrent", 2))
    .then(probe(1800000, 1, 0))
    .then(probe(1800000, 2, 0))
    .then(send(overlapCmd(1, "concurrent", 0), 2, 2000))
    .then(probe(1800000, MAX_U32, 0))
  action b(op: str): bool = boundStep({ ...BOUND_NONE, operation: op })
  run boundSuccessTest = init.then(b("create")).then(b("issue")).then(b("complete")).then(b("toggle"))
    .expect(bound.diagnostic == "deactivated" and bound.attempts == 1 and not(bound.active))
  run boundDesireTest = init.then(b("create")).then(b("complete"))
    .expect(bound.diagnostic == "denied" and not(bound.receipt))
  run boundProjectTest = init.then(b("create"))
    .then(boundStep({ ...BOUND_NONE, operation: "issue", project: 2 }))
    .then(b("complete")).expect(bound.diagnostic == "denied" and not(bound.receipt))
  run boundOwnerTest = init.then(b("create"))
    .then(boundStep({ ...BOUND_NONE, operation: "issue", actor: "bob" }))
    .then(b("complete")).expect(bound.diagnostic == "denied" and not(bound.receipt))
  run boundRevisionTest = init.then(b("create"))
    .then(boundStep({ ...BOUND_NONE, operation: "issue", revision: 2 }))
    .then(b("complete")).expect(bound.diagnostic == "denied" and not(bound.receipt))
  run boundRevocationTest = init.then(b("create")).then(b("issue")).then(b("complete"))
    .then(b("revoke")).then(b("toggle")).expect(bound.diagnostic == "failed" and bound.attempts == 0)
  run boundCancellationTest = init.then(b("create")).then(b("issue")).then(b("cancel"))
    .then(b("complete")).expect(bound.diagnostic == "denied" and not(bound.receipt))
  run boundStaleHeadTest = init.then(b("create")).then(b("issue")).then(b("advance"))
    .then(b("complete")).then(b("toggle")).expect(bound.diagnostic == "failed" and bound.receipt and bound.attempts == 0)
  run boundRollbackTest = init.then(b("create")).then(b("issue"))
    .then(boundStep({ ...BOUND_NONE, operation: "complete", stored: false }))
    .expect(bound.diagnostic == "rollback" and not(bound.receipt))
  run boundReplayTest = init.then(b("create")).then(b("issue")).then(b("complete")).then(b("toggle"))
    .then(b("reactivate")).then(b("issue")).then(b("complete")).then(b("toggle"))
    .expect(bound.diagnostic == "unknown" and bound.attempts == 1 and bound.active)
  run boundCrashTest = init.then(b("create")).then(b("issue")).then(b("complete"))
    .then(b("crash")).then(b("complete")).then(b("toggle"))
    .expect(bound.diagnostic == "unknown" and bound.receipt and bound.attempts == 0)
  run boundFailureTest = init.then(b("create")).then(b("issue")).then(b("complete"))
    .then(boundStep({ ...BOUND_NONE, operation: "toggle", stored: false }))
    .expect(bound.diagnostic == "failed" and bound.receipt and bound.attempts == 1 and bound.active)
}
