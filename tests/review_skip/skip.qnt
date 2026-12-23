// Independent model of the operator Review skip. It is written from
// docs/migration/noko-durable-review-skip.md and not from the Odin source.
// Flags are 0 or 1. A tree or finding set is a small identifier and zero means
// absent. Cause codes follow the journal. 1 succeeded, 2 failed, 3 step limit,
// 4 timeout, 5 cancelled, 7 ambiguous. Stop codes are 1 cap, 2 repeat and
// 3 tree changed. Live is 0 none, 1 reserved and 2 dispatched.
module review_skip {
  type State = {
    limit: int, used: int, rev: int, claim: int, content: int, pending: int,
    verified: int, approved: int, accepted: int, visits: int, streak: int, prev: int,
    stop: int, cause: int, live: int, lclaim: int, tree: int, published: int
  }
  // at is now, deadline or cancel. ord reorders and duplicates a finding set.
  type Input = {
    op: str, limit: int, rev: int, claim: int, content: int, tree: int, proof: int,
    fs: int, ord: int, at: str
  }
  type Out = { st: State, status: str }

  var st: State
  var inp: Input
  var status: str

  pure val blank: Input = {
    op: "init", limit: 0, rev: 0, claim: 0, content: 0, tree: 0, proof: 0, fs: 0, ord: 0, at: "now"
  }

  pure def initial(l: int): State = {
    limit: l, used: 0, rev: 1, claim: 1, content: 0, pending: 0, verified: 0, approved: 0,
    accepted: 0, visits: 0, streak: 0, prev: 0, stop: 0, cause: 0, live: 0, lclaim: 0,
    tree: 0, published: 0
  }

  pure def hold(s: State, why: str): Out = { st: s, status: why }
  pure def done(s: State): Out = { st: { ...s, rev: s.rev + 1 }, status: "Prepared" }
  pure def freeze(s: State, c: int): State = { ...s, cause: c, live: 0, lclaim: 0 }
  pure def wiped(s: State): State = { ...s, verified: 0, approved: 0 }
  pure def settled(s: State): State = { ...s, live: 0, lclaim: 0 }

  pure def reserve(s: State): Out =
    if (s.live != 0) hold(s, "Idle")
    else if (s.used < s.limit) done({ ...s, used: s.used + 1, live: 1, lclaim: s.claim })
    else done(freeze(s, 3))

  pure def dispatch(s: State, i: Input): Out =
    if (s.live == 1 and i.claim == s.claim and s.lclaim == s.claim) done({ ...s, live: 2 })
    else hold(s, "Stale")

  // Cap is checked before repeat.
  pure def stopKind(v: int, k: int): int = if (v >= 4) 1 else if (k >= 2) 2 else 0
  pure def streakAfter(s: State, f: int): int = if (s.prev == f) s.streak + 1 else 1
  pure def rejected(s: State, f: int): Out =
    done({ ...wiped(settled(s)), pending: 2, visits: s.visits + 1, streak: streakAfter(s, f), prev: f,
           stop: stopKind(s.visits + 1, streakAfter(s, f)),
           cause: if (stopKind(s.visits + 1, streakAfter(s, f)) != 0) 2 else 0 })

  pure def finish(s: State, i: Input): Out =
    if (s.live != 2 or i.claim != s.claim or s.lclaim != s.claim or i.content != s.content) hold(s, "Stale")
    else if (i.op == "verify")
      if (s.pending != 0 or i.tree == 0 or (s.tree != 0 and i.tree != s.tree)) hold(s, "Invalid")
      else done({ ...settled(s), pending: 1, verified: 1, tree: i.tree })
    else if (i.op == "pass")
      if (s.pending != 1 or s.verified != 1 or i.tree != s.tree) hold(s, "Invalid")
      else done({ ...settled(s), pending: 3, approved: 1, streak: 0, prev: 0 })
    else if (i.op == "reject")
      if (s.pending != 1 or s.verified != 1 or i.tree != s.tree or i.fs == 0) hold(s, "Invalid")
      else rejected(s, i.fs)
    else if (i.op == "repair")
      if (s.pending != 2 or i.tree == 0) hold(s, "Invalid")
      else done({ ...wiped(settled(s)), pending: 0, content: s.content + 1, tree: i.tree })
    else
      if (s.pending != 3 or s.approved != 1 or i.tree != s.tree) hold(s, "Invalid")
      else done({ ...settled(s), accepted: 1, published: 1, cause: 1 })

  pure def eligible(s: State): bool =
    s.pending == 1 and s.live == 0 and s.verified == 1 and s.approved == 0

