// Quint model of RC4 single-shot ownership transfer
// (docs/migration/noko-claim-ownership-transfer.md). One routine, two owners,
// two revisions, two occurrences, a queue, authority with a lease, a request
// history and an effect sequence.
//
// Model generation 3 is the signed 64-bit maximum in the replay. The execution
// ID of a binding is its generation. `reuse` asks a transfer to reuse the
// current execution ID. `forged` changes one field of the expected binding.
// `lost` drops the reply after commit.
//
// The decisions below are written from the design text. The replay in
// tests/claim_transfer/replay rebuilds every state from the inputs alone and
// decides with odin/eventstore/policy.
module claim {
  pure val MAXG: int = 3

  type Inp = {
    op: str, rid: int, occ: int, gen: int, cand: int, forged: bool, auth: bool,
    owner: int, rev: int, deadline: int, route: int, reuse: bool, now: int, lost: bool
  }
  type Binding = { owner: int, rev: int, deadline: int, route: int }
  type Cand = { occ: int, gen: int, state: int }
  type Eff = { gen: int, cand: int }
  type ClaimRecord ={ used: bool, args: Inp, res: str, cand: int }

  type St = {
    gen: int,
    b1: Binding, b2: Binding, b3: Binding,
    c1: Cand, c2: Cand, c3: Cand, c4: Cand, c5: Cand, c6: Cand,
    e1: Eff, e2: Eff,
    inserts: int,
    r1: ClaimRecord, r2: ClaimRecord, r3: ClaimRecord, r4: ClaimRecord,
    r5: ClaimRecord, r6: ClaimRecord, r7: ClaimRecord, r8: ClaimRecord,
    res: str, replayed: bool
  }

  var inp: Inp
  var st: St

  pure val base: Inp = {
    op: "init", rid: 0, occ: 0, gen: 0, cand: 0, forged: false, auth: false,
    owner: 0, rev: 0, deadline: 0, route: 0, reuse: false, now: 0, lost: false
  }
  pure val noBinding: Binding = { owner: 0, rev: 0, deadline: 0, route: 0 }
  pure val noCand: Cand = { occ: 0, gen: 0, state: 0 }
  pure val noEff: Eff = { gen: 0, cand: 0 }
  pure val noRec: ClaimRecord ={ used: false, args: base, res: "", cand: 0 }

  pure val initSt: St = {
    gen: 1,
    b1: { owner: 0, rev: 1, deadline: 5, route: 0 }, b2: noBinding, b3: noBinding,
    c1: noCand, c2: noCand, c3: noCand, c4: noCand, c5: noCand, c6: noCand,
    e1: noEff, e2: noEff,
    inserts: 0,
    r1: noRec, r2: noRec, r3: noRec, r4: noRec, r5: noRec, r6: noRec, r7: noRec, r8: noRec,
    res: "init", replayed: false
  }

  pure def binding(s: St, g: int): Binding =
    if (g == 1) s.b1 else if (g == 2) s.b2 else s.b3
  pure def putBinding(s: St, g: int, b: Binding): St =
    if (g == 1) { ...s, b1: b } else if (g == 2) { ...s, b2: b } else { ...s, b3: b }

  pure def cand(s: St, i: int): Cand =
    if (i == 1) s.c1 else if (i == 2) s.c2 else if (i == 3) s.c3
    else if (i == 4) s.c4 else if (i == 5) s.c5 else if (i == 6) s.c6 else noCand
  pure def putCand(s: St, i: int, c: Cand): St =
    if (i == 1) { ...s, c1: c } else if (i == 2) { ...s, c2: c } else if (i == 3) { ...s, c3: c }
    else if (i == 4) { ...s, c4: c } else if (i == 5) { ...s, c5: c } else { ...s, c6: c }

  pure def eff(s: St, occ: int): Eff = if (occ == 1) s.e1 else s.e2
  pure def putEff(s: St, occ: int, e: Eff): St =
    if (occ == 1) { ...s, e1: e } else { ...s, e2: e }

  pure def rec(s: St, i: int): ClaimRecord =
    if (i == 1) s.r1 else if (i == 2) s.r2 else if (i == 3) s.r3 else if (i == 4) s.r4
    else if (i == 5) s.r5 else if (i == 6) s.r6 else if (i == 7) s.r7 else s.r8
  pure def putRec(s: St, i: int, r: ClaimRecord): St =
    if (i == 1) { ...s, r1: r } else if (i == 2) { ...s, r2: r } else if (i == 3) { ...s, r3: r }
    else if (i == 4) { ...s, r4: r } else if (i == 5) { ...s, r5: r } else if (i == 6) { ...s, r6: r }
    else if (i == 7) { ...s, r7: r } else { ...s, r8: r }

  pure def refuse(s: St, why: str): St = { ...s, res: why, replayed: false }

  // Persist the request with its exact arguments. A lost reply changes only
  // what the caller sees.
  pure def record(s: St, i: Inp, res: str, c: int): St = {
    val stored = putRec(s, i.rid, { used: true, args: { ...i, lost: false }, res: res, cand: c })
    { ...stored, res:if (i.lost) "uncertain" else res, replayed: false }
  }

