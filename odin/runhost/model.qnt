// Quint model of the runhost pure coordinator decisions (design.md,
// "Review and executable obligations"): one-use start rights minted only
// from an acknowledged Dispatch, fencing of every reply field, crash
// cuts, recovery, and terminal absorption. One action per coordinator
// operation: init, dispatch, start, reply, crash, recover, stop, finish,
// join, takeover. The post-state records the operation and every input,
// the acceptance bit, whether this action launched, and every observable.
//
// The model computes the two production predicates itself, from the
// design text, so replay through odin/runhost/replay (which calls the
// production runhost.consume_start and runhost.matches_reply, the
// production fr.remaining_ms expiry check, and the production rs join
// assembly) is a real differential. Out of model scope: journal IO,
// locks, clocks as OS calls, threads, allocation and the Miko adapter;
// those have their own native and process tests. A single run identity
// is fixed. Two fanout items (0 and 1) may be dispatched concurrently,
// settle in any order, and join only once both have settled, producing
// per-item receipts (out0/out1) and the ordered join output in authored
// index order regardless of completion order. Two owners appear as the
// owner token, and a takeover action replaces the acquisition token,
// dropping every unspent right. A sampled clock (now/lastMs/deadline)
// makes expiry equality exact: remaining time holds iff
// lastMs <= now < deadline.
module runhost {
  type Inp = {
    op: str, ack: bool, outcome: str, cause: str, owner: int,
    obsAttempt: int, obsRev: int, item: int, now: int,
    cancelled: bool, clockOk: bool, remOk: bool, ownerOk: bool, hasAuth: bool,
    envAttempt: int, envGen: int, envOwner: int, envRev: int
  }

  type St = {
    term: bool, cause: str, owner: int, revCtr: int, genCtr: int,
    ph0: str, ph1: str, att0: int, att1: int, gen0: int, gen1: int,
    rev0: int, rev1: int,
    rp0: bool, rp1: bool, rsp0: bool, rsp1: bool,
    ro0: bool, ro1: bool, iu0: bool, iu1: bool,
    launches: int, acks: int, settled0: bool, settled1: bool,
    out0: str, out1: str, joined: bool, joinOut: str, uncertain: bool,
    now: int, lastMs: int, deadline: int
  }

  type Res = { s: St, acc: bool, effHas: bool }

  type Frozen = {
    set: bool, cause: str, launches: int, acks: int,
    settled0: bool, settled1: bool, joined: bool, joinOut: str, uncertain: bool
  }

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
  pure val noFz: Frozen = {
    set: false, cause: "none", launches: 0, acks: 0,
    settled0: false, settled1: false, joined: false, joinOut: "", uncertain: false
  }

  pure def initSt(o: int): St = {
    term: false, cause: "none", owner: o, revCtr: 10, genCtr: 1,
    ph0: "reserved", ph1: "none", att0: 1, att1: 1, gen0: 1, gen1: 1,
    rev0: 10, rev1: 10,
    rp0: false, rp1: false, rsp0: false, rsp1: false,
    ro0: false, ro1: false, iu0: false, iu1: false,
    launches: 0, acks: 0, settled0: false, settled1: false,
    out0: "", out1: "", joined: false, joinOut: "", uncertain: false,
    now: 0, lastMs: 0, deadline: 100
  }

  pure def phOf(s: St, it: int): str = if (it == 0) s.ph0 else s.ph1
  pure def attOf(s: St, it: int): int = if (it == 0) s.att0 else s.att1
  pure def genOf(s: St, it: int): int = if (it == 0) s.gen0 else s.gen1
  pure def revOf(s: St, it: int): int = if (it == 0) s.rev0 else s.rev1
  pure def rpOf(s: St, it: int): bool = if (it == 0) s.rp0 else s.rp1
  pure def rspOf(s: St, it: int): bool = if (it == 0) s.rsp0 else s.rsp1
  pure def roOf(s: St, it: int): bool = if (it == 0) s.ro0 else s.ro1
  pure def iuOf(s: St, it: int): bool = if (it == 0) s.iu0 else s.iu1
  pure def settledOf(s: St, it: int): bool =
    if (it == 0) s.settled0 else s.settled1

  pure def noop(s: St): Res = { s: s, acc: false, effHas: false }