  pure def skip(s: State, i: Input): Out =
    if (i.tree == 0 or i.proof == 0) hold(s, "Invalid")
    else if (i.claim != s.claim or i.content != s.content) hold(s, "Stale")
    else if (not(eligible(s))) hold(s, "Invalid")
    else if (i.tree != s.tree or i.proof != s.tree) hold(s, "Stale")
    else if (i.at == "cancel") done(freeze(s, 5))
    else if (i.at == "deadline") done(freeze(s, 4))
    else if (s.visits + 1 >= 4) done({ ...s, visits: 4, stop: 1, cause: 2 })
    else done({ ...s, visits: s.visits + 1 })

  // A restart claims a new generation, then recovers. Reserved work is fenced to
  // the new generation and a dispatched effect becomes uncertain.
  pure def claimed(s: State): State = { ...s, claim: s.claim + 1, rev: s.rev + 1 }
  pure def reopen(s: State): Out =
    if (s.cause != 0) hold(s, "Frozen")
    else if (s.live == 0) { st: claimed(s), status: "Prepared" }
    else if (s.live == 1) done({ ...claimed(s), lclaim: s.claim + 1 })
    else done(freeze(claimed(s), 7))

  pure def invalidate(s: State, i: Input): Out =
    if (i.tree == 0 or s.tree == 0 or i.tree == s.tree) hold(s, "Invalid")
    else done({ ...wiped(freeze(s, 2)), stop: 3 })

  pure def decide(s: State, i: Input): Out =
    if (i.op == "reopen") reopen(s)
    else if (i.rev != s.rev) hold(s, "Rejected_Revision")
    else if (s.cause != 0) hold(s, "Frozen")
    else if (i.op == "reserve") reserve(s)
    else if (i.op == "dispatch") dispatch(s, i)
    else if (i.op == "skip") skip(s, i)
    else if (i.op == "invalidate") invalidate(s, i)
    else finish(s, i)

  action apply(i: Input): bool = all {
    st' = decide(st, i).st,
    inp' = i,
    status' = decide(st, i).status,
  }
  action begin(l: int): bool = all {
    st' = initial(l),
    inp' = { ...blank, op: "init", limit: l },
    status' = "Created",
  }
  action init = { nondet l = oneOf(3.to(12)); begin(l) }

  action reserveA: bool = apply({ ...blank, op: "reserve", rev: st.rev })
  action dispatchA: bool = apply({ ...blank, op: "dispatch", rev: st.rev, claim: st.claim })
  action reopenA: bool = apply({ ...blank, op: "reopen", rev: st.rev })
  action finishA(o: str, t: int, f: int, d: int): bool =
    apply({ ...blank, op: o, rev: st.rev, claim: st.claim, content: st.content, tree: t, fs: f, ord: d })
  action skipWith(r: int, c: int, k: int, t: int, p: int, a: str): bool =
    apply({ ...blank, op: "skip", rev: r, claim: c, content: k, tree: t, proof: p, at: a })
  action skipA: bool = skipWith(st.rev, st.claim, st.content, st.tree, st.tree, "now")
  action invalidateA(t: int): bool = apply({ ...blank, op: "invalidate", rev: st.rev, tree: t })

  action verifyR(t: int): bool = reserveA.then(dispatchA).then(finishA("verify", t, 0, 0))
  action rejectR(t: int, f: int, d: int): bool = reserveA.then(dispatchA).then(finishA("reject", t, f, d))
  action passR(t: int): bool = reserveA.then(dispatchA).then(finishA("pass", t, 0, 0))
  action repairR(t: int): bool = reserveA.then(dispatchA).then(finishA("repair", t, 0, 0))
  action acceptR(t: int): bool = reserveA.then(dispatchA).then(finishA("accept", t, 0, 0))

  action goodVerify = all {
    st.live == 2, st.pending == 0,
    { nondet t = oneOf(if (st.tree == 0) 1.to(3) else Set(st.tree))
      finishA("verify", t, 0, 0) },
  }
  action goodPass = all { st.live == 2, st.pending == 1, finishA("pass", st.tree, 0, 0) }
  action goodReject = all {
    st.live == 2, st.pending == 1,
    { nondet f = oneOf(1.to(2))
      nondet d = oneOf(0.to(1))
      finishA("reject", st.tree, f, d) },
  }
  action goodRepair = all {
    st.live == 2, st.pending == 2,
    { nondet t = oneOf(1.to(3))
      finishA("repair", t, 0, 0) },
  }
  action goodAccept = all { st.live == 2, st.pending == 3, finishA("accept", st.tree, 0, 0) }
  action goodFinish = any { goodVerify, goodPass, goodReject, goodRepair, goodAccept }
  action fuzzSkip = {
    nondet r = oneOf(Set(st.rev, st.rev + 1))
    nondet c = oneOf(Set(st.claim, st.claim + 1))
    nondet k = oneOf(Set(st.content, st.content + 1))
    nondet t = oneOf(Set(st.tree, st.tree + 1))
    nondet p = oneOf(Set(st.tree, st.tree + 1))
    nondet a = oneOf(Set("now", "now", "cancel", "deadline"))
    skipWith(r, c, k, t, p, a)
  }
  action quiet = any {
    reopenA, fuzzSkip,
    { nondet t = oneOf(0.to(3)); invalidateA(t) },
  }
  action step = any {
    reserveA, dispatchA, goodFinish, skipA, reserveA, dispatchA, goodFinish, skipA, quiet,
  }

