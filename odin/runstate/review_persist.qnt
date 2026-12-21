// Independent model of the durable review decisions of runstate. It is written
// from docs/migration/noko-review-persist.md and not from the Odin source. Each
// state holds the observables the replay compares, so every field is an integer.
// Flags are 0 or 1. A tree, proof or finding set is a small identifier and zero
// means absent. Cause codes follow the journal. 1 succeeded, 2 failed, 3 step
// limit, 4 timeout, 5 cancelled, 7 ambiguous. A closed receipt is 1 success,
// 2 failure, 3 unlaunched or 4 uncertain.
module review_persist {
  type State = {
    limit: int, used: int, rev: int, claim: int, content: int, pending: int,
    gv: int, ga: int, accepted: int, visits: int, streak: int, prev: int, cstop: int, stop: int,
    live: int, lclaim: int, lserial: int, lattempt: int, high: int,
    vp: int, vtree: int, vproof: int, ap: int, aproof: int, tree: int,
    cause: int, uncertain: int, published: int, closed: int, succ: int
  }
  type Input = {
    op: str, limit: int, rev: int, serial: int, attempt: int, krole: int, claim: int, content: int,
    verdict: str, outcome: str, tree: int, proof: int, fs: int, ord: int
  }
  type Effect = { issued: int, closed: int }
  type Out = { st: State, status: str, fx: Effect }

  var st: State
  var inp: Input
  var status: str
  var fx: Effect

  pure val blank: Input = {
    op: "init", limit: 0, rev: 0, serial: 0, attempt: 0, krole: 0, claim: 0, content: 0,
    verdict: "", outcome: "", tree: 0, proof: 0, fs: 0, ord: 0
  }
  pure val noFx: Effect = { issued: 0, closed: 0 }

  pure def initial(l: int): State = {
    limit: l, used: 0, rev: 1, claim: 1, content: 0, pending: 0,
    gv: 0, ga: 0, accepted: 0, visits: 0, streak: 0, prev: 0, cstop: 0, stop: 0,
    live: 0, lclaim: 0, lserial: 0, lattempt: 0, high: 0,
    vp: 0, vtree: 0, vproof: 0, ap: 0, aproof: 0, tree: 0,
    cause: 0, uncertain: 0, published: 0, closed: 0, succ: 0
  }

  pure def flag(c: bool): int = if (c) 1 else 0
  pure def hold(s: State, why: str): Out = { st: s, status: why, fx: noFx }
  // A prepared record advances the journal revision by one.
  pure def done(s: State, issued: int, closed: int): Out =
    { st: { ...s, rev: s.rev + 1 }, status: "Prepared", fx: { issued: issued, closed: closed } }
  pure def kindOf(live: int): int = if (live == 2) 4 else if (live == 1) 3 else 0

  // Freeze closes a live ticket. Only a dispatched effect becomes uncertain.
  pure def freeze(s: State, c: int): State =
    { ...s, cause: c, live: 0, lclaim: 0, lserial: 0, lattempt: 0,
      uncertain: if (s.live == 2) 1 else s.uncertain,
      closed: if (s.live != 0) s.closed + 1 else s.closed }
  pure def closeOk(s: State): State =
    { ...s, live: 0, lclaim: 0, lserial: 0, lattempt: 0, closed: s.closed + 1, succ: s.succ + 1 }
  pure def wipe(s: State): State =
    { ...s, gv: 0, ga: 0, vp: 0, vtree: 0, vproof: 0, ap: 0, aproof: 0 }
  pure def causeOf(o: str): int = if (o == "failed") 2 else if (o == "timeout") 4 else 5

  // Convergence. Cap has priority over repeat. Four visits and two equal sets.
  pure def stopKind(v: int, k: int): int = if (v >= 4) 1 else if (k >= 2) 2 else 0
  pure def streakAfter(s: State, f: int): int =
    if (s.prev == f and s.prev != 0) s.streak + 1 else 1
  pure def kindName(k: int): str = if (k == 0) "Repair" else if (k == 1) "Stop_Cap" else "Stop_Repeat"

  pure def keyed(s: State, i: Input, phase: int): bool =
    s.live == phase and i.serial == s.lserial and i.attempt == s.lattempt and i.krole == s.pending