  // Acknowledged Dispatch mints the one-use Right for that item; an
  // unacknowledged dispatch commits the entry but mints nothing in this
  // acquisition. Revision advances by one per dispatch (never a fixed
  // constant); the other item may be dispatched concurrently or after
  // this one settles.
  pure def doDispatch(s: St, a: bool, it: int): Res =
    if (s.term or phOf(s, it) == "dispatched" or settledOf(s, it) or
        s.revCtr >= 18 or (it == 0 and s.ph0 != "reserved") or
        (it == 1 and s.ph1 != "none"))
      noop(s)
    else if (it == 0)
      { s: { ...s, ph0: "dispatched", rev0: s.revCtr + 1, revCtr: s.revCtr + 1,
             rp0: a, rsp0: false, ro0: false, iu0: a,
             acks: s.acks + (if (a) 1 else 0) }, acc: true, effHas: false }
    else
      { s: { ...s, ph1: "dispatched", rev1: s.revCtr + 1, revCtr: s.revCtr + 1,
             rp1: a, rsp1: false, ro1: false, iu1: a,
             acks: s.acks + (if (a) 1 else 0) }, acc: true, effHas: false }

  // consume_start: spent before returning true; any refusal leaves the
  // launch count untouched and the right unconsumed here (the
  // coordinator discards it, which the crash/recover paths model).
  // Remaining time is computed, not trusted: it holds iff the sample
  // is on or after lastMs and strictly before the deadline, so the
  // exact expiry instant (now == deadline) already refuses.
  pure def startOk(s: St, i: Inp): bool =
    rpOf(s, i.item) and not(rspOf(s, i.item)) and
    i.obsAttempt == attOf(s, i.item) and i.obsRev == revOf(s, i.item) and
    phOf(s, i.item) == "dispatched" and i.ownerOk and i.hasAuth and
    not(i.cancelled) and i.clockOk and i.remOk and
    i.now >= s.lastMs and i.now < s.deadline and not(s.term)

  pure def doStart(s: St, i: Inp): Res =
    if (not(startOk(s, i))) noop(s)
    else if (i.item == 0)
      { s: { ...s, rsp0: true, ro0: true, launches: s.launches + 1,
             now: i.now,
             lastMs: (if (i.now > s.lastMs) i.now else s.lastMs) },
        acc: true, effHas: true }
    else
      { s: { ...s, rsp1: true, ro1: true, launches: s.launches + 1,
             now: i.now,
             lastMs: (if (i.now > s.lastMs) i.now else s.lastMs) },
        acc: true, effHas: true }

  // matches_reply: spent right, same generation and owner, full key
  // (attempt and item) and dispatch revision, entry still Dispatched.
  pure def replyOk(s: St, i: Inp): bool =
    iuOf(s, i.item) and roOf(s, i.item) and rpOf(s, i.item) and rspOf(s, i.item) and
    i.envGen == genOf(s, i.item) and i.envOwner == s.owner and i.envOwner != 0 and
    i.envAttempt == attOf(s, i.item) and i.envRev == revOf(s, i.item) and
    phOf(s, i.item) == "dispatched" and not(s.term)

  pure def doReply(s: St, i: Inp): Res =
    if (not(replyOk(s, i))) noop(s)
    else if (i.outcome == "lost") {
      if (i.item == 0)
        { s: { ...s, term: true, cause: "ambiguous", uncertain: true,
               iu0: false, ro0: false }, acc: true, effHas: false }
      else
        { s: { ...s, term: true, cause: "ambiguous", uncertain: true,
               iu1: false, ro1: false }, acc: true, effHas: false }
    } else if (i.item == 0)
      { s: { ...s, ph0: "settled", settled0: true, out0: "left",
             rp0: false, rsp0: false, ro0: false, iu0: false },
        acc: true, effHas: false }
    else
      { s: { ...s, ph1: "settled", settled1: true, out1: "right",
             rp1: false, rsp1: false, ro1: false, iu1: false },
        acc: true, effHas: false }

  // Ordered join: fires only once both items have settled, in either
  // completion order, and its output is the authored-order array of the
  // per-item receipts. A join claimed earlier is refused.
  pure def doJoin(s: St): Res =
    if (s.term or s.joined or not(s.settled0) or not(s.settled1)) noop(s)
    else { s: { ...s, joined: true, joinOut: "left,right" },
           acc: true, effHas: false }

