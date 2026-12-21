// Quint model of the confirmed session comparison (docs/migration/noko-session-diff.md,
// "One confirmed interval"). It models the shared store lock, a cooperating
// writer that needs the exclusive lock, same-user edits that ignore the lock,
// pinned identity replacement, the two captures, the second full pass, the
// final fence and publication. Store content is one of five abstract run codes.
//
//   0 base run           1 same meaning as 0 under another chain
//   2 changed result     3 incompatible definition      4 one extra row
//
// Every side also has a chain counter that grows on each write, so two runs of
// identical meaning always carry distinct chains and equality may not use them.
//
// Out of model scope: file bytes, descriptors, the journal fold and the
// sealed stream validation. Those have native tests and real process tests.
// `safe` is written from the design text over the recorded state. The replay
// in odin/sessiondiff/replay applies each recorded fence to the production
// confirm and compare procedures and compares every observable.
module sessiondiff {
  type Inp = { op: str, side: int, arg: int }

  type St = {
    lock: str,
    genL: int, genR: int, cL: int, cR: int, chL: int, chR: int,
    validL: bool, validR: bool, replaced: bool, selfMode: bool,
    capL: int, capR: int, snapL: int, snapR: int, snapChL: int, snapChR: int,
    secL: int, secR: int, pubL: int, pubR: int,
    heldAtFence: bool, verdict: str, published: bool,
    equal: bool, compatible: bool, changed: int, added: int, removed: int,
    revEqual: bool, revAdded: int, revRemoved: int
  }

  var inp: Inp
  var st: St
  var acc: bool

  pure def initSt(me: bool): St = {
    lock: "free",
    genL: 1, genR: 1, cL: 0, cR: 0, chL: 10, chR: 20,
    validL: true, validR: true, replaced: false, selfMode: me,
    capL: -1, capR: -1, snapL: -1, snapR: -1, snapChL: -1, snapChR: -1,
    secL: -1, secR: -1, pubL: -1, pubR: -1,
    heldAtFence: false, verdict: "none", published: false,
    equal: false, compatible: false, changed: 0, added: 0, removed: 0,
    revEqual: false, revAdded: 0, revRemoved: 0
  }

  // ---------------------------------------------------------------------
  // Meaning of the codes, written from the design text.
  // ---------------------------------------------------------------------
  pure def defOf(c: int): int = if (c == 3) 2 else 1
  pure def resOf(c: int): int = if (c == 2) 2 else 1
  pure def hasSecond(c: int): bool = c == 4
  pure def compatOf(a: int, b: int): bool = defOf(a) == defOf(b)
  pure def eqOf(a: int, b: int): bool =
    compatOf(a, b) and resOf(a) == resOf(b) and hasSecond(a) == hasSecond(b)
  pure def changedOf(a: int, b: int): int =
    if (compatOf(a, b) and resOf(a) != resOf(b)) 1 else 0
  pure def addedOf(a: int, b: int): int =
    if (compatOf(a, b) and hasSecond(b) and not(hasSecond(a))) 1 else 0

  // The publication rule: every evidence item must hold.
  pure def confirmed(held: bool, lv: bool, rv: bool, ls: bool, rsb: bool, pins: bool): bool =
    held and lv and rv and ls and rsb and pins

  pure def sideOf(s: St, side: int): int = if (s.selfMode) 0 else side

  pure def bump(s: St, side: int, v: int): St =
    if (sideOf(s, side) == 0)
      { ...s, genL: s.genL + 1, cL: v, chL: s.chL + 1 }
    else
      { ...s, genR: s.genR + 1, cR: v, chR: s.chR + 1 }

  action commit(i: Inp, s: St, a: bool): bool = all {
    inp' = i,
    st' = s,
    acc' = a,
  }

  action initWith(me: bool): bool =
    commit({ op: "init", side: 0, arg: if (me) 1 else 0 }, initSt(me), true)

  action init: bool = {
    nondet me = oneOf(Set(true, false))
    initWith(me)
  }

  action lockShared: bool =
    if (st.lock == "free")
      commit({ op: "lockShared", side: 0, arg: 0 }, { ...st, lock: "reader" }, true)
    else
      commit({ op: "lockShared", side: 0, arg: 0 }, st, false)

  // An external cooperating writer takes the exclusive lock only when free.
  action writerAcquire: bool =
    if (st.lock == "free")
      commit({ op: "writerAcquire", side: 0, arg: 0 }, { ...st, lock: "writer" }, true)
    else
      commit({ op: "writerAcquire", side: 0, arg: 0 }, st, false)

  action writerPublish(side: int, v: int): bool =
    if (st.lock == "writer")
      commit({ op: "writerPublish", side: side, arg: v }, bump(st, side, v), true)
    else
      commit({ op: "writerPublish", side: side, arg: v }, st, false)

  action writerRelease: bool =
    if (st.lock == "writer")
      commit({ op: "writerRelease", side: 0, arg: 0 }, { ...st, lock: "free" }, true)
    else
      commit({ op: "writerRelease", side: 0, arg: 0 }, st, false)