  pure def evOk(s: State, i: Input): bool =
    if (s.pending == 0)
      (i.verdict == "pass" and i.fs == 0 and i.tree != 0 and i.proof != 0 and (s.tree == 0 or i.tree == s.tree))
    else if (s.pending == 1)
      (s.vp == 1 and i.tree == s.vtree and i.proof == s.vproof and
        ((i.verdict == "pass" and i.fs == 0) or (i.verdict == "reject" and i.fs != 0)))
    else if (s.pending == 2)
      (i.verdict == "repair" and i.fs == 0 and i.tree != 0 and i.proof == 0)
    else
      (i.verdict == "accept" and i.fs == 0 and s.vp == 1 and s.ap == 1 and i.tree == s.vtree and i.proof == s.vproof)

  // A committed blocking rejection. The stop kind decides the cause and stop.
  pure def rejected(s: State, f: int): Out =
    done({ ...wipe(closeOk(s)), pending: 2, visits: s.visits + 1, streak: streakAfter(s, f), prev: f,
           cstop: flag(stopKind(s.visits + 1, streakAfter(s, f)) != 0),
           stop: stopKind(s.visits + 1, streakAfter(s, f)),
           cause: if (stopKind(s.visits + 1, streakAfter(s, f)) != 0) 2 else s.cause }, 0, 1)

  pure def succeed(s: State, i: Input): Out =
    if (not(evOk(s, i))) hold(s, "Invalid")
    else if (s.pending == 0)
      done({ ...closeOk(s), gv: 1, pending: 1, vp: 1, vtree: i.tree, vproof: i.proof, tree: i.tree }, 0, 1)
    else if (s.pending == 1 and i.verdict == "pass")
      if (s.cstop == 1) hold(s, "Invalid")
      else done({ ...closeOk(s), ga: 1, ap: 1, aproof: s.vproof, pending: 3, streak: 0, prev: 0 }, 0, 1)
    else if (s.pending == 1)
      if (s.cstop == 1) hold(s, "Invalid") else rejected(s, i.fs)
    else if (s.pending == 2)
      done({ ...closeOk(s), content: s.content + 1, pending: 0, tree: i.tree }, 0, 1)
    else
      done({ ...closeOk(s), accepted: 1, cause: 1, published: 1 }, 0, 1)

  pure def complete(s: State, i: Input): Out =
    if (not(keyed(s, i, 2)) or i.claim != s.claim or s.lclaim != s.claim or i.content != s.content)
      hold(s, "Stale")
    else if (i.outcome == "ok") succeed(s, i)
    else if (i.outcome == "lost") done(freeze(s, 7), 0, 4)
    else done(freeze(wipe({ ...s, live: 0, lclaim: 0, lserial: 0, lattempt: 0, closed: s.closed + 1 }), causeOf(i.outcome)), 0, 2)

  pure def reserve(s: State): Out =
    if (s.live != 0) hold(s, "Idle")
    else if (s.used < s.limit)
      done({ ...s, used: s.used + 1, high: s.high + 1, live: 1, lclaim: s.claim,
             lserial: s.used + 1, lattempt: s.high + 1 }, s.high + 1, 0)
    else done(freeze(s, 3), 0, 0)

  pure def dispatch(s: State, i: Input): Out =
    if (keyed(s, i, 1) and i.claim == s.claim and s.lclaim == s.claim) done({ ...s, live: 2 }, 0, 0)
    else hold(s, "Stale")

  pure def recover(s: State): Out =
    if (s.live == 0) hold(s, "Idle")
    else if (s.live == 2) done(freeze(s, 7), 0, 4)
    else done({ ...s, high: s.high + 1, lattempt: s.high + 1, lclaim: s.claim }, s.high + 1, 0)

  pure def invalidate(s: State, i: Input): Out =
    if (i.tree == 0 or s.tree == 0 or i.tree == s.tree) hold(s, "Invalid")
    else done({ ...wipe(freeze(s, 2)), stop: 3 }, 0, kindOf(s.live))

  // A modeled skip consumes a visit and keeps the streak. It bypasses prepare.
  pure def skip(s: State): Out =
    if (s.cstop == 1) hold(s, "Rejected_State")
    else hold({ ...s, visits: s.visits + 1, cstop: flag(stopKind(s.visits + 1, s.streak) != 0) },
              kindName(stopKind(s.visits + 1, s.streak)))

  pure def decide(s: State, i: Input): Out =
    if (i.op == "skip") skip(s)
    else if (i.rev != s.rev) hold(s, "Rejected_Revision")
    else if (s.cause != 0) hold(s, "Frozen")
    else if (i.op == "claim") done({ ...s, claim: s.claim + 1 }, 0, 0)
    else if (i.op == "reserve") reserve(s)
    else if (i.op == "dispatch") dispatch(s, i)
    else if (i.op == "complete") complete(s, i)
    else if (i.op == "cancel") done(freeze(s, 5), 0, kindOf(s.live))
    else if (i.op == "recover") recover(s)
    else if (i.op == "invalidate") invalidate(s, i)
    else hold(s, "Idle")

