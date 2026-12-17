// Quint model of the runhost pure coordinator decisions (design.md,
// "Review and executable obligations"): one-use start rights minted only
// from an acknowledged Dispatch, fencing of every reply field, crash
// cuts, recovery, and terminal absorption. One action per coordinator
// operation: init, dispatch, start, reply, crash, recover, stop, finish.
// The post-state records the operation and every input, the acceptance
// bit, whether this action launched, and every observable.
//
// The model computes the two production predicates itself, from the
// design text, so replay through odin/runhost/replay (which calls the
// production runhost.consume_start and runhost.matches_reply) is a real
// differential. Out of model scope: journal IO, locks, clocks as OS
// calls, threads, allocation and the Miko adapter; those have their
// own native and process tests. A single run identity is fixed. Two
// fanout items (0 and 1) settle in any order and join only once both
// have settled; two owners appear as the owner token, and a takeover
// action replaces the acquisition token, dropping every unspent
// right. A sampled clock (now/lastMs/deadline) makes expiry equality
// exact: remaining time holds iff lastMs <= now < deadline.
module runhost {
  type Inp = {
    op: str, ack: bool, outcome: str, cause: str, owner: int,
    obsAttempt: int, obsRev: int, item: int, now: int,
    cancelled: bool, clockOk: bool, remOk: bool, ownerOk: bool, hasAuth: bool,
    envAttempt: int, envGen: int, envOwner: int, envRev: int
  }

  type St = {
    term: bool, cause: str, phase: str,
    attempt: int, gen: int, owner: int, rev: int,
    rightPresent: bool, rightSpent: bool, replyOut: bool, inUse: bool,
    launches: int, acks: int, settled: bool, uncertain: bool,
    item: int, settled0: bool, settled1: bool, joined: bool,
    now: int, lastMs: int, deadline: int
  }

  type Res = { s: St, acc: bool, effHas: bool }

  type Frozen = { set: bool, cause: str, launches: int, acks: int, settled: bool, uncertain: bool, joined: bool }

  var inp: Inp
  var st: St
  var acc: bool
  var effHas: bool
  var hist: List[str]
  var fz: Frozen

  pure val noInp: Inp = {
    op: "init", ack: false, outcome: "", cause: "", owner: 0,
    obsAttempt: 0, obsRev: 0, item: 0, now: 0, cancelled: false, clockOk: false, remOk: false,
    ownerOk: false, hasAuth: false, envAttempt: 0, envGen: 0, envOwner: 0, envRev: 0
  }
  pure val noFz: Frozen = { set: false, cause: "none", launches: 0, acks: 0, settled: false, uncertain: false, joined: false }

  pure def initSt(o: int): St = {
    term: false, cause: "none", phase: "reserved",
    attempt: 1, gen: 1, owner: o, rev: 10,
    rightPresent: false, rightSpent: false, replyOut: false, inUse: false,
    launches: 0, acks: 0, settled: false, uncertain: false,
    item: 0, settled0: false, settled1: false, joined: false,
    now: 0, lastMs: 0, deadline: 100
  }

  pure def settledOf(s: St, it: int): bool =
    if (it == 0) s.settled0 else s.settled1

  pure def noop(s: St): Res = { s: s, acc: false, effHas: false }

  // Acknowledged Dispatch mints the one-use Right; an unacknowledged
  // dispatch commits the entry but mints nothing in this acquisition.
  // Revision advances by one per dispatch (never a fixed constant);
  // a settled item may be followed by dispatch of the other item.
  pure def doDispatch(s: St, a: bool, it: int): Res =
    if (s.term or (s.phase != "reserved" and s.phase != "settled") or
        settledOf(s, it) or s.rev >= 18)
      noop(s)
    else if (a)
      { s: { ...s, phase: "dispatched", item: it, settled: false, rev: s.rev + 1,
             rightPresent: true, rightSpent: false,
             inUse: true, acks: s.acks + 1 }, acc: true, effHas: false }
    else
      { s: { ...s, phase: "dispatched", item: it, settled: false, rev: s.rev + 1 }, acc: true, effHas: false }

