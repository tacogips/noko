// Independent model of typed review targets, written from
// docs/migration/noko-review-finding-targets.md and not from the Odin source.
// Gate 1 is design and gate 2 is implementation. Zero means absent. Pending is
// 0 verify, 1 review, 2 repair and 3 accept. Stop is 1 cap and 2 repeat. Cause
// is 1 succeeded, 2 failed, 3 step limit and 7 ambiguous. A restart drops the
// workspace and rebuilds it from committed records, so it changes nothing.
module review_targets {
  type State = {
    limit: int, used: int, rev: int, claim: int, content: int, pending: int, active: int,
    dvisits: int, dstreak: int, dprev: int, ivisits: int, istreak: int, iprev: int,
    dorigin: int, iorigin: int, vgate: int, agate: int, accepted: int, stop: int, cause: int,
    live: int, lserial: int, lattempt: int, lclaim: int, high: int
  }
  type Input = {
    op: str, limit: int, rev: int, serial: int, attempt: int, krole: int, claim: int,
    content: int, verdict: str, gate: int, dest: int, fs: int, ord: int
  }
  type Out = { st: State, status: str }

  var st: State
  var inp: Input
  var status: str

  pure val blank: Input = {
    op: "init", limit: 0, rev: 0, serial: 0, attempt: 0, krole: 0, claim: 0,
    content: 0, verdict: "", gate: 0, dest: 0, fs: 0, ord: 0
  }

  pure def initial(l: int, g: int): State = {
    limit: l, used: 0, rev: 1, claim: 1, content: 0, pending: 0, active: g,
    dvisits: 0, dstreak: 0, dprev: 0, ivisits: 0, istreak: 0, iprev: 0,
    dorigin: 0, iorigin: 0, vgate: 0, agate: 0, accepted: 0, stop: 0, cause: 0,
    live: 0, lserial: 0, lattempt: 0, lclaim: 0, high: 0
  }

  pure def hold(s: State, why: str): Out = { st: s, status: why }
  pure def done(s: State): Out = { st: { ...s, rev: s.rev + 1 }, status: "Prepared" }
  pure def close(s: State): State = { ...s, live: 0, lserial: 0, lattempt: 0, lclaim: 0 }
  pure def freeze(s: State, c: int): State = { ...close(s), cause: c }

  // One history. Cap has priority over repeat.
  pure def nextStreak(prev: int, streak: int, f: int): int = if (prev == f) streak + 1 else 1
  pure def stopKind(v: int, k: int): int = if (v >= 4) 1 else if (k >= 2) 2 else 0
  pure def halted(s: State, v: int, k: int): State =
    { ...s, stop: stopKind(v, k), cause: if (stopKind(v, k) != 0) 2 else s.cause }

  pure def rejectDesign(s: State, f: int): State =
    halted({ ...s, dvisits: s.dvisits + 1, dstreak: nextStreak(s.dprev, s.dstreak, f), dprev: f,
             dorigin: s.lserial, active: 1 },
           s.dvisits + 1, nextStreak(s.dprev, s.dstreak, f))
  pure def rejectImplementation(s: State, f: int): State =
    halted({ ...s, ivisits: s.ivisits + 1, istreak: nextStreak(s.iprev, s.istreak, f), iprev: f,
             iorigin: s.lserial, active: 2 },
           s.ivisits + 1, nextStreak(s.iprev, s.istreak, f))
  pure def redirect(s: State): State = close({ ...s, pending: 2, vgate: 0, agate: 0 })
  pure def rejected(s: State, i: Input): State =
    redirect(if (i.dest == 1) rejectDesign(s, i.fs) else rejectImplementation(s, i.fs))

  pure def passed(s: State): State =
    close(if (s.active == 1)
      { ...s, pending: 3, agate: 1, dstreak: 0, dprev: 0, dorigin: 0 }
    else
      { ...s, pending: 3, agate: 2, istreak: 0, iprev: 0, iorigin: 0 })

  pure def origin(s: State): int = if (s.active == 1) s.dorigin else s.iorigin

  // Evidence names the active gate. Only a rejection names a destination.
  pure def evidence(s: State, i: Input): bool = and {
    i.gate == s.active,
    (i.dest != 0) iff (s.pending == 1 and i.verdict == "reject"),
    if (s.pending == 0) i.verdict == "pass" and i.fs == 0
    else if (s.pending == 1)
      s.vgate == s.active and ((i.verdict == "pass" and i.fs == 0) or (i.verdict == "reject" and i.fs != 0))
    else if (s.pending == 2) i.verdict == "repair" and i.fs == 0 and origin(s) != 0
    else i.verdict == "accept" and i.fs == 0 and s.vgate == s.active and s.agate == s.active
  }