  // A same-user edit that ignores the advisory lock.
  action rogueEdit(side: int, v: int): bool =
    commit({ op: "rogueEdit", side: side, arg: v }, bump(st, side, v), true)

  // Identity replacement of a pinned name, even with identical bytes.
  // Replacement and corruption are modeled only before the fence. The confirmed
  // interval ends at the fence, so later damage is out of scope and refused.
  action rogueReplace: bool =
    if (st.verdict == "none")
      commit({ op: "rogueReplace", side: 0, arg: 0 }, { ...st, replaced: true }, true)
    else
      commit({ op: "rogueReplace", side: 0, arg: 0 }, st, false)

  action corrupt(side: int): bool =
    if (st.verdict == "none")
      commit({ op: "corrupt", side: side, arg: 0 },
             if (sideOf(st, side) == 0) { ...st, validL: false } else { ...st, validR: false }, true)
    else
      commit({ op: "corrupt", side: side, arg: 0 }, st, false)

  action captureLeft: bool =
    if (st.lock == "reader" and st.capL < 0)
      commit({ op: "captureLeft", side: 0, arg: 0 },
             { ...st, capL: st.genL, snapL: st.cL, snapChL: st.chL }, true)
    else
      commit({ op: "captureLeft", side: 0, arg: 0 }, st, false)

  action captureRight: bool =
    if (st.lock == "reader" and st.capR < 0)
      commit({ op: "captureRight", side: 1, arg: 0 },
             if (st.selfMode)
               { ...st, capR: st.genL, snapR: st.cL, snapChR: st.chL }
             else
               { ...st, capR: st.genR, snapR: st.cR, snapChR: st.chR }, true)
    else
      commit({ op: "captureRight", side: 1, arg: 0 }, st, false)

  action secondPass: bool =
    if (st.lock == "reader" and st.capL >= 0 and st.capR >= 0 and st.secL < 0)
      commit({ op: "secondPass", side: 0, arg: 0 },
             { ...st, secL: st.genL, secR: if (st.selfMode) st.genL else st.genR }, true)
    else
      commit({ op: "secondPass", side: 0, arg: 0 }, st, false)

  // The final fence: the one place a report may become output.
  pure def fenced(s: St): St = {
    val rv = if (s.selfMode) s.validL else s.validR
    val pr = if (s.selfMode) s.genL else s.genR
    // Pins hold only when no name was replaced and nothing moved since the second pass.
    val pins = not(s.replaced) and s.genL == s.secL and pr == s.secR
    val ok = confirmed(s.lock == "reader", s.validL, rv, s.secL == s.capL, s.secR == s.capR, pins)
    if (ok)
      { ...s, heldAtFence: true, verdict: "confirm", published: true, pubL: s.genL, pubR: pr,
        equal: eqOf(s.snapL, s.snapR), compatible: compatOf(s.snapL, s.snapR),
        changed: changedOf(s.snapL, s.snapR), added: addedOf(s.snapL, s.snapR),
        removed: addedOf(s.snapR, s.snapL),
        revEqual: eqOf(s.snapR, s.snapL), revAdded: addedOf(s.snapR, s.snapL),
        revRemoved: addedOf(s.snapL, s.snapR) }
    else
      { ...s, heldAtFence: s.lock == "reader", verdict: "reject", pubL: s.genL, pubR: pr }
  }

  action fence: bool =
    if (st.secL >= 0 and st.verdict == "none")
      commit({ op: "fence", side: 0, arg: 0 }, fenced(st), true)
    else
      commit({ op: "fence", side: 0, arg: 0 }, st, false)

  action release: bool =
    if (st.lock == "reader" and st.verdict != "none")
      commit({ op: "release", side: 0, arg: 0 }, { ...st, lock: "free" }, true)
    else
      commit({ op: "release", side: 0, arg: 0 }, st, false)