  action apply(i: Input): bool = all {
    st' = decide(st, i).st,
    inp' = i,
    status' = decide(st, i).status,
    fx' = decide(st, i).fx,
  }
  action begin(l: int): bool = all {
    st' = initial(l),
    inp' = { ...blank, op: "init", limit: l },
    status' = "Created",
    fx' = noFx,
  }
  action init = { nondet l = oneOf(3.to(8)); begin(l) }

  // Inputs that follow the live ticket. The stale variants below break one field.
  action plain(o: str): bool = apply({ ...blank, op: o, rev: st.rev })
  action reserveA: bool = plain("reserve")
  action claimA: bool = plain("claim")
  action recoverA: bool = plain("recover")
  action cancelA: bool = plain("cancel")
  action pollA: bool = plain("poll")
  action skipA: bool = plain("skip")
  action dispatchKey(n: int, a: int, r: int, c: int): bool =
    apply({ ...blank, op: "dispatch", rev: st.rev, serial: n, attempt: a, krole: r, claim: c })
  action dispatchA: bool = dispatchKey(st.lserial, st.lattempt, st.pending, st.claim)
  action completeKey(n: int, a: int, r: int, c: int, k: int, v: str, o: str, t: int, p: int, f: int, d: int): bool =
    apply({ ...blank, op: "complete", rev: st.rev, serial: n, attempt: a, krole: r, claim: c, content: k,
            verdict: v, outcome: o, tree: t, proof: p, fs: f, ord: d })
  action completeA(v: str, t: int, p: int, f: int, d: int): bool =
    completeKey(st.lserial, st.lattempt, st.pending, st.claim, st.content, v, "ok", t, p, f, d)
  action faultA(o: str): bool =
    completeKey(st.lserial, st.lattempt, st.pending, st.claim, st.content, "", o, 0, 0, 0, 0)
  action invalidateA(t: int): bool = apply({ ...blank, op: "invalidate", rev: st.rev, tree: t })
  action staleRevA: bool = apply({ ...blank, op: "reserve", rev: st.rev + 1 })

  action rolePass(t: int, p: int): bool = reserveA.then(dispatchA).then(completeA("pass", t, p, 0, 0))
  action roleReject(t: int, p: int, f: int, d: int): bool =
    reserveA.then(dispatchA).then(completeA("reject", t, p, f, d))
  action roleRepair(t: int): bool = reserveA.then(dispatchA).then(completeA("repair", t, 0, 0, 0))
  action roleAccept(t: int, p: int): bool = reserveA.then(dispatchA).then(completeA("accept", t, p, 0, 0))

  // Random exploration weights forward progress and keeps stops rare.
  action goodVerify = all {
    st.live == 2, st.pending == 0,
    { nondet t = oneOf(if (st.tree == 0) 1.to(3) else Set(st.tree))
      nondet p = oneOf(1.to(3))
      completeA("pass", t, p, 0, 0) },
  }
  action goodReview = all {
    st.live == 2, st.pending == 1,
    { nondet v = oneOf(Set("pass", "reject"))
      nondet f = oneOf(1.to(3))
      nondet d = oneOf(0.to(1))
      completeA(v, st.vtree, st.vproof, if (v == "pass") 0 else f, d) },
  }
  action goodRepair = all {
    st.live == 2, st.pending == 2,
    { nondet t = oneOf(1.to(3)); completeA("repair", t, 0, 0, 0) },
  }
  action goodAccept = all { st.live == 2, st.pending == 3, completeA("accept", st.vtree, st.vproof, 0, 0) }
  action forward = any { reserveA, dispatchA, goodVerify, goodReview, goodRepair, goodAccept }

