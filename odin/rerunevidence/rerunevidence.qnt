// Quint model of deriving a run at a selected step (docs/migration/noko-rerun-evidence.md,
// "Checked admission" and "Publication and ownership"). The source run has three
// logical producers, a trigger (0) and two indexed workers (1 and 2) that feed a
// join. Each producer has at most two attempts. A selection is the join (1) or a
// worker (2). The join carries both worker origins in declaration order. A worker
// selection carries only the trigger and regenerates the wave.
//
// The model covers prepare, replace, settle and revoke of source attempts, the
// create decision with its refusal reasons, competing creation, issue, accept,
// cancel, crash and reopen of the child and revocation of the launch grant.
// Source operations are refused once a child exists, which is how a stale parent
// completion is refused.
//
// Child IDs are 0 to 3 and the source run is 2, so 0 and 2 are refused as a
// child ID. A delivery key is child * 10 + slot + 1. A child needs 1 ticket for
// the join selection and 3 for a worker selection.
//
// Out of model scope: file bytes, locks, journal framing and receipts. Those
// have native tests and real process tests. `safe` is written from the design
// text over the recorded state. The replay in odin/rerunevidence/replay applies
// each recorded input to the production decisions and compares every observable.
module rerunevidence {
  type P = { cnt: int, last: str, old: str, rev: int }
  type Inp = { op: str, who: int, arg: int }

  type Prefix = {
    phase: int, preserve: bool, parentClock: int, limit: int,
    first: int, second: int, received: int, published: int, starts: int
  }

  type St = {
    clock: int, pt: P, pa: P, pb: P,
    grant: str,
    child: int, sel: str, admit: bool, reason: str, blk: int,
    org0: int, org1: int, dl0: int, dl1: int, key0: int, key1: int,
    total: int, outcome: str, outstanding: int, crashed: bool,
    reserved: int, executed: int, accepted: int, imports: int, prefix: Prefix
  }

  var inp: Inp
  var st: St
  var acc: bool

  pure val SOURCE = 2
  pure val noP: P = { cnt: 0, last: "none", old: "none", rev: 0 }

  pure val initSt: St = {
    clock: 0, pt: noP, pa: noP, pb: noP,
    grant: "valid",
    child: 0, sel: "none", admit: false, reason: "none", blk: -1,
    org0: -1, org1: -1, dl0: -1, dl1: -1, key0: -1, key1: -1,
    total: 0, outcome: "none", outstanding: 0, crashed: false,
    reserved: 0, executed: 0, accepted: 0, imports: 0,
    prefix: { phase: 0, preserve: false, parentClock: 0, limit: 0,
      first: -1, second: -1, received: -1, published: 0, starts: 0 }
  }

  action commit(i: Inp, s: St, a: bool): bool = all {
    inp' = i,
    st' = s,
    acc' = a,
  }

  action init: bool = commit({ op: "init", who: 0, arg: 0 }, initSt, true)

  // ---------------------------------------------------------------------
  // Source history
  // ---------------------------------------------------------------------
  pure def pget(s: St, w: int): P =
    if (w == 0) s.pt else if (w == 1) s.pa else s.pb

  pure def pset(s: St, w: int, p: P): St =
    if (w == 0) { ...s, pt: p } else if (w == 1) { ...s, pa: p } else { ...s, pb: p }

  pure def outName(o: int): str =
    if (o == 1) "success" else if (o == 2) "failure" else "uncertain"

  pure def prepared(s: St, w: int): St =
    pset({ ...s, clock: s.clock + 1 }, w, { cnt: 1, last: "open", old: "none", rev: s.clock + 1 })

  pure def replaced(s: St, w: int): St = {
    val p = pget(s, w)
    pset({ ...s, clock: s.clock + 1 }, w, { cnt: 2, last: "open", old: p.last, rev: s.clock + 1 })
  }

  pure def settled(s: St, w: int, last: str): St = {
    val p = pget(s, w)
    pset({ ...s, clock: s.clock + 1 }, w, { ...p, last: last, rev: s.clock + 1 })
  }

  action prepare(w: int): bool =
    if (st.child == 0 and pget(st, w).cnt == 0)
      commit({ op: "prepare", who: w, arg: 0 }, prepared(st, w), true)
    else
      commit({ op: "prepare", who: w, arg: 0 }, st, false)