  // Competing-owner takeover: the new acquisition token replaces the
  // old; no launch permission and no in-use slot crosses over. A
  // dispatched entry left behind freezes ambiguous on recovery.
  pure def doTakeover(s: St, o: int): Res =
    if (s.term or o == s.owner or s.genCtr >= 4) noop(s)
    else { s: { ...s, owner: o, genCtr: s.genCtr + 1,
                gen0: s.genCtr + 1, gen1: s.genCtr + 1,
                rp0: false, rp1: false, rsp0: false, rsp1: false,
                ro0: false, ro1: false, iu0: false, iu1: false },
           acc: true, effHas: false }

  // Process loss: no launch permission survives. The committed entries
  // stay exactly as committed; only acquisition-local rights die.
  pure def doCrash(s: St): Res =
    if (s.term or (s.ph0 != "dispatched" and s.ph0 != "reserved" and
                   s.ph1 != "dispatched"))
      noop(s)
    else { s: { ...s, rp0: false, rp1: false, rsp0: false, rsp1: false,
                ro0: false, ro1: false, iu0: false, iu1: false },
           acc: true, effHas: false }

  // Recovery: any dispatched entry freezes ambiguity and can never
  // relaunch; a reserved entry is replaced once with a fresh attempt.
  pure def doRecover(s: St): Res =
    if (s.term) noop(s)
    else if (s.ph0 == "dispatched" or s.ph1 == "dispatched")
      { s: { ...s, term: true, cause: "ambiguous", uncertain: true },
        acc: true, effHas: false }
    else if (s.ph0 == "reserved" and s.att0 < 3)
      { s: { ...s, att0: s.att0 + 1, revCtr: s.revCtr + 1, rev0: s.revCtr + 1,
             genCtr: s.genCtr + 1, gen0: s.genCtr + 1 },
        acc: true, effHas: false }
    else noop(s)

  pure def doStop(s: St, c: str): Res =
    if (s.term) noop(s)
    else { s: { ...s, term: true, cause: c,
                uncertain: s.uncertain or s.ph0 == "dispatched" or
                           s.ph1 == "dispatched",
                rp0: false, rp1: false,
                ro0: false, ro1: false, iu0: false, iu1: false },
           acc: true, effHas: false }

