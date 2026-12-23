// Observation and report of the session activity fields
// (docs/migration/noko-session-activity.md). The model covers grant, observe,
// reject, commit, a failed append, reopen, admission, read, revoke and settle.
// Grants are 1 health and 2 progress, and the field of each grant has the same
// number. Codes are the sessionview codes with 0 for OK and 4 for stale.
// Results are 0 pending, 1 view, 2 typed refusal and 3 failed. Every state
// keeps the decoded input of the action that produced it, so a replay can
// drive the production decisions from inputs alone. A time of -1 and an age of
// -1 mean absent.
module session_activity {
  type Input = {
    op: str, grant: int, field: int, ms: int, accepted: bool, principalOk: bool, tupleOk: bool,
    isQuery: bool, argsOk: bool, code: int, now: int, projected: bool
  }

  type State = {
    grant: int, pending: int, committed: int, snapshot: int, admitted: bool, denied: bool,
    revoked: bool, granted: bool, reads: int, code: int, now: int, result: int, age: int, activity: int
  }

  var inp: Input
  var st: State

  pure def blank(o: str, g: int): Input = {
    op: o, grant: g, field: 0, ms: 0, accepted: false, principalOk: false, tupleOk: false,
    isQuery: false, argsOk: false, code: 0, now: -1, projected: false
  }

  pure def later(a: int, b: int): int = if (a > b) a else b

  pure def ageOf(last: int, now: int): int =
    if (last < 0 or now < 0) -1 else if (last >= now) 0 else now - last

  pure def classOf(a: int): int =
    if (a < 0) 0 else if (a <= 30000) 1 else if (a <= 180000) 2 else 3

  pure def rootOk(g: int, f: int, p: bool, t: bool, q: bool, a: bool): bool =
    p and t and q and a and f == g

  pure def initial(g: int): State = {
    grant: g, pending: -1, committed: -1, snapshot: -1, admitted: false, denied: false,
    revoked: false, granted: false, reads: 0, code: 0, now: -1, result: 0, age: -1, activity: 0
  }

  action initWith(g: int): bool = all {
    inp' = blank("init", g),
    st' = initial(g),
  }

  action init = all {
    nondet g = Set(1, 2).oneOf()
    initWith(g)
  }

  // A backend event. Only an accepted one joins the pending maximum.
  action observe(ms: int, ok: bool): bool = all {
    inp' = blank("observe", st.grant).with("ms", ms).with("accepted", ok),
    st' = if (ok) st.with("pending", later(st.pending, ms)) else st,
  }

  // The acknowledged append publishes the pending maximum.
  action commit: bool = all {
    inp' = blank("commit", st.grant),
    st' = st.with("committed", later(st.committed, st.pending)).with("pending", -1),
  }

  // A failed append publishes nothing and keeps the pending value.
  action failedCommit: bool = all {
    inp' = blank("failedCommit", st.grant),
    st' = st,
  }

  // A reopened process keeps only committed evidence.
  action reopen: bool = all {
    inp' = blank("reopen", st.grant),
    st' = st.with("pending", -1),
  }

  action check(f: int, p: bool, t: bool, q: bool, a: bool): bool = all {
    not(st.granted), st.result == 0, not(st.revoked),
    inp' = blank("check", st.grant).with("field", f).with("principalOk", p).with("tupleOk", t)
      .with("isQuery", q).with("argsOk", a),
    st' = st.with("denied", st.denied or not(rootOk(st.grant, f, p, t, q, a)))
      .with("admitted", not(st.denied) and rootOk(st.grant, f, p, t, q, a)),
  }

  // The only read takes the committed snapshot and samples the clock once.
  action read(c: int, now: int): bool = all {
    st.admitted, not(st.denied), not(st.revoked), not(st.granted), st.reads == 0,
    inp' = blank("read", st.grant).with("code", c).with("now", now),
    st' = st.with("granted", true).with("reads", 1).with("code", c).with("now", now)
      .with("snapshot", st.committed),
  }

  action revoke: bool = all {
    not(st.revoked),
    inp' = blank("revoke", st.grant),
    st' = st.with("revoked", true).with("admitted", false),
  }

  pure def resultOf(s: State, projected: bool): int =
    if (not(projected) or s.revoked) 3
    else if (s.code == 0) 1
    else if (s.grant == 2) 2
    else 3

  pure def viewAge(s: State, projected: bool): int =
    if (resultOf(s, projected) == 1) ageOf(s.snapshot, s.now) else -1

  pure def settledState(s: State, projected: bool): State =
    s.with("granted", false).with("result", resultOf(s, projected))
      .with("age", viewAge(s, projected)).with("activity", classOf(viewAge(s, projected)))

  action settle(projected: bool): bool = all {
    st.granted,
    inp' = blank("settle", st.grant).with("projected", projected),
    st' = settledState(st, projected),
  }

