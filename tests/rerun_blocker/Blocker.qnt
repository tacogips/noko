// Blocked rerun receipt over two producer instances of one wave.
//
// issue, settle, replace and revoke build the committed attempt history. choose
// decides what a refusal may show. restore returns or withdraws visibility and
// reopen drops every ephemeral diagnostic. Selection mode 1 needs both slots in
// declaration order. Mode 2 diagnoses an unreached target from all candidates.
module blocker {
  type Inp = { op: str, who: int, arg: int }
  type Item = { n: int, last: str, rev: int }
  type St = {
    clock: int, a: Item, b: Item, visible: bool,
    admit: bool, count: int, org0: int, org1: int, blk: int, reason: str
  }

  var inp: Inp
  var st: St
  var acc: bool

  pure val NoItem: Item = { n: 0, last: "none", rev: 0 }

  pure def cleared(s: St): St =
    { ...s, admit: false, count: 0, org0: -1, org1: -1, blk: -1, reason: "none" }

  pure def slotItem(s: St, who: int): Item = if (who == 0) s.a else s.b

  pure def storeItem(s: St, who: int, v: Item): St =
    if (who == 0) { ...s, a: v } else { ...s, b: v }

  // A change of history or visibility drops the previous diagnostic.
  pure def commit(s: St, who: int, n: int, last: str): St =
    cleared(storeItem({ ...s, clock: s.clock + 1 }, who, { n: n, last: last, rev: s.clock + 1 }))

  pure def word(last: str): str =
    if (last == "failure") "latest_failed"
    else if (last == "revoked") "latest_revoked"
    else "none"

  // A refusal names an instance only when visible and publishable.
  pure def refused(s: St, who: int): St =
    if (s.visible and word(slotItem(s, who).last) != "none")
      { ...cleared(s), blk: who, reason: word(slotItem(s, who).last) }
    else cleared(s)

  pure def rank(i: Item): int =
    if (i.n == 0 or i.last == "success") 4
    else if (i.last == "failure") 0
    else if (i.last == "uncertain") 1
    else if (i.last == "open") 2
    else 3

  pure def required(s: St): St =
    if (s.a.last != "success") refused(s, 0)
    else if (s.b.last != "success") refused(s, 1)
    else { ...cleared(s), admit: true, count: 2, org0: s.a.rev, org1: s.b.rev }

  // Failure outranks fenced work and the first candidate wins a tie.
  pure def unreached(s: St): St =
    if (rank(s.a) == 4 and rank(s.b) == 4) cleared(s)
    else refused(s, if (rank(s.b) < rank(s.a)) 1 else 0)

  action init = all {
    inp' = { op: "init", who: 0, arg: 0 },
    st' = {
      clock: 0, a: NoItem, b: NoItem, visible: true,
      admit: false, count: 0, org0: -1, org1: -1, blk: -1, reason: "none"
    },
    acc' = true,
  }

  action apply(op: str, who: int, arg: int, ok: bool, successor: St): bool = all {
    inp' = { op: op, who: who, arg: arg },
    acc' = ok,
    st' = if (ok) successor else st,
  }

  action issue(who: int): bool =
    apply("issue", who, 0, slotItem(st, who).n == 0, commit(st, who, 1, "open"))

  action settle(who: int, arg: int): bool =
    apply("settle", who, arg, slotItem(st, who).last == "open",
      commit(st, who, slotItem(st, who).n,
        if (arg == 1) "success" else if (arg == 2) "failure" else "uncertain"))

  // A newer attempt of an issued instance, including after an older success.
  action replace(who: int): bool =
    apply("replace", who, 0, slotItem(st, who).n > 0 and slotItem(st, who).n < 3 and slotItem(st, who).last != "open",
      commit(st, who, slotItem(st, who).n + 1, "open"))

  action revoke(who: int): bool =
    apply("revoke", who, 0, slotItem(st, who).last == "open", commit(st, who, slotItem(st, who).n, "revoked"))

  action restore(arg: int): bool =
    apply("restore", 0, arg, true, cleared({ ...st, visible: arg == 1 }))

  action choose(mode: int): bool =
    apply("select", 0, mode, true, if (mode == 1) required(st) else unreached(st))

  action reopen = apply("reopen", 0, 0, true, cleared(st))

  action step = {
    nondet who = oneOf(Set(0, 1))
    nondet outcome = oneOf(Set(1, 2, 3))
    nondet flag = oneOf(Set(0, 1))
    nondet mode = oneOf(Set(1, 2))
    any {
      issue(who),
      settle(who, outcome),
      replace(who),
      revoke(who),
      restore(flag),
      choose(mode),
      reopen,
    }
  }

  val safe = and {
    st.admit implies (st.a.last == "success" and st.b.last == "success" and st.count == 2),
    (not(st.admit)) implies (st.count == 0 and st.org0 == -1 and st.org1 == -1),
    (not(st.visible)) implies (st.reason == "none" and st.blk == -1),
    (st.reason == "none") implies (st.blk == -1),
    (st.blk == 0) implies (st.reason == word(st.a.last)),
    (st.blk == 1) implies (st.reason == word(st.b.last)),
  }

  // A newer failure shadows the older success of the second slot.
  run shadow_run = init
    .then(issue(0)).then(settle(0, 1))
    .then(issue(1)).then(settle(1, 1))
    .then(replace(1)).then(settle(1, 2))
    .then(choose(1))
    .expect(st.blk == 1 and st.reason == "latest_failed" and st.count == 0)

  // The failed sibling outranks the fenced one that came first.
  run sibling_run = init
    .then(issue(0)).then(issue(1))
    .then(revoke(0)).then(settle(1, 2))
    .then(choose(2))
    .expect(st.blk == 1 and st.reason == "latest_failed")

  run hidden_run = init
    .then(issue(0)).then(settle(0, 2))
    .then(restore(0)).then(choose(2))
    .expect(st.blk == -1 and st.reason == "none")
    .then(restore(1)).then(choose(2))
    .expect(st.blk == 0 and st.reason == "latest_failed")

  run repair_run = init
    .then(issue(0)).then(settle(0, 1))
    .then(issue(1)).then(settle(1, 2))
    .then(choose(1))
    .expect(st.blk == 1)
    .then(replace(1)).then(settle(1, 1))
    .then(choose(1))
    .expect(st.admit and st.blk == -1)

  run reuse_run = init
    .then(issue(1)).then(issue(0))
    .then(settle(1, 1)).then(settle(0, 1))
    .then(reopen).then(choose(1))
    .expect(st.admit and st.org0 == st.a.rev and st.org1 == st.b.rev and st.org0 != st.org1)
    .then(reopen).then(choose(1))
    .expect(st.admit and st.count == 2)
}