  pure def doFinish(s: St): Res =
    if (s.term or not(s.settled0) or (s.ph1 != "none" and not(s.settled1)))
      noop(s)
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
        settled0: s.settled0, settled1: s.settled1, joined: s.joined,
        joinOut: s.joinOut, uncertain: s.uncertain }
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

  pure def goodObsFor(s: St, it: int): Inp = {
    ...noInp, obsAttempt: attOf(s, it), obsRev: revOf(s, it), item: it, now: 50,
    ownerOk: true, hasAuth: true, clockOk: true, remOk: true
  }

  pure def goodObs(s: St): Inp = goodObsFor(s, 0)

  pure def goodEnvFor(s: St, it: int): Inp = {
    ...noInp, envAttempt: attOf(s, it), envGen: genOf(s, it),
    envOwner: s.owner, envRev: revOf(s, it), item: it, outcome: "success"
  }

  pure def goodEnv(s: St): Inp = goodEnvFor(s, 0)

  action step = any {
    all {
      nondet a = oneOf(Set(true, false))
      nondet it = oneOf(Set(0, 1))
      dispatchItem(a, it)
    },
    all {
      nondet base = oneOf(Set(goodObsFor(st, 0), goodObsFor(st, 1),
        { ...goodObsFor(st, 0), obsAttempt: attOf(st, 0) + 1 },
        { ...goodObsFor(st, 0), obsRev: revOf(st, 0) + 1 },
        { ...goodObsFor(st, 1), obsRev: revOf(st, 1) + 1 },
        { ...goodObsFor(st, 0), cancelled: true },
        { ...goodObsFor(st, 0), clockOk: false },
        { ...goodObsFor(st, 0), remOk: false },
        { ...goodObsFor(st, 0), ownerOk: false },
        { ...goodObsFor(st, 0), hasAuth: false },
        { ...goodObsFor(st, 1), now: st.deadline },
        { ...goodObsFor(st, 0), now: st.deadline - 1 },
        { ...goodObsFor(st, 1), now: st.deadline - 1 }))
      startWith(base)
    },
    all {
      nondet base = oneOf(Set(goodEnvFor(st, 0), goodEnvFor(st, 1),
        { ...goodEnvFor(st, 0), envAttempt: attOf(st, 0) + 1 },
        { ...goodEnvFor(st, 0), envGen: genOf(st, 0) + 1 },
        { ...goodEnvFor(st, 0), envOwner: st.owner + 1 },
        { ...goodEnvFor(st, 0), envOwner: 0 },
        { ...goodEnvFor(st, 0), envRev: revOf(st, 0) + 1 },
        { ...goodEnvFor(st, 0), item: 1 },
        { ...goodEnvFor(st, 0), outcome: "lost" },
        { ...goodEnvFor(st, 1), outcome: "lost" }))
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
    st.settled0 implies settledInHist >= 1,
    st.settled1 implies settledInHist >= 1,
    (st.settled0 or st.settled1) implies st.launches >= 1,
    st.settled0 implies st.out0 == "left",
    st.settled1 implies st.out1 == "right",
    st.out0 != "" implies st.settled0,
    st.out1 != "" implies st.settled1,
    st.joined implies (st.settled0 and st.settled1 and
                       st.joinOut == "left,right"),
    st.joinOut != "" implies st.joined,
    st.deadline == 100 and st.lastMs >= 0 and st.lastMs < st.deadline and
      st.lastMs <= st.now and st.now < st.deadline,
    st.launches <= st.acks,
    (st.rsp0 or st.rsp1) implies st.launches >= 1,
    st.rp0 implies st.ph0 == "dispatched",
    st.rp1 implies st.ph1 == "dispatched",
    st.att0 >= 1 and st.att0 <= 3 and st.att1 == 1,
    st.uncertain implies st.term,
    (st.term and st.cause == "ambiguous") implies st.uncertain,
    // Terminal states are absorbing: nothing recorded at the first
    // terminal state ever changes.
    st.term iff fz.set,
    fz.set implies (st.cause == fz.cause and st.launches == fz.launches and
                    st.acks == fz.acks and st.settled0 == fz.settled0 and
                    st.settled1 == fz.settled1 and st.joined == fz.joined and
                    st.joinOut == fz.joinOut and st.uncertain == fz.uncertain),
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
      .expect(acc and effHas and st.launches == 1 and st.rsp0)
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled0 and st.ph0 == "settled" and st.out0 == "left")
      .then(finish)
      .expect(st.term and st.cause == "succeeded" and st.launches == 1 and st.acks == 1)

  // dispatch without acknowledgement mints no right: no launch is
  // possible, and recovery freezes the entry ambiguous
  run noack_run =
    initWith(5).then(dispatch(false))
      .expect(acc and st.ph0 == "dispatched" and not(st.rp0) and st.acks == 0)
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 0)
      .then(recover)
      .expect(st.term and st.cause == "ambiguous" and st.uncertain and st.launches == 0)

  // crash after the actual start: recovery is ambiguous, zero relaunches
  run crash_after_start_run =
    initWith(5).then(dispatch(true)).then(startWith(goodObs(st)))
      .then(crash)
      .expect(not(st.rp0) and st.launches == 1 and st.ph0 == "dispatched")
      .then(recover)
      .expect(st.term and st.cause == "ambiguous" and st.uncertain)
      .then(startWith(goodObs(st)))
      .expect(not(acc) and st.launches == 1)

  // crash on a reserved entry: recovery replaces the attempt once; a
  // stale reply for the old attempt fences, the fresh one settles
  run crash_reserved_run =
    initWith(5).then(crash).then(recover)
      .expect(not(st.term) and st.ph0 == "reserved" and st.att0 == 2 and st.launches == 0)
      .then(dispatch(true)).then(startWith(goodObs(st)))
      .expect(acc and st.launches == 1)
      .then(replyWith({ ...goodEnv(st), envAttempt: 1 }))
      .expect(not(acc) and st.ph0 == "dispatched")
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled0)
      .then(finish)
      .expect(st.term and st.cause == "succeeded")

  // every reply field fences independently; duplicate after settle dies
  run stale_reply_run =
    initWith(5).then(dispatch(true)).then(startWith(goodObs(st)))
      .then(replyWith({ ...goodEnv(st), envGen: st.gen0 + 1 }))
      .expect(not(acc))
      .then(replyWith({ ...goodEnv(st), envOwner: st.owner + 1 }))
      .expect(not(acc))
      .then(replyWith({ ...goodEnv(st), envOwner: 0 }))
      .expect(not(acc))
      .then(replyWith({ ...goodEnv(st), envRev: st.rev0 + 1 }))
      .expect(not(acc) and st.launches == 1 and not(st.settled0))
      .then(replyWith(goodEnv(st)))
      .expect(acc and st.settled0)
      .then(replyWith(goodEnv(st)))
      .expect(not(acc) and st.launches == 1)

  // start refuses on cancellation, lost clock, exhausted remaining
  // budget, lost ownership and missing authority; expiry then freezes
  run refuse_start_run =
    initWith(5).then(dispatch(true))
      .then(startWith({ ...goodObs(st), cancelled: true }))
      .expect(not(acc) and not(st.rsp0))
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
      .expect(acc and st.ph1 == "dispatched" and st.acks == 1 and st.rev1 == 11)
      .then(startWith(goodObsFor(st, 1)))
      .expect(acc and st.launches == 1)
      .then(replyWith(goodEnvFor(st, 1)))
      .expect(acc and st.settled1 and st.ph1 == "settled" and st.out1 == "right")
      .then(join)
      .expect(not(acc) and not(st.joined))
      .then(dispatchItem(true, 0))
      .expect(acc and st.ph0 == "dispatched" and st.rev0 == 12 and st.acks == 2)
      .then(startWith(goodObsFor(st, 0)))
      .expect(acc and st.launches == 2)
      .then(replyWith(goodEnvFor(st, 0)))
      .expect(acc and st.settled0 and st.settled1 and st.out0 == "left")
      .then(join)
      .expect(acc and st.joined and st.joinOut == "left,right")
      .then(finish)
      .expect(st.term and st.cause == "succeeded" and st.launches == 2 and st.acks == 2)

  // concurrent fanout: both items dispatched and started before either
  // settles; the later item settles first, receipts stay indexed, and
  // the join output remains in authored order
  run fanout_overlap_run =
    initWith(5).then(dispatch(true))
      .then(dispatchItem(true, 1))
      .expect(acc and st.ph0 == "dispatched" and st.ph1 == "dispatched" and
              st.acks == 2 and st.rp0 and st.rp1)
      .then(startWith(goodObsFor(st, 0)))
      .expect(acc and st.launches == 1 and st.rsp0)
      .then(startWith(goodObsFor(st, 1)))
      .expect(acc and st.launches == 2 and st.rsp1)
      .then(replyWith(goodEnvFor(st, 1)))
      .expect(acc and st.settled1 and st.ph0 == "dispatched" and st.out1 == "right")
      .then(join)
      .expect(not(acc) and not(st.joined))
      .then(replyWith(goodEnvFor(st, 0)))
      .expect(acc and st.settled0 and st.out0 == "left" and st.out1 == "right")
      .then(join)
      .expect(acc and st.joined and st.joinOut == "left,right")
      .then(finish)
      .expect(st.term and st.cause == "succeeded" and st.launches == 2 and st.acks == 2)

  // expiry equality: at now == deadline the remaining budget is
  // already exhausted; one tick before, the start is admissible
  run expiry_run =
    initWith(5).then(dispatch(true))
      .then(startWith({ ...goodObs(st), now: st.deadline }))
      .expect(not(acc) and st.launches == 0 and not(st.rsp0))
      .then(startWith({ ...goodObs(st), now: st.deadline - 1 }))
      .expect(acc and st.launches == 1 and st.lastMs == st.deadline - 1)

  // competing-owner takeover: rights never cross acquisitions; the
  // displaced dispatched entry freezes ambiguous on recovery and the
  // new owner launches nothing for it
  run takeover_run =
    initWith(5).then(dispatch(true))
      .expect(acc and st.rp0 and st.owner == 5)
      .then(takeoverWith(9))
      .expect(acc and st.owner == 9 and not(st.rp0) and not(st.rp1) and not(st.iu0))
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
