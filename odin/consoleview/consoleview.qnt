// Quint model of the console observation decisions
// (docs/migration/noko-console-observation.md, "Acceptance and handoff" item 2).
//
// One controller owner, one publication and the single admission slot. Every
// action records its name and inputs, then the whole observable state.
// odin/consoleview/replay applies each step to the public production
// procedures and compares every field. `safe` is written from the design text
// and calls no transition function.
module consoleview {
  type St = {
    accepted: bool, pubResult: str, published: bool, revision: int, prevRevision: int,
    attached: bool, attGen: int, gen: int, retired: bool, leaseLive: bool, leaseDeadline: int,
    queued: int, running: int, ticket: int, readGranted: bool, reads: int,
    captured: bool, capGen: int, capK: int, capRevision: int,
    status: str, seenRunning: int, seenQueued: int, seenOpen: bool, result: str
  }

  var op: str
  var inG: int
  var inK: int
  var inRev: int
  var inArg: str
  var inDt: int
  var clock: int
  var st: St

  pure val NS = 1000000000
  pure val LEASE = 120 * NS

  pure val cold: St = {
    accepted: true, pubResult: "none", published: false, revision: 0, prevRevision: 0,
    attached: true, attGen: 1, gen: 1, retired: false, leaseLive: false, leaseDeadline: 0,
    queued: 0, running: 0, ticket: 0, readGranted: false, reads: 0,
    captured: false, capGen: 0, capK: 0, capRevision: 0,
    status: "none", seenRunning: 0, seenQueued: 0, seenOpen: false, result: "none"
  }

  pure def expire(s: St, now: int): St =
    if (not(s.retired) and s.leaseLive and now >= s.leaseDeadline) { ...s, leaseLive: false, leaseDeadline: 0 }
    else s

  pure def refused(s: St): St = { ...s, accepted: false }

  pure def publishOp(s: St, rev: int, shape: str): St =
    val base = { ...s, prevRevision: s.revision }
    if (shape != "good" or rev < 0) { ...base, accepted: false, pubResult: "invalid" }
    else if (s.published and rev <= s.revision) { ...base, accepted: false, pubResult: "stale" }
    else { ...base, accepted: true, pubResult: "ok", published: true, revision: rev }

  pure def queueOp(s: St, g: int, k: int, scope: str, now: int): St =
    if (scope != "console-read" or g != s.gen or s.retired or s.queued != 0 or s.running != 0) refused(s)
    else { ...expire(s, now), accepted: true, queued: 1, ticket: k, readGranted: false }

  pure def startOp(s: St, k: int, now: int): St =
    if (s.retired or s.queued != 1 or s.ticket != k) refused(s)
    else if (expire(s, now).leaseLive) refused(expire(s, now))
    else { ...expire(s, now), accepted: true, queued: 0, running: 1, readGranted: false }

  pure def closeOp(s: St, now: int): St =
    if (s.retired) refused(s)
    else { ...s, accepted: true, leaseLive: true, leaseDeadline: now + LEASE }

  pure def openOp(s: St): St =
    if (s.retired) refused(s)
    else { ...s, accepted: true, leaseLive: false, leaseDeadline: 0 }

  // The one read grant takes the sample.
  pure def readOp(s: St, k: int, now: int): St =
    if (s.retired or s.running != 1 or s.ticket != k or s.readGranted) refused(s)
    else
      val x = expire(s, now)
      { ...x, accepted: true, readGranted: true, reads: x.reads + 1,
        captured: true, capGen: x.gen, capK: k, capRevision: x.revision,
        status: "running", seenRunning: x.running, seenQueued: x.queued, seenOpen: not(x.leaseLive),
        result: "none" }

  pure def replyOp(s: St, kind: str): St =
    if (not(s.captured)) refused(s)
    else
      val current = s.attached and not(s.retired) and s.capGen == s.gen and s.capK == s.ticket
        and s.capRevision == s.revision
      val usable = kind == "empty" or kind == "run"
      { ...s, accepted: current and usable, captured: false,
        result: if (current and usable) kind else "fail" }