  pure def succeed(s: State, i: Input): Out =
    if (not(evidence(s, i))) hold(s, "Invalid")
    else if (s.pending == 0) done(close({ ...s, pending: 1, vgate: s.active }))
    else if (s.pending == 1 and i.verdict == "pass") done(passed(s))
    else if (s.pending == 1) done(rejected(s, i))
    else if (s.pending == 2) done(close({ ...s, pending: 0, content: s.content + 1 }))
    else done(close({ ...s, accepted: 1, cause: 1 }))

  pure def keyed(s: State, i: Input, phase: int): bool = and {
    s.live == phase, i.serial == s.lserial, i.attempt == s.lattempt, i.krole == s.pending,
    i.claim == s.claim, s.lclaim == s.claim
  }

  pure def reserve(s: State): Out =
    if (s.live != 0) hold(s, "Idle")
    else if (s.used < s.limit)
      done({ ...s, used: s.used + 1, high: s.high + 1, live: 1, lclaim: s.claim,
             lserial: s.used + 1, lattempt: s.high + 1 })
    else done(freeze(s, 3))

  pure def recover(s: State): Out =
    if (s.live == 0) hold(s, "Idle")
    else if (s.live == 2) done(freeze(s, 7))
    else done({ ...s, high: s.high + 1, lattempt: s.high + 1, lclaim: s.claim })

  pure def decide(s: State, i: Input): Out =
    if (i.op == "restart") hold(s, "Restarted")
    else if (i.rev != s.rev) hold(s, "Rejected_Revision")
    else if (s.cause != 0) hold(s, "Frozen")
    else if (i.op == "claim") done({ ...s, claim: s.claim + 1 })
    else if (i.op == "reserve") reserve(s)
    else if (i.op == "recover") recover(s)
    else if (i.op == "dispatch")
      if (keyed(s, i, 1)) done({ ...s, live: 2 }) else hold(s, "Stale")
    else if (not(keyed(s, i, 2)) or i.content != s.content) hold(s, "Stale")
    else succeed(s, i)

  action apply(i: Input): bool = all {
    st' = decide(st, i).st,
    inp' = i,
    status' = decide(st, i).status,
  }
  action begin(l: int, g: int): bool = all {
    st' = initial(l, g),
    inp' = { ...blank, op: "init", limit: l, gate: g },
    status' = "Created",
  }
  action init = {
    nondet l = oneOf(3.to(12))
    nondet g = oneOf(1.to(2))
    begin(l, g)
  }

  action plain(o: str): bool = apply({ ...blank, op: o, rev: st.rev })
  action reserveA: bool = plain("reserve")
  action claimA: bool = plain("claim")
  action recoverA: bool = plain("recover")
  action restartA: bool = plain("restart")
  action dispatchA: bool = apply({ ...blank, op: "dispatch", rev: st.rev, serial: st.lserial,
    attempt: st.lattempt, krole: st.pending, claim: st.claim })
  action completeA(v: str, g: int, d: int, f: int, o: int): bool =
    apply({ ...blank, op: "complete", rev: st.rev, serial: st.lserial, attempt: st.lattempt,
            krole: st.pending, claim: st.claim, content: st.content, verdict: v, gate: g,
            dest: d, fs: f, ord: o })

  action launch: bool = reserveA.then(dispatchA)
  action verifyA: bool = launch.then(completeA("pass", st.active, 0, 0, 0))
  action rejectA(d: int, f: int, o: int): bool = launch.then(completeA("reject", st.active, d, f, o))
  action repairA: bool = launch.then(completeA("repair", st.active, 0, 0, 0))
  action passA: bool = launch.then(completeA("pass", st.active, 0, 0, 0))
  action acceptA: bool = launch.then(completeA("accept", st.active, 0, 0, 0))

  action goodVerify = all { st.live == 2, st.pending == 0, completeA("pass", st.active, 0, 0, 0) }
  action goodReview = all {
    st.live == 2, st.pending == 1,
    { nondet d = oneOf(0.to(2))
      nondet f = oneOf(1.to(3))
      nondet o = oneOf(0.to(1))
      completeA(if (d == 0) "pass" else "reject", st.active, d, if (d == 0) 0 else f, o) },
  }
  action goodRepair = all { st.live == 2, st.pending == 2, completeA("repair", st.active, 0, 0, 0) }
  action goodAccept = all { st.live == 2, st.pending == 3, completeA("accept", st.active, 0, 0, 0) }