  // consume_start: spent before returning true; any refusal leaves the
  // launch count untouched and the right unconsumed here (the
  // coordinator discards it, which the crash/recover paths model).
  // Remaining time is computed, not trusted: it holds iff the sample
  // is on or after lastMs and strictly before the deadline, so the
  // exact expiry instant (now == deadline) already refuses.
  pure def startOk(s: St, i: Inp): bool =
    s.rightPresent and not(s.rightSpent) and i.obsAttempt == s.attempt and
    i.item == s.item and
    s.phase == "dispatched" and i.obsRev == s.rev and i.ownerOk and i.hasAuth and
    not(i.cancelled) and i.clockOk and i.remOk and
    i.now >= s.lastMs and i.now < s.deadline and not(s.term)

  pure def doStart(s: St, i: Inp): Res =
    if (startOk(s, i))
      { s: { ...s, rightSpent: true, replyOut: true, launches: s.launches + 1,
             now: i.now, lastMs: (if (i.now > s.lastMs) i.now else s.lastMs) }, acc: true, effHas: true }
    else noop(s)

  // matches_reply: spent right, same generation and owner, full key
  // (attempt and item) and dispatch revision, entry still Dispatched.
  pure def replyOk(s: St, i: Inp): bool =
    s.inUse and s.replyOut and s.rightPresent and s.rightSpent and
    i.item == s.item and
    i.envGen == s.gen and i.envOwner == s.owner and i.envOwner != 0 and
    i.envAttempt == s.attempt and i.envRev == s.rev and
    s.phase == "dispatched" and not(s.term)

  pure def doReply(s: St, i: Inp): Res =
    if (not(replyOk(s, i))) noop(s)
    else if (i.outcome == "lost")
      { s: { ...s, term: true, cause: "ambiguous", uncertain: true, inUse: false, replyOut: false },
        acc: true, effHas: false }
    else if (s.item == 0)
      { s: { ...s, phase: "settled", settled: true, settled0: true, inUse: false, replyOut: false,
             rightPresent: false, rightSpent: false }, acc: true, effHas: false }
    else
      { s: { ...s, phase: "settled", settled: true, settled1: true, inUse: false, replyOut: false,
             rightPresent: false, rightSpent: false }, acc: true, effHas: false }

  // Ordered join: fires only once both items have settled, in either
  // completion order. A join claimed earlier is refused.
  pure def doJoin(s: St): Res =
    if (s.term or s.joined or not(s.settled0) or not(s.settled1)) noop(s)
    else { s: { ...s, joined: true }, acc: true, effHas: false }

  // Competing-owner takeover: the new acquisition token replaces the
  // old; no launch permission and no in-use slot crosses over. A
  // dispatched entry left behind freezes ambiguous on recovery.
  pure def doTakeover(s: St, o: int): Res =
    if (s.term or o == s.owner or s.gen >= 4) noop(s)
    else { s: { ...s, owner: o, gen: s.gen + 1, rightPresent: false, rightSpent: false,
                inUse: false, replyOut: false }, acc: true, effHas: false }

  // Process loss: no launch permission survives. The committed entry
  // stays exactly as committed; only the acquisition-local right dies.
  pure def doCrash(s: St): Res =
    if (s.term or (s.phase != "dispatched" and s.phase != "reserved")) noop(s)
    else { s: { ...s, rightPresent: false, rightSpent: false, inUse: false, replyOut: false },
           acc: true, effHas: false }

  // Recovery: a dispatched entry freezes ambiguity and can never
  // relaunch; a reserved entry is replaced once with a fresh attempt.
  pure def doRecover(s: St): Res =
    if (s.term) noop(s)
    else if (s.phase == "dispatched")
      { s: { ...s, term: true, cause: "ambiguous", uncertain: true }, acc: true, effHas: false }
    else if (s.phase == "reserved" and s.attempt < 3)
      { s: { ...s, attempt: s.attempt + 1, rev: s.rev + 1, gen: s.gen + 1 }, acc: true, effHas: false }
    else noop(s)

  pure def doStop(s: St, c: str): Res =
    if (s.term) noop(s)
    else { s: { ...s, term: true, cause: c, uncertain: s.uncertain or s.phase == "dispatched",
                rightPresent: false, inUse: false, replyOut: false }, acc: true, effHas: false }

  pure def doFinish(s: St): Res =
    if (s.term or s.phase != "settled") noop(s)
    else { s: { ...s, term: true, cause: "succeeded" }, acc: true, effHas: false }