  pure def retireOp(s: St, g: int): St =
    if (not(s.attached) or s.attGen != g) refused(s)
    else { ...s, accepted: true, attached: false, retired: true, leaseLive: false, leaseDeadline: 0,
      queued: 0, ticket: if (s.running == 0) 0 else s.ticket }

  pure def replaceOp(s: St, g: int): St =
    if (s.attached or g <= s.attGen) refused(s)
    else { ...s, accepted: true, attached: true, attGen: g, gen: g, retired: false, leaseLive: false,
      leaseDeadline: 0, queued: 0, running: 0, ticket: 0, readGranted: false }

  pure def finishOp(s: St, g: int, k: int): St =
    if (g != s.gen or s.queued + s.running != 1 or s.ticket != k) refused(s)
    else { ...s, accepted: true, queued: 0, running: 0, ticket: 0, readGranted: false }

  action commit(o: str, g: int, k: int, rev: int, arg: str, dt: int, after: St): bool = all {
    op' = o, inG' = g, inK' = k, inRev' = rev, inArg' = arg, inDt' = dt,
    clock' = clock + dt,
    st' = after,
  }

  action initState: bool = all {
    op' = "init", inG' = 0, inK' = 0, inRev' = 0, inArg' = "none", inDt' = 0, clock' = 0, st' = cold,
  }

  action doPublish(rev: int, shape: str): bool = commit("publish", 0, 0, rev, shape, 0, publishOp(st, rev, shape))
  action doQueue(g: int, k: int, scope: str): bool = commit("queue", g, k, 0, scope, 0, queueOp(st, g, k, scope, clock))
  action doStart(k: int): bool = commit("start", 0, k, 0, "none", 0, startOp(st, k, clock))
  action doClose: bool = commit("close", 0, 0, 0, "none", 0, closeOp(st, clock))
  action doOpen: bool = commit("open", 0, 0, 0, "none", 0, openOp(st))
  action doTick(dt: int): bool = commit("tick", 0, 0, 0, "none", dt, { ...st, accepted: true })
  action doRead(k: int): bool = commit("read", 0, k, 0, "none", 0, readOp(st, k, clock))
  action doReply(kind: str): bool = commit("reply", 0, 0, 0, kind, 0, replyOp(st, kind))
  action doRetire(g: int): bool = commit("retire", g, 0, 0, "none", 0, retireOp(st, g))
  action doReplace(g: int): bool = commit("replace", g, 0, 0, "none", 0, replaceOp(st, g))
  action doFinish(g: int, k: int): bool = commit("finish", g, k, 0, "none", 0, finishOp(st, g, k))

  action init: bool = initState

  action step: bool = {
    nondet g = Set(1, 2, 3).oneOf()
    nondet k = Set(1, 2).oneOf()
    nondet rev = Set(-1, 0, 1, 2).oneOf()
    nondet shape = Set("good", "aliased", "wrongKey").oneOf()
    nondet scope = Set("console-read", "session").oneOf()
    nondet kind = Set("absent", "failed", "empty", "run").oneOf()
    nondet dt = Set(1, LEASE).oneOf()
    any {
      doPublish(rev, shape),
      doQueue(g, k, scope),
      doStart(k),
      doClose,
      doOpen,
      doTick(dt),
      doRead(k),
      doReply(kind),
      doRetire(g),
      doReplace(g),
      doFinish(g, k),
    }
  }

  val safe: bool = and {
    st.queued + st.running <= 1,
    st.attached == not(st.retired),
    (op == "reply" and st.accepted) implies (st.attached and st.capGen == st.gen and st.capK == st.ticket
      and (inArg == "empty" or inArg == "run") and st.result == inArg),
    (op == "read" and st.accepted) implies (st.status == "running" and st.seenRunning == 1 and st.seenQueued == 0),
    (op == "publish" and st.accepted) implies (st.published and st.revision == inRev
      and (st.revision > st.prevRevision or st.prevRevision == 0)),
    (op == "publish" and not(st.accepted)) implies (st.revision == st.prevRevision),
    (op == "queue" and st.accepted) implies (inArg == "console-read" and inG == st.gen),
  }