  val safe = and {
    st.used <= st.limit, st.visits <= 4, st.streak <= 2, st.streak <= st.visits,
    st.cause == 0 implies (st.visits < 4 and st.streak < 2),
    st.stop == 1 implies st.visits == 4,
    st.stop == 2 implies st.streak == 2,
    st.published == st.accepted,
    st.published == 1 implies (st.cause == 1 and st.verified == 1 and st.approved == 1),
    st.live != 0 implies st.cause == 0,
    (inp.op == "skip" and status == "Prepared") implies (st.published == 0 and st.approved == 0 and st.live == 0),
  }

  // Deterministic witnesses. Each is replayed through production.
  run four_skips_run = begin(8).then(verifyR(1)).then(skipA).then(skipA).then(skipA)
    .expect(st.visits == 3 and st.streak == 0 and st.cause == 0 and st.used == 1)
    .then(skipA).expect(st.visits == 4 and st.stop == 1 and st.cause == 2 and st.used == 1 and st.published == 0)
    .then(skipA).expect(status == "Frozen")

  run repeat_run = begin(12).then(verifyR(1)).then(rejectR(1, 1, 0)).then(repairR(2)).then(verifyR(2))
    .then(skipA).expect(st.visits == 2 and st.streak == 1)
    .then(reopenA).then(rejectR(2, 1, 1))
    .expect(st.visits == 3 and st.streak == 2 and st.stop == 2)

  run changed_run = begin(12).then(verifyR(1)).then(rejectR(1, 1, 0)).then(repairR(2)).then(verifyR(2))
    .then(skipA).then(rejectR(2, 2, 0))
    .expect(st.visits == 3 and st.streak == 1 and st.cause == 0)

  run cap_run = begin(12).then(verifyR(1)).then(rejectR(1, 1, 0)).then(repairR(2)).then(verifyR(2))
    .then(skipA).then(rejectR(2, 2, 0)).then(repairR(3)).then(verifyR(3)).then(rejectR(3, 2, 1))
    .expect(st.visits == 4 and st.streak == 2 and st.stop == 1)

  run pass_run = begin(12).then(verifyR(1)).then(rejectR(1, 1, 0)).then(repairR(2)).then(verifyR(2))
    .then(skipA).then(passR(2)).expect(st.visits == 2 and st.streak == 0 and st.prev == 0 and st.published == 0)
    .then(skipA).expect(status == "Invalid")
    .then(acceptR(2)).expect(st.published == 1 and st.cause == 1)

  run stale_run = begin(8).then(skipA).expect(status == "Invalid").then(verifyR(1))
    .then(skipWith(st.rev + 1, 1, 0, 1, 1, "now")).expect(status == "Rejected_Revision")
    .then(skipWith(st.rev, 2, 0, 1, 1, "now")).expect(status == "Stale")
    .then(skipWith(st.rev, 1, 1, 1, 1, "now")).expect(status == "Stale")
    .then(skipWith(st.rev, 1, 0, 2, 1, "now")).expect(status == "Stale")
    .then(skipWith(st.rev, 1, 0, 1, 2, "now")).expect(status == "Stale" and st.visits == 0)
    .then(reopenA).expect(st.claim == 2)
    .then(skipWith(st.rev, 1, 0, 1, 1, "now")).expect(status == "Stale" and st.visits == 0)
    .then(reserveA).then(skipA).expect(status == "Invalid" and st.live == 1)
    .then(dispatchA).then(skipA).expect(status == "Invalid" and st.live == 2 and st.visits == 0)

  run equality_run = begin(8).then(verifyR(1))
    .then(skipWith(st.rev, 1, 0, 1, 1, "deadline")).expect(st.cause == 4 and st.visits == 0)

  run cancel_run = begin(8).then(verifyR(1))
    .then(skipWith(st.rev, 1, 0, 1, 1, "cancel")).expect(st.cause == 5 and st.visits == 0)

  // Restarts before and after a committed skip keep the exact count.
  run crash_run = begin(8).then(verifyR(1)).then(reopenA).expect(st.visits == 0 and st.claim == 2)
    .then(skipA).then(reopenA).expect(st.visits == 1 and st.claim == 3)
    .then(skipA).expect(st.visits == 2)

  run invalidate_run = begin(8).then(verifyR(1)).then(skipA).then(invalidateA(2))
    .expect(st.stop == 3 and st.verified == 0 and st.visits == 1 and st.published == 0)
    .then(skipA).expect(status == "Frozen")
}