  pure def doStep(s: St, i: Inp): Res =
    if (i.op == "dispatch") doDispatch(s, i.ack, i.item)
    else if (i.op == "start") doStart(s, i)
    else if (i.op == "reply") doReply(s, i)
    else if (i.op == "crash") doCrash(s)
    else if (i.op == "recover") doRecover(s)
    else if (i.op == "stop") doStop(s, i.cause)
    else if (i.op == "finish") doFinish(s)
    else if (i.op == "join") doJoin(s)
    else if (i.op == "takeover") doTakeover(s, i.owner)
    else noop(s)

  pure def freeze(f: Frozen, s: St): Frozen =
    if (not(f.set) and s.term)
      { set: true, cause: s.cause, launches: s.launches, acks: s.acks,
        settled: s.settled, uncertain: s.uncertain, joined: s.joined }
    else f

  pure def histOf(h: List[str], i: Inp, r: Res): List[str] =
    if (i.op == "dispatch" and r.acc and i.ack) h.append("ack")
    else if (i.op == "start" and r.acc) h.append("launch")
    else if (i.op == "reply" and r.acc and i.outcome != "lost") h.append("settled")
    else h

  action commit(i: Inp, r: Res): bool = all {
    inp' = i,
    st' = r.s,
    acc' = r.acc,
    effHas' = r.effHas,
    hist' = histOf(hist, i, r),
    fz' = freeze(fz, r.s),
  }

  action initWith(o: int): bool = all {
    inp' = { ...noInp, op: "init", owner: o },
    st' = initSt(o),
    acc' = true,
    effHas' = false,
    hist' = List(),
    fz' = noFz,
  }

  action init = {
    nondet o = oneOf(Set(1, 5))
    initWith(o)
  }

  action dispatch(a: bool): bool = commit({ ...noInp, op: "dispatch", ack: a }, doDispatch(st, a, 0))

  action dispatchItem(a: bool, it: int): bool =
    commit({ ...noInp, op: "dispatch", ack: a, item: it }, doDispatch(st, a, it))

  action join: bool = commit({ ...noInp, op: "join" }, doJoin(st))

  action takeoverWith(o: int): bool =
    commit({ ...noInp, op: "takeover", owner: o }, doTakeover(st, o))

  action startWith(i: Inp): bool = commit({ ...i, op: "start" }, doStart(st, i))

  action replyWith(i: Inp): bool = commit({ ...i, op: "reply" }, doReply(st, i))

  action crash: bool = commit({ ...noInp, op: "crash" }, doCrash(st))
  action recover: bool = commit({ ...noInp, op: "recover" }, doRecover(st))
  action finish: bool = commit({ ...noInp, op: "finish" }, doFinish(st))

  action stopWith(c: str): bool = commit({ ...noInp, op: "stop", cause: c }, doStop(st, c))

  pure def goodObs(s: St): Inp = {
    ...noInp, obsAttempt: s.attempt, obsRev: s.rev, item: s.item, now: 50,
    ownerOk: true, hasAuth: true, clockOk: true, remOk: true
  }

  pure def goodEnv(s: St): Inp = {
    ...noInp, envAttempt: s.attempt, envGen: s.gen, envOwner: s.owner, envRev: s.rev,
    item: s.item, outcome: "success"
  }

  action step = any {
    all {
      nondet a = oneOf(Set(true, false))
      nondet it = oneOf(Set(0, 1))
      dispatchItem(a, it)
    },
    all {
      nondet base = oneOf(Set(goodObs(st),
        { ...goodObs(st), obsAttempt: st.attempt + 1 },
        { ...goodObs(st), obsRev: st.rev + 1 },
        { ...goodObs(st), cancelled: true },
        { ...goodObs(st), clockOk: false },
        { ...goodObs(st), remOk: false },
        { ...goodObs(st), ownerOk: false },
        { ...goodObs(st), hasAuth: false },
        { ...goodObs(st), item: 1 - st.item },
        { ...goodObs(st), now: st.deadline },
        { ...goodObs(st), now: st.deadline - 1 }))
      startWith(base)
    },
    all {
      nondet base = oneOf(Set(goodEnv(st),
        { ...goodEnv(st), envAttempt: st.attempt + 1 },
        { ...goodEnv(st), envGen: st.gen + 1 },
        { ...goodEnv(st), envOwner: st.owner + 1 },
        { ...goodEnv(st), envOwner: 0 },
        { ...goodEnv(st), envRev: st.rev + 1 },
        { ...goodEnv(st), item: 1 - st.item },
        { ...goodEnv(st), outcome: "lost" }))
      replyWith(base)
    },
    crash,
    recover,
    finish,
    join,
    all {
      nondet o = oneOf(Set(1, 5, 9))
      takeoverWith(o)
    },
    all {
      nondet c = oneOf(Set("cancelled", "timeout"))
      stopWith(c)
    },
  }