  action fuzzComplete = {
    nondet v = oneOf(Set("pass", "reject", "repair", "accept"))
    nondet g = oneOf(0.to(2))
    nondet d = oneOf(0.to(2))
    nondet f = oneOf(0.to(3))
    completeA(v, g, d, f, 0)
  }
  action staleRevA: bool = apply({ ...blank, op: "reserve", rev: st.rev + 1 })
  action quietRare = any { claimA, recoverA, restartA, staleRevA, fuzzComplete }
  action step = any {
    reserveA, reserveA, dispatchA, dispatchA, goodVerify, goodVerify, goodReview, goodReview,
    goodRepair, goodRepair, goodAccept, quietRare,
  }

  val safe = and {
    st.used <= st.limit,
    st.dvisits <= 4, st.ivisits <= 4, st.dstreak <= 2, st.istreak <= 2,
    st.dstreak <= st.dvisits, st.istreak <= st.ivisits,
    st.vgate == 0 or st.vgate == st.active,
    st.agate == 0 or (st.agate == st.active and st.vgate == st.active),
    st.accepted == 1 implies (st.cause == 1 and st.agate == st.active and st.vgate == st.active),
    st.stop != 0 implies st.cause == 2,
    st.live != 0 implies st.cause == 0,
  }

  // Design A, implementation A, design A. Only the design history repeats.
  run independent_run = begin(12, 1).then(verifyA).then(rejectA(1, 1, 0)).then(repairA)
    .then(verifyA).then(rejectA(2, 1, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 1, 1))
    .expect(st.stop == 2 and st.dvisits == 2 and st.dstreak == 2 and st.ivisits == 1 and st.istreak == 1)

  run mirror_run = begin(12, 2).then(verifyA).then(rejectA(2, 1, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 1, 0)).then(repairA)
    .then(verifyA).then(rejectA(2, 1, 1))
    .expect(st.stop == 2 and st.ivisits == 2 and st.istreak == 2 and st.dvisits == 1 and st.dstreak == 1)

  run redirect_run = begin(6, 1).then(verifyA).then(rejectA(2, 1, 0))
    .expect(st.active == 2 and st.vgate == 0 and st.iorigin == 2 and st.dorigin == 0)
    .then(repairA).then(verifyA).then(passA).then(acceptA)
    .expect(st.accepted == 1 and st.agate == 2 and st.used == 6)

  run reorder_run = begin(9, 1).then(verifyA).then(rejectA(1, 2, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 2, 1))
    .expect(st.stop == 2 and st.dstreak == 2)

  run restart_run = begin(9, 1).then(verifyA).then(rejectA(1, 1, 0)).then(claimA).then(restartA)
    .then(recoverA).expect(status == "Idle" and st.dvisits == 1)
    .then(repairA).then(verifyA).then(rejectA(1, 1, 0))
    .expect(st.stop == 2 and st.dvisits == 2 and st.claim == 2)

  run cap_run = begin(12, 1).then(verifyA).then(rejectA(1, 1, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 2, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 3, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 3, 0))
    .expect(st.stop == 1 and st.dvisits == 4 and st.dstreak == 2)

  run foreign_run = begin(9, 1).then(launch)
    .then(completeA("pass", 2, 0, 0, 0)).expect(status == "Invalid" and st.vgate == 0)
    .then(completeA("pass", 1, 0, 0, 0)).then(launch)
    .then(completeA("pass", 2, 0, 0, 0)).expect(status == "Invalid" and st.agate == 0)
    .then(completeA("reject", 1, 0, 1, 0)).expect(status == "Invalid")
    .then(completeA("pass", 1, 0, 0, 0)).then(launch)
    .then(completeA("accept", 2, 0, 0, 0)).expect(status == "Invalid" and st.accepted == 0)
    .then(completeA("accept", 1, 0, 0, 0)).expect(st.accepted == 1)

  run pass_run = begin(12, 1).then(verifyA).then(rejectA(2, 1, 0)).then(repairA)
    .then(verifyA).then(rejectA(1, 1, 0)).then(repairA).then(verifyA).then(passA)
    .expect(st.dvisits == 1 and st.dstreak == 0 and st.ivisits == 1 and st.istreak == 1)
    .then(acceptA).expect(st.accepted == 1)

  run budget_run = begin(5, 1).then(verifyA).then(rejectA(1, 1, 0)).then(repairA)
    .then(verifyA).then(passA).then(reserveA)
    .expect(st.cause == 3 and st.accepted == 0 and st.used == 5)
    .then(reserveA).expect(status == "Frozen")

  run uncertain_run = begin(5, 2).then(launch).then(claimA).then(restartA).then(recoverA)
    .expect(st.cause == 7)

  run owner_run = begin(5, 1).then(reserveA).then(claimA)
    .then(dispatchA).expect(status == "Stale" and st.live == 1)
    .then(recoverA).then(dispatchA).expect(st.live == 2 and st.lattempt == 2)
    .then(staleRevA).expect(status == "Rejected_Revision")
}