  // A replacement is a fresh attempt of the same logical instance.
  action replace(w: int): bool =
    if (st.child == 0 and pget(st, w).cnt == 1 and pget(st, w).last != "open")
      commit({ op: "replace", who: w, arg: 0 }, replaced(st, w), true)
    else
      commit({ op: "replace", who: w, arg: 0 }, st, false)

  action settle(w: int, o: int): bool =
    if (st.child == 0 and pget(st, w).last == "open")
      commit({ op: "settle", who: w, arg: o }, settled(st, w, outName(o)), true)
    else
      commit({ op: "settle", who: w, arg: o }, st, false)

  action revoke(w: int): bool =
    if (st.child == 0 and (pget(st, w).last == "open" or pget(st, w).last == "success"))
      commit({ op: "revoke", who: w, arg: 0 }, settled(st, w, "revoked"), true)
    else
      commit({ op: "revoke", who: w, arg: 0 }, st, false)

  // ---------------------------------------------------------------------
  // Create decision, written from the design text. The latest attempt is
  // chosen before success is examined.
  // ---------------------------------------------------------------------
  pure def reasonOf(p: P): str =
    if (p.cnt == 0) "missing"
    else if (p.last == "success") "none"
    else if (p.last == "failure") "failed"
    else if (p.last == "open") "open"
    else if (p.last == "revoked") "revoked"
    else "uncertain"

  pure def selReason(s: St, sel: int): str =
    if (sel == 1)
      (if (reasonOf(s.pa) != "none") reasonOf(s.pa) else reasonOf(s.pb))
    else
      reasonOf(s.pt)

  pure def selBlk(s: St, sel: int): int =
    if (sel == 1)
      (if (reasonOf(s.pa) != "none") 1 else if (reasonOf(s.pb) != "none") 2 else -1)
    else
      (if (reasonOf(s.pt) != "none") 0 else -1)

  pure def selName(sel: int): str = if (sel == 1) "join" else "worker"

  pure def refused(s: St, sel: int, r: str, b: int): St = {
    ...s, sel: selName(sel), admit: false, reason: r, blk: b,
    org0: -1, org1: -1, dl0: -1, dl1: -1, key0: -1, key1: -1
  }

  pure def created(s: St, sel: int, cid: int): St = {
    val r = selReason(s, sel)
    if (r != "none") refused(s, sel, r, selBlk(s, sel))
    else if (cid == 0 or cid == SOURCE) refused(s, sel, "bad_id", -1)
    else if (s.grant != "valid") refused(s, sel, "denied", -1)
    else if (sel == 1)
      { ...s, child: cid, sel: "join", admit: true, reason: "none", blk: -1,
        org0: s.pa.rev, org1: s.pb.rev, dl0: s.pa.rev, dl1: s.pb.rev,
        key0: cid * 10 + 1, key1: cid * 10 + 2,
        total: 1, outcome: "ready", imports: 2 }
    else
      { ...s, child: cid, sel: "worker", admit: true, reason: "none", blk: -1,
        org0: s.pt.rev, org1: -1, dl0: s.pt.rev, dl1: -1,
        key0: cid * 10 + 1, key1: -1,
        total: 3, outcome: "ready", imports: 1 }
  }

  // A second creator for the same run is refused and leaves the winner intact.
  action create(sel: int, cid: int): bool =
    if (st.child == 0)
      commit({ op: "create", who: sel, arg: cid }, created(st, sel, cid), true)
    else
      commit({ op: "create", who: sel, arg: cid }, st, false)

  action revokeGrant: bool =
    commit({ op: "revokeGrant", who: 0, arg: 0 }, { ...st, grant: "revoked" }, true)

  // ---------------------------------------------------------------------
  // Child execution
  // ---------------------------------------------------------------------
  action issue: bool =
    if (st.child != 0 and st.grant == "valid" and st.outcome == "ready" and not(st.crashed)
        and st.executed < st.total)
      commit({ op: "issue", who: 0, arg: 0 },
             { ...st, reserved: st.reserved + 1, executed: st.executed + 1, outstanding: 1,
               outcome: "running" }, true)
    else
      commit({ op: "issue", who: 0, arg: 0 }, st, false)