  action fuzzComplete = {
    nondet n = oneOf(Set(st.lserial, st.lserial + 1))
    nondet a = oneOf(Set(st.lattempt, st.lattempt + 1))
    nondet r = oneOf(0.to(3))
    nondet c = oneOf(Set(st.claim, st.claim + 1))
    nondet k = oneOf(Set(st.content, st.content + 1))
    nondet v = oneOf(Set("pass", "reject", "repair", "accept", "invalid"))
    nondet t = oneOf(0.to(3))
    nondet p = oneOf(0.to(3))
    nondet f = oneOf(0.to(3))
    nondet d = oneOf(0.to(1))
    completeKey(n, a, r, c, k, v, "ok", t, p, f, d)
  }
  action fuzzDispatch = {
    nondet n = oneOf(Set(st.lserial, st.lserial + 1))
    nondet a = oneOf(Set(st.lattempt, st.lattempt + 1))
    nondet c = oneOf(Set(st.claim, st.claim + 1))
    dispatchKey(n, a, st.pending, c)
  }
  action quietRare = any {
    claimA, recoverA, pollA, skipA, staleRevA, fuzzComplete, fuzzDispatch,
    { nondet t = oneOf(0.to(3)); invalidateA(t) },
  }
  action stopRare = any {
    cancelA, faultA("failed"), faultA("timeout"), faultA("cancelled"), faultA("lost"),
  }
  action step = any {
    forward, forward, forward, forward, forward, forward, forward, forward,
    quietRare, quietRare, quietRare, stopRare,
  }

  val safe = and {
    st.used >= 0, st.used <= st.limit, st.closed <= st.used, st.succ <= st.closed,
    st.published <= 1, st.accepted == st.published,
    st.published == 1 implies (st.cause == 1 and st.gv == 1 and st.ga == 1 and st.uncertain == 0 and
      st.live == 0 and st.pending == 3 and st.succ >= 1 and st.vtree != 0),
    st.uncertain <= 1, st.uncertain == 1 implies (st.live == 0 and st.cause != 0),
    st.ga == 1 implies st.gv == 1,
    st.visits <= 4, st.streak <= 2, st.streak <= st.visits,
    st.stop == 1 implies st.visits == 4,
    st.stop == 2 implies st.streak == 2,
    st.claim >= 1, st.live != 0 implies st.cause == 0,
  }

  // Directed witnesses. Each is replayed through the public production decisions.
  // Six starts, one reject and repair, and one sink.
  run route_run = begin(6).then(rolePass(1, 1)).then(roleReject(1, 1, 1, 0)).then(roleRepair(2))
    .then(rolePass(2, 2)).then(rolePass(2, 2)).then(roleAccept(2, 2))
    .expect(st.published == 1 and st.cause == 1 and st.used == 6 and st.succ == 6 and st.closed == 6 and
            st.uncertain == 0 and st.content == 1)

  // Reopen never resets the budget. One short stops before Accept.
  run budget_run = begin(5).then(rolePass(1, 1)).then(claimA)
    .expect(st.used == 1 and st.claim == 2)
    .then(recoverA).then(roleReject(1, 1, 1, 0)).then(roleRepair(2))
    .then(rolePass(2, 2)).then(rolePass(2, 2))
    .expect(st.used == 5 and st.pending == 3)
    .then(reserveA).expect(st.cause == 3 and st.published == 0 and st.used == 5)
    .then(reserveA).expect(status == "Frozen")

  // Rejection drops the proofs and a stale proof is refused later.
  run stale_proof_run = begin(7).then(rolePass(1, 1)).then(roleReject(1, 1, 1, 0))
    .expect(st.vp == 0 and st.ap == 0 and st.vproof == 0 and st.gv == 0)
    .then(roleRepair(2)).then(rolePass(2, 2))
    .then(reserveA).then(dispatchA).then(completeA("pass", 1, 1, 0, 0))
    .expect(status == "Invalid" and st.pending == 1 and st.live == 2)
    .then(completeA("pass", 2, 2, 0, 0)).expect(st.ga == 1)
    .then(reserveA).then(dispatchA).then(completeA("accept", 2, 1, 0, 0))
    .expect(status == "Invalid" and st.published == 0)
    .then(completeA("accept", 2, 2, 0, 0)).expect(st.published == 1)

  // Equal sets in another display order extend the streak and stop as a repeat.
  run findings_run = begin(7).then(rolePass(1, 1)).then(roleReject(1, 1, 1, 0)).then(roleRepair(2))
    .then(rolePass(2, 2)).then(roleReject(2, 2, 1, 1))
    .expect(st.streak == 2 and st.stop == 2 and st.cause == 2 and st.visits == 2)