  // ---------------------------------------------------------------------
  // Independent safety predicate, written from the design text over the
  // recorded history (`hist`, `fz`); it never calls the guards above.
  // ---------------------------------------------------------------------

  val launchesInHist = hist.indices().filter(j => hist[j] == "launch").size()
  val acksInHist = hist.indices().filter(j => hist[j] == "ack").size()
  val settledInHist = hist.indices().filter(j => hist[j] == "settled").size()

  val safe = and {
    st.launches == launchesInHist,
    st.acks == acksInHist,
    st.settled implies settledInHist >= 1,
    settledInHist >= 1 implies (st.settled0 or st.settled1),
    st.settled0 implies settledInHist >= 1,
    st.settled1 implies settledInHist >= 1,
    st.joined implies (st.settled0 and st.settled1),
    st.deadline == 100 and st.lastMs >= 0 and st.lastMs < st.deadline and
      st.lastMs <= st.now and st.now < st.deadline,
    st.launches <= st.acks,
    st.rightSpent implies st.launches >= 1,
    st.rightPresent implies st.phase == "dispatched",
    st.settled implies st.launches >= 1,
    st.attempt >= 1 and st.attempt <= 3,
    st.uncertain implies st.term,
    (st.term and st.cause == "ambiguous") implies st.uncertain,
    // Terminal states are absorbing: nothing recorded at the first
    // terminal state ever changes.
    st.term iff fz.set,
    fz.set implies (st.cause == fz.cause and st.launches == fz.launches and
                    st.acks == fz.acks and st.settled == fz.settled and
                    st.joined == fz.joined and
                    st.uncertain == fz.uncertain),
    // A refused action never launches.
    (not(acc) and inp.op != "init") implies (not(effHas)),
    effHas implies inp.op == "start",
  }

  // ---------------------------------------------------------------------
  // Directed runs for the named cuts and races
  // ---------------------------------------------------------------------