  pure def slotOf(s: St, occ: int, g: int): int =
    if (s.c1.occ == occ and s.c1.gen == g) 1
    else if (s.c2.occ == occ and s.c2.gen == g) 2
    else if (s.c3.occ == occ and s.c3.gen == g) 3
    else if (s.c4.occ == occ and s.c4.gen == g) 4
    else if (s.c5.occ == occ and s.c5.gen == g) 5
    else if (s.c6.occ == occ and s.c6.gen == g) 6
    else 0

  pure def freeSlot(s: St): int =
    if (s.c1.occ == 0) 1 else if (s.c2.occ == 0) 2 else if (s.c3.occ == 0) 3
    else if (s.c4.occ == 0) 4 else if (s.c5.occ == 0) 5 else 6

  pure def enqueue(s: St, i: Inp): St =
    if (i.forged or i.gen > s.gen) refuse(s, "unknown_binding")
    else if (i.gen < s.gen) record(s, i, "superseded", 0)
    else if (eff(s, i.occ).gen > 0) record(s, i, "skipped_won", 0)
    else if (i.now >= binding(s, i.gen).deadline) record(s, i, "skipped_expired", 0)
    else {
      val old = slotOf(s, i.occ, i.gen)
      val slot = if (old > 0) old else freeSlot(s)
      val queued = if (old > 0) s else putCand(s, slot, { occ: i.occ, gen: i.gen, state: 0 })
      record(queued,i, "queued", slot)
    }

  pure def supersede(c: Cand): Cand =
    if (c.occ > 0 and c.state == 0) { ...c, state: 2 } else c

  pure def transfer(s: St, i: Inp): St = {
    val cur = binding(s, s.gen)
    if (not(i.auth)) refuse(s, "not_authorized")
    else if (i.forged or i.gen > s.gen) refuse(s, "unknown_binding")
    else if (i.gen < s.gen) record(s, i, "superseded", 0)
    else if (i.owner == cur.owner or i.reuse) refuse(s, "reused_identity")
    else if (cur.route == 1 and i.route == 0) refuse(s, "privilege_expansion")
    else if (i.now >= i.deadline) refuse(s, "invalid_input")
    else if (s.gen >= MAXG) refuse(s, "exhausted")
    else {
      val g = s.gen + 1
      val bound = putBinding(s, g, { owner: i.owner, rev: i.rev, deadline: i.deadline, route: i.route })
      val closed = {
        ...bound, gen: g,
        c1: supersede(bound.c1), c2: supersede(bound.c2), c3: supersede(bound.c3),
        c4: supersede(bound.c4), c5: supersede(bound.c5), c6: supersede(bound.c6)
      }
      record(closed, i, "transferred", 0)
    }
  }

  pure def dispatch(s: St, i: Inp): St = {
    val c = cand(s, i.cand)
    if (c.occ == 0 or c.occ != i.occ) refuse(s, "unknown_candidate")
    else if (i.forged or i.gen != c.gen) refuse(s, "unknown_binding")
    else if (not(i.auth)) refuse(s, "not_authorized")
    else if (binding(s, c.gen).route == 1) refuse(s, "remote_only")
    else if (c.gen < s.gen) record(s, i, "superseded", i.cand)
    else if (eff(s, i.occ).gen > 0 or c.state == 1) record(s, i, "skipped_won", i.cand)
    else if (c.state == 3 or i.now >= binding(s, c.gen).deadline)
      record(putCand(s, i.cand, { ...c, state: 3 }), i, "skipped_expired", i.cand)
    else {
      val won = putCand(putEff(s, i.occ, { gen: c.gen, cand: i.cand }), i.cand, { ...c, state: 1 })
      record({ ...won, inserts: won.inserts + 1 }, i, "claimed", i.cand)
    }
  }

  pure def apply(s: St, i: Inp): St =
    if (rec(s, i.rid).used) {
      if (rec(s, i.rid).args == { ...i, lost: false }) { ...s, res: rec(s, i.rid).res, replayed: true }
      else refuse(s, "request_conflict")
    }
    else if (i.op == "enqueue") enqueue(s, i)
    else if (i.op == "transfer") transfer(s, i)
    else dispatch(s, i)

  action init = all { inp' = base, st' = initSt }
  action fire(i: Inp): bool = all { inp' = i, st' = apply(st, i) }

  action step = {
    nondet op = Set("enqueue", "transfer", "claim").oneOf()
    nondet rid = 1.to(8).oneOf()
    nondet occ = 1.to(2).oneOf()
    nondet gen = 1.to(st.gen).oneOf()
    nondet slot = 1.to(3).oneOf()
    nondet noise = 1.to(8).oneOf()
    nondet owner = 0.to(1).oneOf()
    nondet rev = 1.to(2).oneOf()
    nondet deadline = Set(5, 9).oneOf()
    nondet route = Set(0, 1).oneOf()
    nondet now = Set(1, 4, 5, 6).oneOf()
    nondet lost = Set(false, true).oneOf()
    fire({
      op: op, rid: rid, occ: occ, gen: gen, cand: if (op == "claim") slot else 0,
      forged: noise == 1, auth: noise != 2,
      owner: owner, rev: rev, deadline: deadline, route: if (noise > 5) route else 0,
      reuse: noise == 3, now: now, lost: lost
    })
  }