  // The fourth rejection meets the cap and the repeat bound together. Cap wins.
  run cap_run = begin(12).then(rolePass(1, 1)).then(roleReject(1, 1, 1, 0)).then(roleRepair(2))
    .then(rolePass(2, 2)).then(roleReject(2, 2, 2, 0)).then(roleRepair(3))
    .then(rolePass(3, 3)).then(roleReject(3, 3, 3, 0)).then(roleRepair(4))
    .then(rolePass(4, 4)).then(roleReject(4, 4, 3, 1))
    .expect(st.stop == 1 and st.visits == 4 and st.streak == 2 and st.cause == 2)

  // A second reply to a consumed ticket changes nothing.
  run double_run = begin(6).then(reserveA).then(dispatchA).then(completeA("pass", 1, 1, 0, 0))
    .then(completeKey(1, 1, 0, 1, 0, "pass", "ok", 1, 1, 0, 0))
    .expect(status == "Stale" and st.succ == 1 and st.closed == 1 and st.live == 0)

  // A reply from an older generation or a fenced attempt changes nothing.
  run owner_run = begin(6).then(reserveA).then(claimA)
    .expect(st.claim == 2 and st.lclaim == 1)
    .then(dispatchKey(1, 1, 0, 1)).expect(status == "Stale" and st.live == 1)
    .then(dispatchKey(1, 1, 0, 2)).expect(status == "Stale" and st.live == 1)
    .then(recoverA).expect(st.lattempt == 2 and st.lclaim == 2)
    .then(dispatchKey(1, 1, 0, 2)).expect(status == "Stale")
    .then(dispatchA).expect(st.live == 2)
    .then(completeA("pass", 1, 1, 0, 0)).expect(st.pending == 1 and st.vp == 1)

  // A dispatched effect without a receipt is uncertain and is never relaunched.
  run uncertain_run = begin(6).then(reserveA).then(dispatchA).then(claimA).then(recoverA)
    .expect(st.cause == 7 and st.uncertain == 1 and st.closed == 1)
    .then(reserveA).expect(status == "Frozen")
    .then(recoverA).expect(status == "Frozen" and st.used == 1)

  // A skip consumes a visit and does not extend the streak.
  run skip_run = begin(7).then(rolePass(1, 1)).then(roleReject(1, 1, 1, 0)).then(skipA)
    .expect(status == "Repair" and st.visits == 2 and st.streak == 1)
    .then(skipA).then(skipA)
    .expect(status == "Stop_Cap" and st.cstop == 1 and st.visits == 4)
    .then(skipA).expect(status == "Rejected_State")

  run revision_run = begin(4).then(staleRevA)
    .expect(status == "Rejected_Revision" and st.used == 0 and st.rev == 1)
    .then(reserveA).expect(st.used == 1)

  run cancel_run = begin(5).then(reserveA).then(dispatchA).then(cancelA)
    .expect(st.cause == 5 and st.uncertain == 1 and st.closed == 1)
    .then(claimA).expect(status == "Frozen" and st.claim == 1)

  run unlaunched_run = begin(5).then(reserveA).then(cancelA)
    .expect(st.cause == 5 and st.uncertain == 0 and st.closed == 1)

  run lost_run = begin(5).then(reserveA).then(dispatchA).then(faultA("lost"))
    .expect(st.cause == 7 and st.uncertain == 1 and st.published == 0)

  run fail_run = begin(5).then(rolePass(1, 1)).then(reserveA).then(dispatchA).then(faultA("failed"))
    .expect(st.cause == 2 and st.vp == 0 and st.gv == 0 and st.uncertain == 0 and st.closed == 2 and st.published == 0)

  run timeout_run = begin(5).then(reserveA).then(dispatchA).then(faultA("timeout"))
    .expect(st.cause == 4 and st.uncertain == 0 and st.closed == 1)

  run invalidate_run = begin(5).then(invalidateA(1)).expect(status == "Invalid")
    .then(rolePass(1, 1)).then(invalidateA(1)).expect(status == "Invalid")
    .then(invalidateA(2))
    .expect(st.cause == 2 and st.stop == 3 and st.vp == 0 and st.gv == 0 and st.tree == 1)

  // Clean reopen at every boundary. The generation grows and nothing relaunches.
  run crash_run = begin(6).then(rolePass(1, 1)).then(claimA).then(recoverA).expect(status == "Idle")
    .then(roleReject(1, 1, 1, 0)).then(claimA).then(roleRepair(2)).then(claimA)
    .then(rolePass(2, 2)).then(claimA).then(rolePass(2, 2)).then(claimA)
    .then(roleAccept(2, 2)).expect(st.published == 1 and st.claim == 6)
    .then(claimA).expect(status == "Frozen" and st.claim == 6)
}
