// A pinned work lease is implicit. Each funded advance issues and settles one role.
module review_gate {
  type State = { attempt: int, revision: int, limit: int, used: int, total: int,
    pending: str, verified: bool, approved: bool, stopped: bool, cause: str, accepted: bool }
  type Input = { op: str, verdict: str, attempt: int, revision: int, limit: int }
  var st: State
  var inp: Input

  pure val empty: Input = { op: "init", verdict: "", attempt: 0, revision: 0, limit: 0 }
  pure def snapshot(a: int, r: int, l: int, u: int, t: int, p: str, c: str): State = {
    attempt: a, revision: r, limit: l, used: u, total: t, pending: p, cause: c,
    verified: p.in(Set("review", "accept", "done")), approved: p.in(Set("accept", "done")),
    stopped: c != "", accepted: c == "complete"
  }

  action initWith(l: int): bool = all {
    st' = { attempt: 1, revision: 0, limit: l, used: 0, total: 0, pending: "verify",
      verified: false, approved: false, stopped: false, cause: "", accepted: false },
    inp' = { ...empty, limit: l },
  }
  action init = { nondet l = oneOf(1.to(7)); initWith(l) }

  pure def stop(s: State, cause: str): State = { ...s, stopped: true, cause: cause }
  pure def settle(s: State, v: str, a: int, r: int): State =
    if (v == "cancelled") stop(s, "cancelled")
    else if (a != s.attempt or r != s.revision) stop(s, "failed")
    else if (s.pending == "verify" and v == "pass")
      { ...s, verified: true, pending: "review" }
    else if (s.pending == "review" and s.verified and v == "approve")
      { ...s, approved: true, pending: "accept" }
    else if (s.pending == "review" and s.verified and v == "reject")
      { ...s, verified: false, approved: false, pending: "repair" }
    else if (s.pending == "repair" and v == "repair")
      { ...s, revision: s.revision + 1, pending: "verify" }
    else if (s.pending == "accept" and v == "accept" and s.verified and s.approved)
      { ...s, accepted: true, stopped: true, cause: "complete", pending: "done" }
    else stop(s, "failed")

  pure def advance(s: State, v: str, a: int, r: int): State =
    if (s.stopped) s
    else if (s.used >= s.limit) stop(s, "exhausted")
    else settle({ ...s, used: s.used + 1, total: s.total + 1 }, v, a, r)

  action act(v: str, a: int, r: int): bool = all {
    inp' = { ...empty, op: "advance", verdict: v, attempt: a, revision: r },
    st' = advance(st, v, a, r),
  }
  action retry = all {
    inp' = { ...empty, op: "retry" },
    st' = if (st.cause.in(Set("exhausted", "converged")))
      { ...st, attempt: st.attempt + 1, used: 0,
        pending: if (st.pending == "repair") "repair" else "verify",
        verified: false, approved: false, stopped: false, cause: "" } else st,
  }
  action converge = all {
    inp' = { ...empty, op: "converge" },
    st' = if (st.stopped) st
      else if (st.used >= st.limit) stop(st, "exhausted")
      else stop(st, "converged"),
  }
  action cancel = all {
    inp' = { ...empty, op: "cancel" },
    st' = if (st.stopped) st else stop(st, "cancelled"),
  }
  action skip = all { inp' = { ...empty, op: "skip" }, st' = st }

  action step = any {
    {
      nondet v = oneOf(Set("pass", "approve", "reject", "repair", "accept", "invalid", "cancelled"))
      nondet a = oneOf(Set(st.attempt, st.attempt + 1))
      nondet r = oneOf(Set(st.revision, st.revision + 1))
      act(v, a, r)
    },
    retry, converge, cancel, skip,
  }

  val safe = and {
    st.used >= 0, st.used <= st.limit, st.total >= st.used,
    st.cause == "exhausted" implies st.used == st.limit,
    st.pending.in(Set("verify", "review", "repair", "accept", "done")),
    st == snapshot(st.attempt, st.revision, st.limit, st.used, st.total, st.pending, st.cause),
    st.accepted == (st.pending == "done"),
  }

  // Each expect compares both complete records before the next operation.
  action begin(l: int): bool = initWith(l)
    .expect(inp == { ...empty, limit: l } and st == snapshot(1, 0, l, 0, 0, "verify", ""))
  action effect(v: str, a: int, r: int, expected: State): bool = act(v, a, r)
    .expect(inp == { ...empty, op: "advance", verdict: v, attempt: a, revision: r } and st == expected)
  action control(op: str, expected: State): bool = {
    (if (op == "retry") retry else if (op == "cancel") cancel
     else if (op == "converge") converge else skip)
      .expect(inp == { ...empty, op: op } and st == expected)
  }

  run immediateTest = begin(3)
    .then(effect("pass", 1, 0, snapshot(1, 0, 3, 1, 1, "review", "")))
    .then(effect("approve", 1, 0, snapshot(1, 0, 3, 2, 2, "accept", "")))
    .then(effect("accept", 1, 0, snapshot(1, 0, 3, 3, 3, "done", "complete")))

  action rejectOnce(l: int): bool = begin(l)
    .then(effect("pass", 1, 0, snapshot(1, 0, l, 1, 1, "review", "")))
    .then(effect("reject", 1, 0, snapshot(1, 0, l, 2, 2, "repair", "")))
    .then(effect("repair", 1, 0, snapshot(1, 1, l, 3, 3, "verify", "")))
    .then(effect("pass", 1, 1, snapshot(1, 1, l, 4, 4, "review", "")))

  action rejectTwice(l: int): bool = rejectOnce(l)
    .then(effect("reject", 1, 1, snapshot(1, 1, l, 5, 5, "repair", "")))

  run rejectLimit5Test = rejectTwice(5)
    .then(effect("repair", 1, 1, snapshot(1, 1, 5, 5, 5, "repair", "exhausted")))
    .then(control("retry", snapshot(2, 1, 5, 0, 5, "repair", "")))
    .then(effect("repair", 2, 1, snapshot(2, 2, 5, 1, 6, "verify", "")))

  run rejectLimit6Test = rejectTwice(6)
    .then(effect("repair", 1, 1, snapshot(1, 2, 6, 6, 6, "verify", "")))
    .then(effect("pass", 1, 2, snapshot(1, 2, 6, 6, 6, "verify", "exhausted")))
    .then(control("retry", snapshot(2, 2, 6, 0, 6, "verify", "")))

  run rejectLimit7Test = rejectTwice(7)
    .then(effect("repair", 1, 1, snapshot(1, 2, 7, 6, 6, "verify", "")))
    .then(effect("pass", 1, 2, snapshot(1, 2, 7, 7, 7, "review", "")))
    .then(effect("reject", 1, 2, snapshot(1, 2, 7, 7, 7, "review", "exhausted")))
    .then(control("retry", snapshot(2, 2, 7, 0, 7, "verify", "")))

  run unfundedTest = rejectOnce(5)
    .then(effect("approve", 1, 1, snapshot(1, 1, 5, 5, 5, "accept", "")))
    .then(effect("accept", 1, 1, snapshot(1, 1, 5, 5, 5, "accept", "exhausted")))
    .then(control("retry", snapshot(2, 1, 5, 0, 5, "verify", "")))
    .then(effect("pass", 2, 1, snapshot(2, 1, 5, 1, 6, "review", "")))
    .then(effect("approve", 2, 1, snapshot(2, 1, 5, 2, 7, "accept", "")))
    .then(effect("accept", 2, 1, snapshot(2, 1, 5, 3, 8, "done", "complete")))

  action funded(l: int): bool = rejectOnce(l)
    .then(effect("approve", 1, 1, snapshot(1, 1, l, 5, 5, "accept", "")))
    .then(effect("accept", 1, 1, snapshot(1, 1, l, 6, 6, "done", "complete")))
  run fundedTest = funded(6)
  run spareCreditTest = funded(7)

  run staleRevisionTest = rejectOnce(6)
    .then(effect("approve", 1, 0, snapshot(1, 1, 6, 5, 5, "review", "failed")))
    .then(effect("accept", 1, 1, snapshot(1, 1, 6, 5, 5, "review", "failed")))

  run staleAttemptTest = begin(3)
    .then(effect("pass", 1, 0, snapshot(1, 0, 3, 1, 1, "review", "")))
    .then(control("retry", snapshot(1, 0, 3, 1, 1, "review", "")))
    .then(control("converge", snapshot(1, 0, 3, 1, 1, "review", "converged")))
    .then(control("retry", snapshot(2, 0, 3, 0, 1, "verify", "")))
    .then(effect("pass", 2, 0, snapshot(2, 0, 3, 1, 2, "review", "")))
    .then(effect("approve", 1, 0, snapshot(2, 0, 3, 2, 3, "review", "failed")))

  run cancelAtJoinTest = begin(3)
    .then(effect("pass", 1, 0, snapshot(1, 0, 3, 1, 1, "review", "")))
    .then(effect("approve", 1, 0, snapshot(1, 0, 3, 2, 2, "accept", "")))
    .then(effect("cancelled", 1, 0, snapshot(1, 0, 3, 3, 3, "accept", "cancelled")))
    .then(control("retry", snapshot(1, 0, 3, 3, 3, "accept", "cancelled")))

  run cancelBeforeIssueTest = begin(3)
    .then(control("cancel", snapshot(1, 0, 3, 0, 0, "verify", "cancelled")))
    .then(effect("pass", 1, 0, snapshot(1, 0, 3, 0, 0, "verify", "cancelled")))

  run skipTest = begin(3)
    .then(control("skip", snapshot(1, 0, 3, 0, 0, "verify", "")))
    .then(effect("pass", 1, 0, snapshot(1, 0, 3, 1, 1, "review", "")))
    .then(control("skip", snapshot(1, 0, 3, 1, 1, "review", "")))

  run invalidVerdictTest = begin(5)
    .then(effect("pass", 1, 0, snapshot(1, 0, 5, 1, 1, "review", "")))
    .then(effect("reject", 1, 0, snapshot(1, 0, 5, 2, 2, "repair", "")))
    .then(effect("accept", 1, 0, snapshot(1, 0, 5, 3, 3, "repair", "failed")))
}