  val times = Set(0, 10, 30010, 180000, 180001, 250000)

  action step = any {
    all {
      nondet ms = times.oneOf()
      nondet ok = Set(true, false).oneOf()
      observe(ms, ok)
    },
    commit,
    failedCommit,
    reopen,
    all {
      nondet f = Set(1, 2).oneOf()
      nondet p = Set(true, false).oneOf()
      nondet t = Set(true, false).oneOf()
      nondet q = Set(true, false).oneOf()
      nondet a = Set(true, false).oneOf()
      check(f, p, t, q, a)
    },
    all {
      nondet c = Set(0, 1, 2, 4).oneOf()
      nondet n = times.union(Set(-1)).oneOf()
      read(c, n)
    },
    revoke,
    all {
      nondet pr = Set(true, false).oneOf()
      settle(pr)
    },
  }

  val atMostOneRead = st.reads <= 1
  val publishNeedsLiveRead =
    (st.result == 1 or st.result == 2) implies (st.reads == 1 and not(st.granted) and not(st.denied))
  val noUncommittedFreshness = st.snapshot <= st.committed
  val ageNeedsView = st.age >= 0 implies (st.result == 1 and st.snapshot >= 0)
  val inv = atMostOneRead and publishNeedsLiveRead and noUncommittedFreshness and ageNeedsView

  // Deterministic witnesses.
  run arrivalOrderTest =
    initWith(1).then(observe(250000, true)).then(observe(10, true)).then(commit)
      .then(check(1, true, true, true, true)).then(read(0, 250000)).then(settle(true))
      .expect(st.result == 1 and st.age == 0 and st.activity == 1)
  run activeBoundaryTest =
    initWith(1).then(observe(10, true)).then(commit).then(check(1, true, true, true, true))
      .then(read(0, 30010)).then(settle(true)).expect(st.age == 30000 and st.activity == 1)
  run quietBoundaryTest =
    initWith(2).then(observe(0, true)).then(commit).then(check(2, true, true, true, true))
      .then(read(0, 180000)).then(settle(true)).expect(st.age == 180000 and st.activity == 2)
  run stalledTest =
    initWith(1).then(observe(0, true)).then(commit).then(check(1, true, true, true, true))
      .then(read(0, 180001)).then(settle(true)).expect(st.age == 180001 and st.activity == 3)
  run futureEventTest =
    initWith(1).then(observe(250000, true)).then(commit).then(check(1, true, true, true, true))
      .then(read(0, 10)).then(settle(true)).expect(st.age == 0 and st.activity == 1)
  run zeroEventTest =
    initWith(1).then(observe(0, true)).then(commit).then(check(1, true, true, true, true))
      .then(read(0, 10)).then(settle(true)).expect(st.age == 10 and st.activity == 1)
  run rejectedEventTest =
    initWith(1).then(observe(10, false)).then(commit).then(check(1, true, true, true, true))
      .then(read(0, 30010)).then(settle(true)).expect(st.result == 1 and st.age == -1 and st.activity == 0)
  run missingClockTest =
    initWith(1).then(observe(10, true)).then(commit).then(check(1, true, true, true, true))
      .then(read(0, -1)).then(settle(true)).expect(st.age == -1 and st.activity == 0)
  run uncommittedTest =
    initWith(1).then(observe(10, true)).then(failedCommit).then(check(1, true, true, true, true))
      .then(read(0, 30010)).then(settle(true)).expect(st.result == 1 and st.age == -1)
  run reopenDropsPendingTest =
    initWith(2).then(observe(10, true)).then(reopen).then(commit).then(check(2, true, true, true, true))
      .then(read(0, 30010)).then(settle(true)).expect(st.result == 1 and st.age == -1)
  run staleProgressTest =
    initWith(2).then(observe(10, true)).then(commit).then(check(2, true, true, true, true))
      .then(read(4, 30010)).then(settle(true)).expect(st.result == 2 and st.age == -1)
  run staleHealthTest =
    initWith(1).then(check(1, true, true, true, true)).then(read(4, 10)).then(settle(true))
      .expect(st.result == 3)
  run foreignGrantTest =
    initWith(1).then(check(2, true, true, true, true)).expect(st.denied and not(st.admitted) and st.reads == 0)
  run foreignArgumentTest =
    initWith(1).then(check(1, true, true, true, false)).expect(st.denied and st.reads == 0)
  run revokedTest =
    initWith(1).then(check(1, true, true, true, true)).then(read(0, 10)).then(revoke).then(settle(true))
      .expect(st.result == 3 and st.reads == 1)
  run failedProjectionTest =
    initWith(2).then(check(2, true, true, true, true)).then(read(0, 10)).then(settle(false))
      .expect(st.result == 3)
  run secondReadRefusedTest =
    initWith(1).then(check(1, true, true, true, true)).then(read(0, 10)).then(settle(true)).then(read(0, 10)).fail()
}