  action accept: bool =
    if (st.child != 0 and st.outcome == "running" and not(st.crashed))
      commit({ op: "accept", who: 0, arg: 0 },
             { ...st, accepted: st.accepted + 1, outstanding: 0,
               outcome: if (st.accepted + 1 == st.total) "pass" else "ready" }, true)
    else
      commit({ op: "accept", who: 0, arg: 0 }, st, false)

  action cancel: bool =
    if (st.child != 0 and (st.outcome == "ready" or st.outcome == "running"))
      commit({ op: "cancel", who: 0, arg: 0 }, { ...st, outcome: "cancelled" }, true)
    else
      commit({ op: "cancel", who: 0, arg: 0 }, st, false)

  action crash: bool =
    if (st.child != 0 and (st.outcome == "ready" or st.outcome == "running") and not(st.crashed))
      commit({ op: "crash", who: 0, arg: 0 }, { ...st, crashed: true }, true)
    else
      commit({ op: "crash", who: 0, arg: 0 }, st, false)

  // Reopen fences an issued effect that never settled. It is never retried.
  action reopen: bool =
    if (st.child != 0)
      commit({ op: "reopen", who: 0, arg: 0 },
             if (st.crashed)
               { ...st, crashed: false, outcome: if (st.outcome == "running") "ambiguous" else st.outcome }
             else
               st, true)
    else
      commit({ op: "reopen", who: 0, arg: 0 }, st, false)

  // 0 idle, 1 verified, 2 staged, 3 selected, 4 acknowledged,
  // 5 local reserve, 6 dispatch, 7 consumed, 8 lost ack, 9 inert.
  action prefixPrepare(preserve: int, limit: int): bool = {
    val input = { op: "prefixPrepare", who: preserve, arg: limit }
    if (st.prefix.phase == 0 and st.pa.last == "success" and st.pb.last == "success" and limit > 0)
      commit(input, { ...st, prefix: { ...st.prefix, phase: 1, preserve: preserve == 1,
        parentClock: st.clock, limit: limit } }, true)
    else commit(input, st, false)
  }

  action prefixStage: bool =
    prefixAdvance("prefixStage", 1, 2)

  action prefixSelect(fault: int): bool = {
    val input = { op: "prefixSelect", who: 0, arg: fault }
    if (st.prefix.phase == 2 and st.prefix.parentClock == st.clock and fault == 0)
      commit(input, { ...st, prefix: { ...st.prefix, phase: 3, published: 1,
        first: if (st.prefix.preserve) st.pa.rev else -1,
        second: if (st.prefix.preserve) st.pb.rev else -1,
        received: st.pb.rev } }, true)
    else commit(input, st, false)
  }

  action prefixAdvance(op: str, previous: int, destination: int): bool =
    if (st.prefix.phase == previous)
      commit({ op: op, who: 0, arg: 0 }, { ...st, prefix: { ...st.prefix, phase: destination } }, true)
    else commit({ op: op, who: 0, arg: 0 }, st, false)

  action prefixConsume: bool =
    if (st.prefix.phase == 6 and st.prefix.starts == 0 and st.prefix.limit > 0)
      commit({ op: "prefixConsume", who: 0, arg: 0 },
        { ...st, prefix: { ...st.prefix, phase: 7, starts: 1 } }, true)
    else commit({ op: "prefixConsume", who: 0, arg: 0 }, st, false)

  action prefixCut: bool =
    if (st.prefix.phase == 2) prefixAdvance("prefixCut", 2, 9)
    else prefixAdvance("prefixCut", 3, 8)

  action prefixReopen: bool =
    if (st.prefix.phase == 8 or st.prefix.phase == 3)
      prefixAdvance("prefixReopen", st.prefix.phase, 4)
    else commit({ op: "prefixReopen", who: 0, arg: 0 }, st, st.prefix.published == 1)