  val safe: bool = and {
    st.gen <= MAXG,
    st.inserts == (if (st.e1.gen > 0) 1 else 0) + (if (st.e2.gen > 0) 1 else 0),
    st.e1.gen == 0 or (cand(st, st.e1.cand).state == 1 and cand(st, st.e1.cand).gen == st.e1.gen and binding(st, st.e1.gen).route == 0),
    st.e2.gen == 0 or (cand(st, st.e2.cand).state == 1 and cand(st, st.e2.cand).gen == st.e2.gen and binding(st, st.e2.gen).route == 0),
    1.to(6).forall(i => cand(st, i).occ == 0 or cand(st, i).state != 0 or cand(st, i).gen == st.gen)
  }

  // Deterministic witnesses.
  pure def enq(rid: int, g: int, now: int): Inp =
    { ...base, op: "enqueue", rid: rid, occ: 1, gen: g, now: now }
  pure def clm(rid: int, g: int, c: int, now: int): Inp =
    { ...base, op: "claim", rid: rid, occ: 1, gen: g, cand: c, auth: true, now: now }
  pure def xfer(rid: int, g: int, owner: int, route: int): Inp =
    { ...base, op: "transfer", rid: rid, gen: g, auth: true, owner: owner, rev: 2, deadline: 9, route: route, now: 2 }

  run superseded_run =
    init
      .then(fire(enq(1, 1, 1))).expect(st.res == "queued")
      .then(fire(xfer(2, 1, 1, 0))).expect(st.res == "transferred")
      .then(fire(enq(3, 2, 3))).expect(st.res == "queued")
      .then(fire(clm(4, 2, 2, 3))).expect(st.res == "claimed")
      .then(fire(clm(5, 1, 1, 3))).expect(st.res == "superseded" and st.inserts == 1 and st.e1.gen == 2)

  run reverse_run =
    init
      .then(fire(enq(1, 1, 1)))
      .then(fire(clm(2, 1, 1, 2))).expect(st.res == "claimed")
      .then(fire(xfer(3, 1, 1, 0))).expect(st.res == "transferred")
      .then(fire(enq(4, 2, 3))).expect(st.res == "skipped_won" and st.inserts == 1 and st.e1.gen == 1)

  run delayed_run =
    init
      .then(fire(xfer(1, 1, 1, 0))).expect(st.res == "transferred")
      .then(fire(enq(2, 1, 3))).expect(st.res == "superseded")
      .then(fire(xfer(3, 1, 1, 0))).expect(st.res == "superseded" and st.gen == 2)

  run expiry_run =
    init
      .then(fire(enq(1, 1, 4))).expect(st.res == "queued")
      .then(fire(clm(2, 1, 1, 5))).expect(st.res == "skipped_expired" and st.inserts == 0)
      .then(fire(clm(3, 1, 1, 6))).expect(st.res == "skipped_expired")

  run lost_run =
    init
      .then(fire(enq(1, 1, 1)))
      .then(fire({ ...clm(2, 1, 1, 2), lost: true })).expect(st.res == "uncertain" and st.inserts == 1)
      .then(fire(clm(2, 1, 1, 2))).expect(st.res == "claimed" and st.replayed)
      .then(fire(clm(2, 1, 1, 3))).expect(st.res == "request_conflict")

  run winner_run =
    init
      .then(fire(enq(1, 1, 1)))
      .then(fire(clm(2, 1, 1, 2)))
      .then(fire(clm(3, 1, 1, 6))).expect(st.res == "skipped_won" and st.inserts == 1)

  run overflow_run =
    init
      .then(fire(xfer(1, 1, 1, 0)))
      .then(fire(xfer(2, 2, 0, 0))).expect(st.res == "transferred" and st.gen == MAXG)
      .then(fire(xfer(3, 3, 1, 0))).expect(st.res == "exhausted" and st.gen == MAXG)

  run remote_run =
    init
      .then(fire(xfer(1, 1, 1, 1))).expect(st.res == "transferred")
      .then(fire(enq(2, 2, 3))).expect(st.res == "queued")
      .then(fire(clm(3, 2, 1, 3))).expect(st.res == "remote_only" and st.inserts == 0)
      .then(fire(xfer(4, 2, 0, 0))).expect(st.res == "privilege_expansion")

  run refusal_run =
    init
      .then(fire({ ...enq(1, 1, 1), forged: true })).expect(st.res == "unknown_binding")
      .then(fire({ ...xfer(1, 1, 1, 0), auth: false })).expect(st.res == "not_authorized")
      .then(fire({ ...xfer(1, 1, 1, 0), reuse: true })).expect(st.res == "reused_identity")
      .then(fire(clm(1, 1, 1, 2))).expect(st.res == "unknown_candidate" and st.gen == 1)
}