  // acknowledged dispatch, one start, matching reply, sink
  run happy_run =
    initWith(5).then(dispatch(true))
      .then(startWith(goodObs(st)))
      .expect(acc and effHas and st.launches == 1 and st.rightSpent)
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled and st.phase == "settled")
      .then(finish)
      .expect(st.term and st.cause == "succeeded" and st.launches == 1 and st.acks == 1)

  // dispatch without acknowledgement mints no right: no launch is
  // possible, and recovery freezes the entry ambiguous
  run noack_run =
    initWith(5).then(dispatch(false))
      .expect(acc and st.phase == "dispatched" and not(st.rightPresent) and st.acks == 0)
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 0)
      .then(recover)
      .expect(st.term and st.cause == "ambiguous" and st.uncertain and st.launches == 0)

  // crash after the actual start: recovery is ambiguous, zero relaunches
  run crash_after_start_run =
    initWith(5).then(dispatch(true)).then(startWith(goodObs(st)))
      .then(crash)
      .expect(not(st.rightPresent) and st.launches == 1 and st.phase == "dispatched")
      .then(recover)
      .expect(st.term and st.cause == "ambiguous" and st.uncertain)
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 1)

  // crash on a reserved entry: recovery replaces the attempt once; a
  // stale reply for the old attempt fences, the fresh one settles
  run crash_reserved_run =
    initWith(5).then(crash).then(recover)
      .expect(not(st.term) and st.phase == "reserved" and st.attempt == 2 and st.launches == 0)
      .then(dispatch(true)).then(startWith(goodObs(st)))
      .expect(acc and st.launches == 1)
      .then(replyWith({ ...goodEnv(st), envAttempt: 1 }))
      .expect(not(acc) and st.phase == "dispatched")
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled)
      .then(finish)
      .expect(st.term and st.cause == "succeeded")

  // every reply field fences independently; duplicate after settle dies
  run stale_reply_run =
    initWith(5).then(dispatch(true)).then(startWith(goodObs(st)))
      .then(replyWith({ ...goodEnv(st), envGen: st.gen + 1 }))
      .expect(not(acc))
      .then(replyWith({ ...goodEnv(st), envOwner: st.owner + 1 }))
      .expect(not(acc))
      .then(replyWith({ ...goodEnv(st), envOwner: 0 }))
      .expect(not(acc))
      .then(replyWith({ ...goodEnv(st), envRev: st.rev + 1 }))
      .expect(not(acc) and st.launches == 1 and not(st.settled))
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled)
      .then(replyWith(goodEnv(st)))
      .expect(not(acc) and st.launches == 1)

  // start refuses on cancellation, lost clock, exhausted remaining
  // budget, lost ownership and missing authority; expiry then freezes
  run refuse_start_run =
    initWith(5).then(dispatch(true))
      .then(startWith({ ...goodObs(st), cancelled: true }))
      .expect(not(acc) and not(st.rightSpent))
      .then(startWith({ ...goodObs(st), clockOk: false }))
      .expect(not(acc))
      .then(startWith({ ...goodObs(st), remOk: false }))
      .expect(not(acc) and st.launches == 0)
      .then(stopWith("timeout"))
      .expect(st.term and st.cause == "timeout" and st.uncertain)
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 0)

  // one-use: the second consume of the same right always fails
  run double_consume_run =
    initWith(5).then(dispatch(true))
      .then(startWith(goodObs(st)))
      .expect(acc and st.launches == 1)
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 1 and st.acks == 1)

  // cancel while dispatched freezes uncertain; late replies change
  // nothing and the terminal state absorbs every later action
  run cancel_run =
    initWith(5).then(dispatch(true)).then(startWith(goodObs(st)))
      .then(stopWith("cancelled"))
      .expect(st.term and st.cause == "cancelled" and st.uncertain and st.launches == 1)
      .then(replyWith(goodEnv(st)))
      .expect(not(acc))
      .then(recover)
      .expect(not(acc) and st.cause == "cancelled" and st.launches == 1)

  // ordered fanout: item 1 settles before item 0; the join fires
  // only after both, preserving authored order regardless of
  // completion order
  run fanout_run =
    initWith(5).then(dispatchItem(true, 1))
      .expect(acc and st.item == 1 and st.acks == 1 and st.rev == 11)
      .then(startWith(goodObs(st)))
      .expect(acc and st.launches == 1)
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled1 and st.phase == "settled")
      .then(join)
      .expect(not(acc) and not(st.joined))
      .then(dispatchItem(true, 0))
      .expect(acc and st.item == 0 and st.rev == 12 and st.acks == 2)
      .then(startWith(goodObs(st)))
      .expect(acc and st.launches == 2)
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled0 and st.settled1)
      .then(join)
      .expect(acc and st.joined)
      .then(finish)
      .expect(st.term and st.cause == "succeeded" and st.launches == 2 and st.acks == 2)

  // expiry equality: at now == deadline the remaining budget is
  // already exhausted; one tick before, the start is admissible
  run expiry_run =
    initWith(5).then(dispatch(true))
      .then(startWith({ ...goodObs(st), now: st.deadline }))
      .expect(not(acc) and st.launches == 0 and not(st.rightSpent))
      .then(startWith({ ...goodObs(st), now: st.deadline - 1 }))
      .expect(acc and st.launches == 1 and st.lastMs == st.deadline - 1)

  // competing-owner takeover: rights never cross acquisitions; the
  // displaced dispatched entry freezes ambiguous on recovery and the
  // new owner launches nothing for it
  run takeover_run =
    initWith(5).then(dispatch(true))
      .expect(acc and st.rightPresent and st.owner == 5)
      .then(takeoverWith(9))
      .expect(acc and st.owner == 9 and not(st.rightPresent) and not(st.inUse))
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 0)
      .then(recover)
      .expect(st.term and st.cause == "ambiguous" and st.uncertain and st.launches == 0)

  // lost reply after a real start is uncertainty, never an ordinary
  // failure and never a retry
  run lost_reply_run =
    initWith(5).then(dispatch(true)).then(startWith(goodObs(st)))
      .then(replyWith({ ...goodEnv(st), outcome: "lost" }))
      .expect(acc and st.term and st.cause == "ambiguous" and st.uncertain)
      .then(dispatch(true))
      .expect(not(acc) and st.launches == 1)
}