  action step: bool = any {
    all {
      nondet w = oneOf(Set(0, 1, 2))
      prepare(w)
    },
    all {
      nondet w = oneOf(Set(0, 1, 2))
      replace(w)
    },
    all {
      nondet w = oneOf(Set(0, 1, 2))
      nondet o = oneOf(Set(1, 2, 3))
      settle(w, o)
    },
    all {
      nondet w = oneOf(Set(0, 1, 2))
      revoke(w)
    },
    all {
      nondet sel = oneOf(Set(1, 2))
      nondet cid = oneOf(Set(0, 1, 2, 3))
      create(sel, cid)
    },
    revokeGrant,
    issue,
    accept,
    cancel,
    crash,
    reopen,
    all {
      nondet mode = oneOf(Set(0, 1))
      nondet limit = oneOf(Set(0, 1, 3))
      prefixPrepare(mode, limit)
    },
    prefixStage,
    all {
      nondet fault = oneOf(Set(0, 1, 2, 3))
      prefixSelect(fault)
    },
    prefixAdvance("prefixAck", 3, 4),
    prefixAdvance("prefixReserve", 4, 5),
    prefixAdvance("prefixDispatch", 5, 6),
    prefixConsume,
    prefixCut,
    prefixReopen,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------
  val safe = all {
    st.prefix.published <= 1,
    st.prefix.starts <= st.prefix.published,
    st.prefix.published == 0 implies (st.prefix.first == -1 and st.prefix.second == -1 and
      st.prefix.received == -1 and st.prefix.starts == 0),
    not(st.prefix.preserve) implies (st.prefix.first == -1 and st.prefix.second == -1),
    (st.prefix.published == 1 and st.prefix.preserve) implies
      (st.prefix.first > 0 and st.prefix.first != st.prefix.second and st.prefix.received == st.prefix.second),
    (st.prefix.starts == 1) implies (st.prefix.phase == 7 and st.prefix.limit > 0),
    (inp.op == "prefixSelect" and acc) implies (st.prefix.starts == 0 and st.prefix.phase == 3 and inp.arg == 0),
    // an absent child has no records, origins, deliveries or counts
    (st.child == 0) implies
      (not(st.admit) and st.org0 == -1 and st.org1 == -1 and st.dl0 == -1 and st.dl1 == -1
       and st.key0 == -1 and st.key1 == -1 and st.total == 0 and st.outcome == "none"
       and st.outstanding == 0 and not(st.crashed)
       and st.reserved == 0 and st.executed == 0 and st.accepted == 0 and st.imports == 0),
    // an admitted child names no refusal
    (st.child != 0) implies (st.admit and st.reason == "none" and st.blk == -1 and st.child != SOURCE),
    // a refusal names a selectable producer only for a history reason
    (not(st.admit) and st.reason != "none") implies
      (if (st.reason == "bad_id" or st.reason == "denied") (st.blk == -1) else (st.blk >= 0 and st.blk <= 2)),
    // a join carries the latest success of both workers in declaration order
    (st.child != 0 and st.sel == "join") implies
      (st.pa.last == "success" and st.pb.last == "success"
       and st.org0 == st.pa.rev and st.org1 == st.pb.rev and st.org0 != st.org1
       and st.imports == 2 and st.total == 1),
    (st.child != 0 and st.sel == "worker") implies
      (st.pt.last == "success" and st.org0 == st.pt.rev and st.org1 == -1
       and st.imports == 1 and st.total == 3),
    // deliveries are fresh per child and slot and cite their origin
    (st.child != 0) implies
      (st.dl0 == st.org0 and st.dl1 == st.org1 and st.key0 == st.child * 10 + 1
       and (st.org1 >= 0 implies st.key1 == st.child * 10 + 2)
       and (st.org1 < 0 implies st.key1 == -1)),
    // imports add no execution and each ticket is one reservation and one dispatch
    st.reserved == st.executed,
    st.executed == st.accepted + st.outstanding,
    st.outstanding <= 1,
    st.executed <= st.total,
    (st.outcome == "pass") implies (st.accepted == st.total and st.outstanding == 0),
    (st.outcome == "ambiguous") implies (st.outstanding == 1),
    (st.outcome == "running") implies (st.outstanding == 1),
    // a source attempt changes only before a child exists
    ((inp.op == "prepare" or inp.op == "replace" or inp.op == "settle" or inp.op == "revoke") and acc)
      implies (st.child == 0),
    // authority and cancellation are never overridden
    (inp.op == "issue" and acc) implies (st.grant == "valid" and st.outcome == "running" and not(st.crashed)),
    (inp.op == "accept" and acc) implies (st.outcome == "ready" or st.outcome == "pass"),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses. Revisions are the clock after each source step.
  // ---------------------------------------------------------------------

  // Workers settle in reverse. Declaration order still decides the origins.
  run join_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(prepare(1)).then(prepare(2)).then(settle(2, 1)).then(settle(1, 1))
    .then(create(1, 3))
    .expect(acc and st.child == 3 and st.admit and st.sel == "join" and st.org0 == 6 and st.org1 == 5
            and st.dl0 == 6 and st.dl1 == 5 and st.key0 == 31 and st.key1 == 32
            and st.imports == 2 and st.executed == 0 and st.total == 1 and safe)
    .then(issue).expect(acc and st.outcome == "running" and st.executed == 1 and st.reserved == 1 and safe)
    .then(accept).expect(st.outcome == "pass" and st.accepted == 1 and st.executed == 1 and st.imports == 2 and safe)

  // Selecting a worker regenerates the whole wave from the trigger.
  run worker_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(prepare(1)).then(prepare(2)).then(settle(2, 1)).then(settle(1, 1))
    .then(create(2, 3))
    .expect(acc and st.child == 3 and st.sel == "worker" and st.org0 == 2 and st.org1 == -1
            and st.key0 == 31 and st.key1 == -1 and st.imports == 1 and st.total == 3 and safe)
    .then(issue).then(accept)
    .expect(st.outcome == "ready" and st.accepted == 1 and safe)
    .then(issue).then(accept).then(issue).then(accept)
    .expect(st.outcome == "pass" and st.accepted == 3 and st.executed == 3 and st.reserved == 3
            and st.imports == 1 and safe)

  // A failed replacement shadows the older success. The producer is named and
  // the worker selection still regenerates from the trigger.
  run stale_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(prepare(1)).then(settle(1, 1))
    .then(prepare(2)).then(settle(2, 1))
    .then(replace(1)).then(settle(1, 2))
    .then(create(1, 3))
    .expect(acc and not(st.admit) and st.reason == "failed" and st.blk == 1 and st.child == 0
            and st.org0 == -1 and st.imports == 0 and st.pa.old == "success" and safe)
    .then(create(2, 3))
    .expect(acc and st.admit and st.sel == "worker" and st.child == 3 and st.org0 == 2 and safe)

  // Revocation, an open replacement and an uncertain outcome each shadow success.
  run shadow_run = init
    .then(prepare(1)).then(settle(1, 1))
    .then(prepare(2)).then(settle(2, 1))
    .then(revoke(2))
    .then(create(1, 3))
    .expect(acc and not(st.admit) and st.reason == "revoked" and st.blk == 2 and safe)
    .then(replace(2))
    .then(create(1, 3))
    .expect(not(st.admit) and st.reason == "open" and st.blk == 2 and safe)
    .then(settle(2, 3))
    .then(create(1, 3))
    .expect(not(st.admit) and st.reason == "uncertain" and st.blk == 2 and st.pb.old == "revoked" and safe)

  // A missing producer is refused and selectable.
  run missing_run = init
    .then(create(2, 3))
    .expect(acc and not(st.admit) and st.reason == "missing" and st.blk == 0 and safe)
    .then(prepare(1)).then(settle(1, 1))
    .then(create(1, 3))
    .expect(not(st.admit) and st.reason == "missing" and st.blk == 2 and st.child == 0 and safe)

  // A child ID that is zero or the source run is refused before any record.
  run bad_id_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 2))
    .expect(acc and not(st.admit) and st.reason == "bad_id" and st.blk == -1 and st.child == 0 and safe)
    .then(create(2, 0))
    .expect(not(st.admit) and st.reason == "bad_id" and st.child == 0 and safe)
    .then(create(2, 1))
    .expect(st.admit and st.child == 1 and st.key0 == 11 and safe)