  action step: bool = any {
    lockShared,
    writerAcquire,
    all {
      nondet s = oneOf(Set(0, 1))
      nondet v = oneOf(Set(0, 1, 2, 3, 4))
      writerPublish(s, v)
    },
    writerRelease,
    all {
      nondet s = oneOf(Set(0, 1))
      nondet v = oneOf(Set(0, 1, 2, 3, 4))
      rogueEdit(s, v)
    },
    rogueReplace,
    all {
      nondet s = oneOf(Set(0, 1))
      corrupt(s)
    },
    captureLeft,
    captureRight,
    secondPass,
    fence,
    release,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val safe = all {
    st.published == (st.verdict == "confirm"),
    // no output of any kind on rejection or before the fence
    (st.verdict != "confirm") implies
      (not(st.equal) and not(st.compatible) and st.changed == 0 and st.added == 0 and st.removed == 0
       and not(st.revEqual) and st.revAdded == 0 and st.revRemoved == 0),
    // a published report describes one common instant of both sides
    st.published implies
      (st.heldAtFence and st.pubL == st.capL and st.pubR == st.capR and
       st.secL == st.capL and st.secR == st.capR and not(st.replaced) and st.validL and
       (st.selfMode or st.validR)),
    // equality is semantic: chains never decide it
    st.published implies st.equal == eqOf(st.snapL, st.snapR),
    // self comparison is equal when confirmed
    (st.published and st.selfMode) implies st.equal,
    // reversal keeps equality and exchanges added with removed
    st.published implies
      (st.equal == st.revEqual and st.added == st.revRemoved and st.removed == st.revAdded),
    // a cooperating writer publishes only while it holds the lock alone
    (inp.op == "writerPublish" and acc) implies st.lock == "writer",
    // captures happen only under the shared lock
    (st.capL >= 0 or st.capR >= 0) implies (st.lock == "reader" or st.verdict != "none"),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  // Clean success, same meaning, distinct chains.
  run clean_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .expect(st.published and st.equal and st.compatible and st.chL != st.chR and st.added == 0 and safe)
    .then(release).expect(st.lock == "free" and safe)

  // A writer holds the lock: the reader is rejected and nothing is published.
  run contention_run = initWith(false)
    .then(writerAcquire).then(lockShared).expect(not(acc) and st.lock == "writer")
    .then(captureLeft).expect(not(acc))
    .then(fence).expect(not(acc) and not(st.published) and safe)
    .then(writerRelease).then(lockShared).expect(acc and st.lock == "reader")

  // A cooperating writer is excluded while the reader holds the lock.
  run writer_blocked_run = initWith(false)
    .then(lockShared).then(captureLeft)
    .then(writerAcquire).expect(not(acc) and st.lock == "reader")
    .then(writerPublish(1, 2)).expect(not(acc) and st.cR == 0)
    .then(captureRight).then(secondPass).then(fence)
    .expect(st.published and st.equal and safe)

  // A writer publishes before the read, then the pair differs in one result.
  run changed_result_run = initWith(false)
    .then(writerAcquire).then(writerPublish(1, 2)).then(writerRelease)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .expect(st.published and not(st.equal) and st.compatible and st.changed == 1 and st.added == 0 and safe)

  run incompatible_run = initWith(false)
    .then(writerAcquire).then(writerPublish(1, 3)).then(writerRelease)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .expect(st.published and not(st.equal) and not(st.compatible) and safe)

  run added_row_run = initWith(false)
    .then(writerAcquire).then(writerPublish(1, 4)).then(writerRelease)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .expect(st.published and st.added == 1 and st.removed == 0 and st.revRemoved == 1 and st.revAdded == 0 and safe)

  // A same-user edit of the left side after capture: the second pass sees it.
  run stale_side_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight)
    .then(rogueEdit(0, 1)).then(secondPass).then(fence)
    .expect(st.verdict == "reject" and not(st.published) and safe)

  // Mixed generations: the left head moves while the right is read.
  run mixed_generations_run = initWith(false)
    .then(lockShared).then(captureLeft)
    .then(rogueEdit(0, 2)).then(captureRight).then(secondPass).then(fence)
    .expect(st.verdict == "reject" and st.capL != st.genL and not(st.published) and safe)

  // A same-user edit after the second pass is caught by the pins.
  run late_edit_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass)
    .then(rogueEdit(1, 0)).then(fence)
    .expect(st.verdict == "reject" and not(st.published) and safe)

  // Identical bytes under a replaced inode still reject.
  run replacement_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass)
    .then(rogueReplace).then(fence)
    .expect(st.verdict == "reject" and not(st.published) and safe)

  run corrupt_side_run = initWith(false)
    .then(lockShared).then(captureLeft).then(corrupt(1)).then(captureRight).then(secondPass).then(fence)
    .expect(st.verdict == "reject" and not(st.published) and safe)

  // Regression for safe seed 0x3d315. Damage after the fence is refused and the
  // published evidence and report stay exactly as recorded. The minimized
  // trace is odin/sessiondiff/tests/post_fence_corrupt.itf.json.
  run post_fence_corrupt_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .expect(st.published and st.validL and st.validR and st.heldAtFence and st.equal and safe)
    .then(corrupt(0))
    .expect(not(acc) and inp.op == "corrupt" and st.verdict == "confirm" and st.published
            and st.validL and st.validR and not(st.replaced) and st.heldAtFence
            and st.pubL == st.capL and st.pubR == st.capR and st.equal and st.compatible and st.revEqual
            and safe)

  // The same refusal for a replaced name after the fence.
  run post_fence_replace_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .then(rogueReplace)
    .expect(not(acc) and inp.op == "rogueReplace" and st.verdict == "confirm" and st.published
            and not(st.replaced) and st.pubL == st.capL and st.pubR == st.capR and st.equal and safe)

  // Damage before the fence still rejects and no report escapes.
  run pre_fence_damage_run = initWith(false)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass)
    .then(corrupt(0)).expect(acc and not(st.validL))
    .then(fence)
    .expect(st.verdict == "reject" and not(st.published) and not(st.equal) and not(st.compatible) and safe)

  // Self comparison needs confirmation and then reports equality.
  run self_run = initWith(true)
    .then(lockShared).then(captureLeft).then(captureRight).then(secondPass).then(fence)
    .expect(st.published and st.equal and st.compatible and st.changed == 0 and safe)
}