  // Deterministic witnesses.
  run publish_run = initState
    .then(doPublish(0, "good")).expect(st.accepted and st.revision == 0)
    .then(doPublish(0, "good")).expect(st.pubResult == "stale")
    .then(doPublish(-1, "good")).expect(st.pubResult == "invalid")
    .then(doPublish(2, "good")).expect(st.accepted and st.revision == 2)
    .then(doPublish(1, "good")).expect(st.pubResult == "stale" and st.revision == 2)

  run aliased_run = initState
    .then(doPublish(1, "aliased")).expect(st.pubResult == "invalid" and not(st.published))
    .then(doPublish(1, "wrongKey")).expect(st.pubResult == "invalid" and not(st.published))

  run denied_grant_run = initState
    .then(doQueue(1, 1, "session")).expect(not(st.accepted) and st.queued == 0)
    .then(doQueue(2, 1, "console-read")).expect(not(st.accepted))
    .then(doQueue(1, 1, "console-read")).expect(st.accepted and st.queued == 1)

  run observe_run = initState
    .then(doPublish(1, "good"))
    .then(doRead(1)).expect(not(st.accepted) and st.reads == 0)
    .then(doQueue(1, 1, "console-read")).then(doStart(1)).then(doRead(1))
    .expect(st.accepted and st.seenRunning == 1 and st.seenQueued == 0 and st.seenOpen)
    .then(doRead(1)).expect(not(st.accepted) and st.reads == 1)
    .then(doReply("run")).expect(st.result == "run")
    .then(doFinish(1, 1)).expect(st.running == 0)

  run close_run = initState
    .then(doPublish(1, "good"))
    .then(doQueue(1, 1, "console-read")).then(doClose)
    .then(doStart(1)).expect(not(st.accepted) and st.queued == 1)
    .then(doOpen).then(doStart(1)).then(doClose).then(doRead(1))
    .expect(st.accepted and not(st.seenOpen))

  run expiry_run = initState
    .then(doQueue(1, 1, "console-read")).then(doClose)
    .then(doTick(LEASE))
    .then(doStart(1)).expect(st.accepted and not(st.leaseLive))

  run stale_completion_run = initState
    .then(doPublish(1, "good"))
    .then(doQueue(1, 1, "console-read")).then(doStart(1)).then(doRead(1))
    .then(doRetire(1))
    .then(doReply("run")).expect(st.result == "fail")

  run old_retire_run = initState
    .then(doRetire(1)).expect(st.accepted and not(st.attached))
    .then(doReplace(1)).expect(not(st.accepted))
    .then(doReplace(2)).expect(st.accepted and st.gen == 2)
    .then(doRetire(1)).expect(not(st.accepted) and st.attached and st.gen == 2)

  run late_finish_run = initState
    .then(doQueue(1, 1, "console-read")).then(doStart(1))
    .then(doRetire(1)).then(doReplace(2))
    .then(doQueue(2, 1, "console-read")).expect(st.accepted)
    .then(doFinish(1, 1)).expect(not(st.accepted) and st.queued == 1)

  run missing_inventory_run = initState
    .then(doPublish(1, "good"))
    .then(doQueue(1, 1, "console-read")).then(doStart(1)).then(doRead(1))
    .then(doReply("absent")).expect(st.result == "fail")
    .then(doFinish(1, 1))
    .then(doQueue(1, 2, "console-read")).then(doStart(2)).then(doRead(2))
    .then(doReply("failed")).expect(st.result == "fail")
    .then(doFinish(1, 2))
    .then(doQueue(1, 1, "console-read")).then(doStart(1)).then(doRead(1))
    .then(doReply("empty")).expect(st.result == "empty")
}
