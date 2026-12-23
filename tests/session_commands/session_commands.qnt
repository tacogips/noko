// The reply and mutation decisions of local session history and recovery
// (docs/migration/noko-legacy-sessioncli-compatibility.md), written here
// independently of odin/sessioncli. Every state keeps the facts that produced
// it. The world is one stored session: its revision, the revision before the
// last request, the pending continuation commitment and the effects so far.
module session_commands {
  type Facts = { op: str, verb: str, found: bool, status: str, owner: str,
    retirement: str, locked: bool, message: str, cancel: bool, ack: bool,
    expected: int, workflow: bool, claimed: bool, workOwned: bool,
    fanoutChild: bool, unknown: bool, ackMatch: bool, msg: int,
    supported: bool, target: bool, preserve: bool }
  type World = { rev: int, prevRev: int, pending: int, deliveries: int, children: int }

  var inp: Facts
  var reply: str
  var world: World

  pure def base(v: str, s: str): Facts =
    { op: "reply", verb: v, found: true, status: s, owner: "local",
      retirement: "live", locked: false, message: "absent", cancel: false, ack: false,
      expected: 1, workflow: false, claimed: false, workOwned: false,
      fanoutChild: false, unknown: false, ackMatch: false, msg: 1,
      supported: false, target: false, preserve: false }

  pure def mutable(v: str, s: str): Facts =
    { ...base(v, s), workflow: true, claimed: true, supported: true, target: true }

  pure def finished(s: str): bool = Set("completed", "cancelled").contains(s)

  pure def resumeOf(f: Facts, w: World): str =
    if (not(f.workflow)) "unavailable"
    else if (f.expected != w.rev) "staleRevision"
    else if ((f.ack or f.unknown) and not(f.ackMatch)) "ackRefused"
    else "resumeRun"

  pure def cancelOf(f: Facts, w: World): str =
    if (f.ack) "exclusive"
    else if (f.expected != w.rev) "staleRevision"
    else if (f.status != "running" or not(f.claimed) or f.workOwned or f.fanoutChild) "notInterrupted"
    else "cancelRun"

  pure def deliverOf(f: Facts, w: World): str =
    if (not(f.workflow)) "unavailable"
    else if (f.expected != w.rev) "staleRevision"
    else if (not(f.status == "suspended" or (f.status == "running" and not(f.unknown)))) "unsupported"
    else if (w.pending == f.msg) "dedupMessage"
    else if (w.pending != 0) "pending"
    else if (not(f.supported)) "unsupported"
    else "appendMessage"

  pure def rerunOf(f: Facts, w: World): str =
    if (not(f.workflow)) "unavailable"
    else if (f.expected != w.rev) "staleRevision"
    else if (Set("created", "running").contains(f.status)) "notSettled"
    else if (not(f.target)) "unknownStep"
    else "rerunRun"

  pure def admitted(f: Facts, w: World): str =
    if (f.retirement == "session") "retired"
    else if (f.retirement == "messages") "messagesRetired"
    else if (f.locked) "locked"
    else if (f.verb == "rerun") rerunOf(f, w)
    else if (f.verb == "resume") {
      if (f.cancel) cancelOf(f, w)
      else if (finished(f.status)) f.status
      else resumeOf(f, w)
    }
    else if (finished(f.status)) { if (f.message == "nonempty") "undelivered" else f.status }
    else if (f.message == "nonempty") deliverOf(f, w)
    else resumeOf(f, w)

  pure def answer(f: Facts, w: World): str =
    if (not(f.found) or f.owner == "other") "missing"
    else if (f.verb == "progress") "progress"
    else if (f.verb == "stepRuns") "stepRuns"
    else if (f.owner != "local") "missing"
    else admitted(f, w)

  pure def effect(r: str, f: Facts, w: World): World = {
    val seen = { ...w, prevRev: w.rev }
    if (r == "cancelRun" or r == "resumeRun" or r == "dedupMessage") { ...seen, rev: w.rev + 1 }
    else if (r == "appendMessage")
      { ...seen, rev: w.rev + 1, pending: f.msg, deliveries: w.deliveries + 1 }
    else if (r == "rerunRun") { ...seen, children: w.children + 1 }
    else seen
  }

  action init = all {
    inp' = { ...base("resume", "created"), op: "init" },
    reply' = "",
    world' = { rev: 1, prevRev: 1, pending: 0, deliveries: 0, children: 0 },
  }

  action ask(f: Facts): bool = all {
    inp' = f,
    reply' = answer(f, world),
    world' = effect(answer(f, world), f, world),
  }