  // A revoked launch grant refuses creation and refuses issue for a created child.
  run denied_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(revokeGrant)
    .then(create(2, 3))
    .expect(acc and not(st.admit) and st.reason == "denied" and st.child == 0 and st.imports == 0 and safe)

  run grant_revoked_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 3))
    .then(revokeGrant)
    .then(issue)
    .expect(not(acc) and st.executed == 0 and st.outcome == "ready" and safe)

  // Two creators. One winner and the loser changes nothing.
  run competing_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 1))
    .expect(acc and st.child == 1 and st.key0 == 11 and safe)
    .then(create(2, 3))
    .expect(not(acc) and st.child == 1 and st.key0 == 11 and st.imports == 1 and safe)
    .then(create(2, 1))
    .expect(not(acc) and st.child == 1 and st.imports == 1 and safe)

  // A stale parent completion cannot change a run that has a live child.
  run stale_parent_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 1))
    .then(replace(0)).expect(not(acc) and st.pt.cnt == 1 and st.pt.last == "success" and safe)
    .then(revoke(0)).expect(not(acc) and st.pt.last == "success" and safe)
    .then(prepare(1)).expect(not(acc) and st.pa.cnt == 0 and safe)

  // Uncertain dispatch. A crash with a ticket out fences it on reopen.
  run uncertain_dispatch_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 3))
    .then(issue).then(crash)
    .expect(acc and st.crashed and st.outcome == "running" and st.executed == 1 and safe)
    .then(accept).expect(not(acc) and st.accepted == 0 and safe)
    .then(issue).expect(not(acc) and st.executed == 1 and safe)
    .then(reopen)
    .expect(acc and not(st.crashed) and st.outcome == "ambiguous" and st.executed == 1 and st.accepted == 0 and safe)
    .then(issue).expect(not(acc) and st.executed == 1 and safe)
    .then(accept).expect(not(acc) and st.accepted == 0 and safe)

  // Cancellation keeps its priority over a late completion.
  run cancel_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 3))
    .then(issue).then(cancel)
    .expect(acc and st.outcome == "cancelled" and st.executed == 1 and safe)
    .then(accept).expect(not(acc) and st.accepted == 0 and safe)
    .then(issue).expect(not(acc) and st.executed == 1 and safe)

  // One ticket is out at a time. A second issue is refused.
  run duplicate_issue_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 3))
    .then(issue).then(issue)
    .expect(not(acc) and st.executed == 1 and st.reserved == 1 and st.outcome == "running" and safe)
    .then(accept).then(issue)
    .expect(acc and st.executed == 2 and st.accepted == 1 and safe)

  // A crash between tickets keeps confirmed results and grants fresh authority.
  run crash_between_run = init
    .then(prepare(0)).then(settle(0, 1))
    .then(create(2, 3))
    .then(issue).then(accept).then(crash)
    .then(reopen)
    .expect(acc and not(st.crashed) and st.outcome == "ready" and st.accepted == 1 and st.executed == 1 and safe)
    .then(issue)
    .expect(acc and st.executed == 2 and st.outcome == "running" and safe)

  // Reopen after a passing child changes nothing.
  run reopen_stable_run = init
    .then(prepare(1)).then(settle(1, 1))
    .then(prepare(2)).then(settle(2, 1))
    .then(create(1, 1))
    .then(issue).then(accept)
    .then(reopen)
    .expect(acc and st.outcome == "pass" and st.accepted == 1 and st.executed == 1 and st.imports == 2
            and st.key0 == 11 and st.key1 == 12 and safe)

  action prefixParent: bool = init
    .then(prepare(1)).then(settle(1, 1))
    .then(prepare(2)).then(settle(2, 1))

  run prefix_stale_and_cut_run = prefixParent
    .then(prefixPrepare(1, 1)).then(prefixStage)
    .then(prefixSelect(1)).expect(all { not(acc), safe })
    .then(prefixSelect(2)).expect(all { not(acc), safe })
    .then(prefixSelect(3)).expect(all { not(acc), safe })
    .then(prepare(0))
    .then(prefixSelect(0)).expect(all { not(acc), safe })
    .then(prefixCut)
    .then(prefixReopen).expect(all { not(acc), safe })

  run prefix_preserved_reopened_run = prefixParent
    .then(prefixPrepare(1, 1)).then(prefixStage).then(prefixSelect(0))
    .expect(st.prefix.first == 2 and st.prefix.second == 4 and st.prefix.starts == 0 and safe)
    .then(prefixCut).then(prefixReopen)
    .then(prefixAdvance("prefixReserve", 4, 5)).then(prefixAdvance("prefixDispatch", 5, 6))
    .then(prefixConsume).then(prefixReopen).then(prefixConsume)
    .expect(not(acc) and st.prefix.starts == 1 and safe)

  run prefix_fresh_limited_run = prefixParent
    .then(prefixPrepare(0, 0)).expect(all { not(acc), safe })
    .then(prefixPrepare(0, 1)).then(prefixStage).then(prefixSelect(0))
    .expect(st.prefix.published == 1 and st.prefix.received == 4 and safe)
}