  action step = {
    nondet v = Set("cont", "progress", "rerun", "resume", "stepRuns").oneOf()
    nondet s = Set("created", "running", "suspended", "completed", "failed", "cancelled").oneOf()
    nondet found = Set(true, false).oneOf()
    nondet owner = Set("unrecorded", "local", "other").oneOf()
    nondet retirement = Set("live", "session", "messages").oneOf()
    nondet locked = Set(true, false).oneOf()
    nondet message = Set("absent", "empty", "nonempty").oneOf()
    nondet cancel = Set(true, false).oneOf()
    nondet ack = Set(true, false).oneOf()
    nondet stale = Set(true, false).oneOf()
    nondet workflow = Set(true, false).oneOf()
    nondet claimed = Set(true, false).oneOf()
    nondet workOwned = Set(true, false).oneOf()
    nondet fanoutChild = Set(true, false).oneOf()
    nondet unknown = Set(true, false).oneOf()
    nondet ackMatch = Set(true, false).oneOf()
    nondet msg = Set(1, 2).oneOf()
    nondet supported = Set(true, false).oneOf()
    nondet target = Set(true, false).oneOf()
    nondet preserve = Set(true, false).oneOf()
    ask({ op: "reply", verb: v, found: found, status: s, owner: owner,
      retirement: retirement, locked: locked, message: message, cancel: cancel, ack: ack,
      expected: if (stale) world.rev - 1 else world.rev, workflow: workflow,
      claimed: claimed, workOwned: workOwned, fanoutChild: fanoutChild, unknown: unknown,
      ackMatch: ackMatch, msg: msg, supported: supported, target: target, preserve: preserve })
  }

  val successAdmitted =
    Set("completed", "cancelled", "undelivered").contains(reply) implies and {
      inp.found, inp.owner == "local", inp.retirement == "live", not(inp.locked),
      finished(inp.status),
    }
  val mutationFenced =
    Set("cancelRun", "resumeRun", "appendMessage", "dedupMessage", "rerunRun").contains(reply)
      implies and {
        inp.found, inp.owner == "local", inp.retirement == "live", not(inp.locked),
        inp.expected == world.prevRev,
      }
  val noDuplicateDelivery = world.deliveries <= 1
  val sourceUnchangedOnRerun = reply == "rerunRun" implies world.rev == world.prevRev
  val inv = successAdmitted and mutationFenced and noDuplicateDelivery and sourceUnchangedOnRerun

  run readsTest =
    init.then(ask(base("stepRuns", "failed"))).expect(reply == "stepRuns")
      .then(ask({ ...base("progress", "running"), owner: "unrecorded" })).expect(reply == "progress")
  run completedTest =
    init.then(ask(base("resume", "completed"))).expect(reply == "completed")
      .then(ask(base("resume", "completed"))).expect(reply == "completed")
  run cancelledTest =
    init.then(ask(base("cont", "cancelled"))).expect(reply == "cancelled")
  run undeliveredTest =
    init.then(ask({ ...base("cont", "completed"), message: "nonempty" })).expect(reply == "undelivered")
  run retiredTest =
    init.then(ask({ ...base("resume", "completed"), retirement: "messages" }))
      .expect(reply == "messagesRetired")
  run lockedTest =
    init.then(ask({ ...base("resume", "completed"), locked: true })).expect(reply == "locked")
  run foreignOwnerTest =
    init.then(ask({ ...base("progress", "running"), owner: "other" })).expect(reply == "missing")
      .then(ask({ ...base("resume", "completed"), owner: "unrecorded" })).expect(reply == "missing")
  run unavailableTest =
    init.then(ask(base("rerun", "completed"))).expect(reply == "unavailable")
      .then(ask(base("resume", "failed"))).expect(reply == "unavailable")
      .then(ask({ ...base("cont", "suspended"), message: "nonempty" })).expect(reply == "unavailable")
  run exclusiveTest =
    init.then(ask({ ...base("resume", "running"), cancel: true, ack: true })).expect(reply == "exclusive")
  run cancelInterruptedTest =
    init.then(ask({ ...mutable("resume", "running"), cancel: true, claimed: false }))
      .expect(reply == "notInterrupted" and world.rev == 1)
      .then(ask({ ...mutable("resume", "running"), cancel: true })).expect(reply == "cancelRun" and world.rev == 2)
      .then(ask({ ...mutable("resume", "cancelled"), expected: 2 })).expect(reply == "cancelled" and world.rev == 2)
  run resumeMutableTest =
    init.then(ask({ ...mutable("resume", "failed"), unknown: true })).expect(reply == "ackRefused")
      .then(ask({ ...mutable("resume", "failed"), unknown: true, ack: true, ackMatch: true }))
      .expect(reply == "resumeRun" and world.rev == 2)
  run continueAppendTest =
    init.then(ask({ ...mutable("cont", "suspended"), message: "nonempty" }))
      .expect(reply == "appendMessage" and world.deliveries == 1)
  run continueDedupTest =
    init.then(ask({ ...mutable("cont", "suspended"), message: "nonempty" }))
      .then(ask({ ...mutable("cont", "suspended"), message: "nonempty", expected: 2 }))
      .expect(reply == "dedupMessage" and world.deliveries == 1)
  run continueConflictTest =
    init.then(ask({ ...mutable("cont", "suspended"), message: "nonempty" }))
      .then(ask({ ...mutable("cont", "suspended"), message: "nonempty", expected: 2, msg: 2 }))
      .expect(reply == "pending" and world.deliveries == 1)
  run rerunFreshTest =
    init.then(ask(mutable("rerun", "completed")))
      .expect(reply == "rerunRun" and world.children == 1 and world.rev == 1)
  run rerunPreserveHistoryTest =
    init.then(ask({ ...mutable("rerun", "failed"), preserve: true }))
      .expect(reply == "rerunRun" and world.children == 1 and world.rev == 1)
  run staleRevisionTest =
    init.then(ask({ ...mutable("resume", "failed"), expected: 0 }))
      .expect(reply == "staleRevision" and world.rev == 1)
}
