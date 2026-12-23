// Quint model of local event reconciliation (docs/migration/noko-event-reconciliation.md).
// It models two sources with fixed bindings (source 0: sink 0 = local-sink-1,
// policy skip; source 1: sink 1 = local-sink-2, policy queue), three positions
// per source, three event IDs, two owners that race for the exclusive store
// lock, the durable attempt history of each event, the final sink leaf, the
// staging namespace, the receipt and the persisted reconciliation results.
// The signed 64-bit limit is covered by the Lean proof and by the replay
// vectors, not here.
//
// Row phases: 0 pending, 1 issued, 2 uncertain, 3 confirmed.
// Final leaf: 0 absent, 1 holds the exact frame, 2 altered.
// Attempt arm state: 0 unarmed, 1 durably armed, 2 linked.
// Revisions start at 1 and grow with every committed change of the event.
//
// Every state records the operation and all inputs in `inp`, the decision slug
// in `res`, the effect in `eff`, and for an exact repeat of a reconciliation the
// historical verdict and revision in `rres` and `rrev`. odin/eventstore/policy/
// reconcile_replay rebuilds each state from the inputs alone through the public
// production decisions and compares every field. `safe` is written from the
// design text over the recorded state.
module reconcile {
  type Hist = { src: int, eid: int, irev: int, act: int, sink: int, res: str, nrev: int }

  type Inp = {
    op: str, owner: int, src: int, pos: int, eid: int, tokOk: bool,
    sink: int, rev: int, act: int, flag: int, unk: bool, solo: bool
  }

  type Slot = {
    eid: int, ph: int, rev: int, tok: int,
    att: int, armd: int, pubd: int, own: int, arm: int, pub: bool,
    links: int, fin: int, stage: bool, rec: bool, quar: bool, wait: bool,
    grants: int, gfx: int, fault: str
  }

  type St = {
    c0: int, c1: int,
    a1: Slot, a2: Slot, a3: Slot, b1: Slot, b2: Slot, b3: Slot,
    lock: int, held: int, nextTok: int, hist: List[Hist], adv: bool,
    bnd0: str, bnd1: str,
    res: str, eff: str, rres: str, rrev: int
  }

  type Out = { s: St, ok: bool }

  var inp: Inp
  var st: St
  var acc: bool

  pure val blank: Inp = {
    op: "init", owner: 0, src: 0, pos: 0, eid: 0, tokOk: true,
    sink: 0, rev: 0, act: 0, flag: 0, unk: false, solo: true
  }

  pure val empty: Slot = {
    eid: 0, ph: 0, rev: 0, tok: 0,
    att: 0, armd: 0, pubd: 0, own: -1, arm: 0, pub: false,
    links: 0, fin: 0, stage: false, rec: false, quar: false, wait: false,
    grants: 0, gfx: 0, fault: "none"
  }

  pure val initSt: St = {
    c0: 0, c1: 0,
    a1: empty, a2: empty, a3: empty, b1: empty, b2: empty, b3: empty,
    lock: -1, held: 0, nextTok: 1, hist: List(), adv: false,
    bnd0: "local-sink-1,skip", bnd1: "local-sink-2,queue",
    res: "init", eff: "none", rres: "none", rrev: 0
  }

  // The immutable binding of each source: sink tag and policy (0 skip, 1 queue).
  pure def bindSink(src: int): int = src
  pure def bindMode(src: int): int = src

  pure def getSlot(s: St, src: int, pos: int): Slot =
    if (src == 0) (if (pos == 1) s.a1 else if (pos == 2) s.a2 else s.a3)
    else (if (pos == 1) s.b1 else if (pos == 2) s.b2 else s.b3)

  pure def putSlot(s: St, src: int, pos: int, x: Slot): St =
    if (src == 0) (if (pos == 1) { ...s, a1: x } else if (pos == 2) { ...s, a2: x } else { ...s, a3: x })
    else (if (pos == 1) { ...s, b1: x } else if (pos == 2) { ...s, b2: x } else { ...s, b3: x })

  pure def cur(s: St, src: int): int = if (src == 0) s.c0 else s.c1
  pure def setCur(s: St, src: int, v: int): St = if (src == 0) { ...s, c0: v } else { ...s, c1: v }

  pure def mark(s: St, r: str, e: str): St = { ...s, res: r, eff: e, rres: "none", rrev: 0 }

  pure def findPos(s: St, src: int, eid: int): int =
    if (getSlot(s, src, 1).eid == eid) 1
    else if (getSlot(s, src, 2).eid == eid) 2
    else if (getSlot(s, src, 3).eid == eid) 3
    else 0

  pure def revOf(s: St, src: int, eid: int): int =
    if (findPos(s, src, eid) == 0) 0 else getSlot(s, src, findPos(s, src, eid)).rev

  pure def isHead(x: Slot): bool = x.eid != 0 and x.ph < 3 and not(x.wait)
  pure def cnt(b: bool): int = if (b) 1 else 0

  pure def headCount(s: St, src: int): int =
    cnt(isHead(getSlot(s, src, 1))) + cnt(isHead(getSlot(s, src, 2))) + cnt(isHead(getSlot(s, src, 3)))
  pure def waitCount(s: St, src: int): int =
    cnt(getSlot(s, src, 1).wait) + cnt(getSlot(s, src, 2).wait) + cnt(getSlot(s, src, 3).wait)
  pure def srcQuar(s: St, src: int): bool =
    getSlot(s, src, 1).quar or getSlot(s, src, 2).quar or getSlot(s, src, 3).quar
  pure def nrec(s: St): int =
    cnt(s.a1.rec) + cnt(s.a2.rec) + cnt(s.a3.rec) + cnt(s.b1.rec) + cnt(s.b2.rec) + cnt(s.b3.rec)

  // ---------------------------------------------------------------------
  // The decisions, written from the design text.
  // ---------------------------------------------------------------------
  pure def recvDecide(pos: int, cursor: int, mode: int, found: bool, same: bool, held: bool,
                      quar: bool, hasHead: bool, waiter: bool): str =
    if (pos <= 0 or cursor < 0) "invalid"
    else if (found) (if (same) "duplicate" else "conflict")
    else if (held) "conflict"
    else if (quar) "quarantined"
    else if (hasHead) (if (mode != 1 or waiter) "overlap" else if (pos == cursor + 2) "accept_waiting" else "gap")
    else if (pos != cursor + 1) "gap"
    else "accept"

  pure def gate(row: Slot, auth: bool, rev: int, sink: int, src: int, quar: bool): str =
    if (not(auth)) "refuse"
    else if (not(rev == row.rev or row.ph == 3)) "stale"
    else if (sink != bindSink(src)) "wrong_sink"
    else if (quar) "quarantined"
    else if (row.wait) "not_head"
    else "pass"

  pure def delDecide(ph: int, pub: bool, auth: bool, cancelled: bool): str =
    if (not(auth)) "refuse"
    else if (ph == 3) "confirmed"
    else if (ph == 0) (if (cancelled) "cancel" else "issue")
    else if (ph == 1) (if (pub) "awaiting_ack" else "mark_uncertain")
    else "blocked"

  pure def settleOf(outcome: int): str = if (outcome == 0) "keep" else "uncertain"

  pure def evOf(fin: int): str =
    if (fin == 0) "missing" else if (fin == 1) "verified" else "mismatch"

  pure def ackDecide(ph: int, auth: bool, ev: str, cursor: int, pos: int, cancelled: bool): str =
    if (not(auth)) "refuse"
    else if (ph == 3) "already"
    else if (ph == 0) "not_pending"
    else if (ev == "missing") "missing"
    else if (ev == "mismatch") "mismatch"
    else if (cancelled) "cancel"
    else if (pos != cursor + 1) "conflict"
    else "confirm"

  // Zero effects: every generation unarmed and unpublished, no open owner, no
  // receipt, a clean staging namespace and sole-writer custody.
  pure def zeroEff(x: Slot, solo: bool): bool =
    solo and x.att > 0 and x.armd == 0 and x.pubd == 0 and x.own == -1 and not(x.rec) and not(x.stage)

  pure def recDecide(act: int, auth: bool, revOk: bool, sinkOk: bool, ph: int, quar: bool,
                     cancelled: bool, known: bool, ev: str, zero: bool): str =
    if (not(auth)) "refuse"
    else if (not(revOk)) "stale"
    else if (not(sinkOk)) "wrong_sink"
    else if (ph != 2 or quar) "not_uncertain"
    else if (cancelled) "cancel"
    else if (not(known)) "remain_uncertain"
    else if (act == 0 and ev == "missing" and zero) "grant_retry"
    else if (act == 1 and (ev == "mismatch" or (ev == "missing" and not(zero)))) "seal_quarantine"
    else "remain_uncertain"

  // ---------------------------------------------------------------------
  // Transitions as pure functions. A busy lock refuses every other request.
  // ---------------------------------------------------------------------
  pure def refuse(s: St, r: str, ok: bool): Out = { s: mark(s, r, "none"), ok: ok }

  pure def doReceive(s: St, src: int, pos: int, eid: int, alt: int): Out =
    if (s.lock != -1) refuse(s, "busy", false)
    else {
      val found = findPos(s, src, eid)
      val keyFound = found != 0
      val same = keyFound and found == pos and alt == 0
      val held = (not(keyFound)) and getSlot(s, src, pos).eid != 0
      val v = recvDecide(pos, cur(s, src), bindMode(src), keyFound, same, held,
                         srcQuar(s, src), headCount(s, src) > 0, waitCount(s, src) > 0)
      if (v == "accept")
        {
          s: mark(putSlot(s, src, pos, { ...empty, eid: eid, tok: s.nextTok, rev: 1 }), v, "insert"),
          ok: true
        }
      else if (v == "accept_waiting")
        {
          s: mark(putSlot(s, src, pos, { ...empty, eid: eid, tok: s.nextTok, rev: 1, wait: true }), v, "insert"),
          ok: true
        }
      else refuse(s, v, v == "duplicate")
    }

  pure def withNext(o: Out): Out =
    if (o.ok and o.s.res == "accept") { s: { ...o.s, nextTok: o.s.nextTok + 1 }, ok: true }
    else if (o.ok and o.s.res == "accept_waiting") { s: { ...o.s, nextTok: o.s.nextTok + 1 }, ok: true }
    else o

  pure def deliverRow(s: St, owner: int, src: int, pos: int, p: int, tokOk: bool, sink: int, rev: int, cancel: int): Out = {
    val row = getSlot(s, src, p)
    val auth = tokOk and p == pos
    val g = gate(row, auth, rev, sink, src, srcQuar(s, src))
    if (g != "pass") refuse(s, g, false)
    else {
      val d = delDecide(row.ph, row.pub, auth, cancel == 1)
      if (d == "issue")
        {
          s: { ...mark(putSlot(s, src, p, { ...row, ph: 1, att: row.att + 1, own: owner, arm: 0, pub: false, rev: row.rev + 1 }), d, "issue"),
               lock: owner, held: src * 10 + p },
          ok: true
        }
      else if (d == "mark_uncertain")
        {
          s: mark(putSlot(s, src, p, { ...row, ph: 2, own: -1, rev: row.rev + 1,
                                        fault: if (row.fault == "none") "owner_lost" else row.fault }), d, "mark_uncertain"),
          ok: false
        }
      else refuse(s, d, d == "awaiting_ack" or d == "confirmed")
    }
  }

  pure def doDeliver(s: St, owner: int, src: int, pos: int, eid: int, tokOk: bool, sink: int, rev: int, cancel: int): Out =
    if (s.lock != -1) refuse(s, "busy", false)
    else if (findPos(s, src, eid) == 0) refuse(s, "unknown", false)
    else deliverRow(s, owner, src, pos, findPos(s, src, eid), tokOk, sink, rev, cancel)

  pure def heldSrc(s: St): int = s.held / 10
  pure def heldPos(s: St): int = s.held % 10
  pure def heldRow(s: St): Slot = getSlot(s, heldSrc(s), heldPos(s))
  pure def putHeld(s: St, x: Slot): St = putSlot(s, heldSrc(s), heldPos(s), x)
  pure def ownsLock(s: St, owner: int): bool = s.lock == owner and s.held != 0

  // The owner stages the temporary file.
  pure def doStage(s: St, owner: int): Out =
    if (not(ownsLock(s, owner))) refuse(s, "no_owner", false)
    else if (heldRow(s).stage or heldRow(s).arm != 0) refuse(s, "invalid", false)
    else { s: mark(putHeld(s, { ...heldRow(s), stage: true }), "stage", "stage"), ok: true }

  // The owner durably arms its generation in a separate commit, before any link.
  pure def doArm(s: St, owner: int): Out =
    if (not(ownsLock(s, owner))) refuse(s, "no_owner", false)
    else if (not(heldRow(s).stage) or heldRow(s).arm != 0) refuse(s, "invalid", false)
    else { s: mark(putHeld(s, { ...heldRow(s), arm: 1, armd: heldRow(s).armd + 1 }), "arm", "arm"), ok: true }

  // Only the live owner of an armed generation links, once.
  pure def doLink(s: St, owner: int): Out =
    if (not(ownsLock(s, owner))) refuse(s, "no_owner", false)
    else if (heldRow(s).arm != 1) refuse(s, "unarmed", false)
    else {
      s: mark(putHeld(s, { ...heldRow(s), arm: 2, links: heldRow(s).links + 1, fin: 1, stage: false }), "link", "link"),
      ok: true
    }

  pure def publishHeld(s: St, outcome: int): Out = {
    val row = heldRow(s)
    val freed = { ...s, lock: -1, held: 0 }
    if (settleOf(outcome) == "keep")
      {
        s: mark(putSlot(freed, heldSrc(s), heldPos(s), { ...row, pub: true, pubd: row.pubd + 1, own: -1, rev: row.rev + 1 }),
                "published", "marker"),
        ok: true
      }
    else
      {
        s: mark(putSlot(freed, heldSrc(s), heldPos(s),
                        { ...row, ph: 2, own: -1, rev: row.rev + 1,
                          fault: if (row.fault == "none") (if (outcome == 1) "failed" else "interrupted") else row.fault }),
                "uncertain", "uncertain"),
        ok: false
      }
  }

  // outcome: 0 published and synced, 1 failed, 2 interrupted.
  pure def doPublish(s: St, owner: int, outcome: int): Out =
    if (not(ownsLock(s, owner))) refuse(s, "no_owner", false)
    else if (outcome == 0 and heldRow(s).arm != 2) refuse(s, "unlinked", false)
    else publishHeld(s, outcome)

  // The owner dies. Its generation stays open until the next writer closes it.
  pure def doCrash(s: St, owner: int): Out =
    if (not(ownsLock(s, owner))) refuse(s, "idle", false)
    else { s: mark({ ...s, lock: -1, held: 0 }, "crash", "none"), ok: true }

  // Someone alters (mode 2) or deletes (mode 0) the final leaf of a slot.
  pure def doTamper(s: St, src: int, pos: int, mode: int): Out = {
    val row = getSlot(s, src, pos)
    if (row.eid == 0 or row.fin == 0) refuse(s, "idle", false)
    else { s: mark(putSlot(s, src, pos, { ...row, fin: mode }), "tamper", "none"), ok: true }
  }

  pure def confirmRow(s: St, src: int, p: int, row: Slot): Out = {
    val s1 = setCur(putSlot(s, src, p, { ...row, ph: 3, pub: true, rec: true, own: -1, rev: row.rev + 1 }), src, p)
    val nx = getSlot(s1, src, p + 1)
    val s2 = if (p < 3 and nx.eid != 0 and nx.wait) putSlot(s1, src, p + 1, { ...nx, wait: false, rev: nx.rev + 1 }) else s1
    { s: mark(s2, "confirm", "confirm"), ok: true }
  }

  pure def ackRow(s: St, src: int, pos: int, p: int, tokOk: bool, sink: int, rev: int, cancel: int): Out = {
    val row = getSlot(s, src, p)
    val auth = tokOk and p == pos
    val g = gate(row, auth, rev, sink, src, srcQuar(s, src))
    if (g != "pass") refuse(s, g, false)
    else {
      val ev = if (row.ph == 1 or row.ph == 2) evOf(row.fin) else "missing"
      val v = ackDecide(row.ph, auth, ev, cur(s, src), p, cancel == 1)
      if (v == "confirm") confirmRow(s, src, p, row) else refuse(s, v, v == "already")
    }
  }

  pure def doAck(s: St, src: int, pos: int, eid: int, tokOk: bool, sink: int, rev: int, cancel: int): Out =
    if (s.lock != -1) refuse(s, "busy", false)
    else if (findPos(s, src, eid) == 0) refuse(s, "unknown", false)
    else ackRow(s, src, pos, findPos(s, src, eid), tokOk, sink, rev, cancel)

  pure def recRow(s: St, src: int, pos: int, eid: int, p: int, tokOk: bool, sink: int, rev: int,
                  act: int, cancel: int, unk: bool, solo: bool): Out = {
    val row = getSlot(s, src, p)
    val auth = tokOk and p == pos
    val prior = s.hist.select(h => h.src == src and h.eid == eid and h.irev == rev)
    if (not(auth)) refuse(s, "refuse", false)
    else if (prior.length() > 0)
      {
        // An accepted result is returned again, a changed request conflicts.
        val h = prior.nth(0)
        if (h.act == act and h.sink == sink)
          { s: { ...mark(s, "duplicate", "none"), rres: h.res, rrev: h.nrev }, ok: true }
        else refuse(s, "conflict", false)
      }
    else {
      val v = recDecide(act, auth, rev == row.rev, sink == bindSink(src), row.ph, row.quar,
                        cancel == 1, not(unk), evOf(row.fin), zeroEff(row, solo))
      val entry = { src: src, eid: eid, irev: rev, act: act, sink: sink, res: v, nrev: row.rev + 1 }
      if (v == "grant_retry")
        {
          s: { ...mark(putSlot(s, src, p, { ...row, ph: 0, rev: row.rev + 1, grants: row.grants + 1,
                                              gfx: row.links + row.armd + row.pubd }), v, "grant"),
               hist: s.hist.append(entry) },
          ok: true
        }
      else if (v == "seal_quarantine")
        {
          s: { ...mark(putSlot(s, src, p, { ...row, quar: true, rev: row.rev + 1 }), v, "seal"),
               hist: s.hist.append(entry) },
          ok: true
        }
      else refuse(s, v, false)
    }
  }

  pure def doReconcile(s: St, src: int, pos: int, eid: int, tokOk: bool, sink: int, rev: int,
                       act: int, cancel: int, unk: bool, solo: bool): Out =
    if (s.lock != -1) refuse(s, "busy", false)
    else if (findPos(s, src, eid) == 0) refuse(s, "unknown", false)
    else recRow(s, src, pos, eid, findPos(s, src, eid), tokOk, sink, rev, act, cancel, unk, solo)

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------
  action commit(i: Inp, o: Out): bool = all {
    inp' = i,
    st' = { ...o.s, adv: o.s.c0 != st.c0 or o.s.c1 != st.c1 },
    acc' = o.ok,
  }

  action init: bool = all {
    inp' = blank,
    st' = initSt,
    acc' = true,
  }

  action receive(src: int, pos: int, eid: int, alt: int): bool =
    commit({ ...blank, op: "receive", src: src, pos: pos, eid: eid, flag: alt },
           withNext(doReceive(st, src, pos, eid, alt)))

  action deliver(owner: int, src: int, pos: int, eid: int, tokOk: bool, sink: int, rev: int, cancel: int): bool =
    commit({ ...blank, op: "deliver", owner: owner, src: src, pos: pos, eid: eid, tokOk: tokOk, sink: sink, rev: rev, flag: cancel },
           doDeliver(st, owner, src, pos, eid, tokOk, sink, rev, cancel))

  action stage(owner: int): bool =
    commit({ ...blank, op: "stage", owner: owner }, doStage(st, owner))

  action arm(owner: int): bool =
    commit({ ...blank, op: "arm", owner: owner }, doArm(st, owner))

  action link(owner: int): bool =
    commit({ ...blank, op: "link", owner: owner }, doLink(st, owner))

  action publish(owner: int, outcome: int): bool =
    commit({ ...blank, op: "publish", owner: owner, flag: outcome }, doPublish(st, owner, outcome))

  action crash(owner: int): bool =
    commit({ ...blank, op: "crash", owner: owner }, doCrash(st, owner))

  action tamper(src: int, pos: int, mode: int): bool =
    commit({ ...blank, op: "tamper", src: src, pos: pos, flag: mode }, doTamper(st, src, pos, mode))

  action ack(src: int, pos: int, eid: int, tokOk: bool, sink: int, rev: int, cancel: int): bool =
    commit({ ...blank, op: "ack", src: src, pos: pos, eid: eid, tokOk: tokOk, sink: sink, rev: rev, flag: cancel },
           doAck(st, src, pos, eid, tokOk, sink, rev, cancel))

  action reconcile(owner: int, src: int, pos: int, eid: int, tokOk: bool, sink: int, rev: int,
                   act: int, cancel: int, unk: bool, solo: bool): bool =
    commit({ ...blank, op: "reconcile", owner: owner, src: src, pos: pos, eid: eid, tokOk: tokOk, sink: sink,
             rev: rev, act: act, flag: cancel, unk: unk, solo: solo },
           doReconcile(st, src, pos, eid, tokOk, sink, rev, act, cancel, unk, solo))

  action step: bool = any {
    all {
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet eid = oneOf(Set(pos, 1 + pos % 3))
      nondet alt = oneOf(Set(0, 1))
      receive(src, pos, eid, alt)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet eid = oneOf(Set(pos, 1 + pos % 3))
      nondet tokOk = oneOf(Set(true, true, false))
      nondet sink = oneOf(Set(src, 1 - src))
      nondet rev = oneOf(Set(revOf(st, src, eid), revOf(st, src, eid) + 1, 0))
      nondet cancel = oneOf(Set(0, 1))
      deliver(owner, src, pos, eid, tokOk, sink, rev, cancel)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      stage(owner)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      arm(owner)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      link(owner)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet outcome = oneOf(Set(0, 1, 2))
      publish(owner, outcome)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      crash(owner)
    },
    all {
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet mode = oneOf(Set(0, 2))
      tamper(src, pos, mode)
    },
    all {
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet eid = oneOf(Set(pos, 1 + pos % 3))
      nondet tokOk = oneOf(Set(true, true, false))
      nondet sink = oneOf(Set(src, 1 - src))
      nondet rev = oneOf(Set(revOf(st, src, eid), revOf(st, src, eid) + 1, 0))
      nondet cancel = oneOf(Set(0, 1))
      ack(src, pos, eid, tokOk, sink, rev, cancel)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet eid = oneOf(Set(pos, 1 + pos % 3))
      nondet tokOk = oneOf(Set(true, true, false))
      nondet sink = oneOf(Set(src, 1 - src))
      nondet rev = oneOf(Set(revOf(st, src, eid), revOf(st, src, eid) + 1, 0))
      nondet act = oneOf(Set(0, 1))
      nondet cancel = oneOf(Set(0, 1))
      nondet unk = oneOf(Set(false, true))
      nondet solo = oneOf(Set(true, false))
      reconcile(owner, src, pos, eid, tokOk, sink, rev, act, cancel, unk, solo)
    },
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------
  pure def slotOk(s: St, src: int, pos: int): bool = {
    val x = getSlot(s, src, pos)
    val c = cur(s, src)
    all {
      // The confirmed rows are exactly the prefix up to the cursor.
      (x.eid != 0) implies ((x.ph == 3) == (pos <= c)),
      (pos <= c) implies (x.eid != 0),
      // An empty slot carries nothing.
      (x.eid == 0) implies (x == empty),
      // One receipt per confirmed row, and only for it, backed by one link.
      x.rec == (x.ph == 3),
      x.rec implies x.links == 1,
      // At most one final link per event, also across retries.
      x.links <= 1,
      x.links <= x.armd,
      (x.arm == 2) == (x.links == 1),
      (x.arm >= 1) implies x.armd >= 1,
      x.pubd <= x.links,
      (x.fin != 0) implies x.links == 1,
      // A retry grant needed zero prior effects.
      x.grants > 0 implies x.gfx == 0,
      (x.eid != 0 and x.ph == 0 and x.att > 0) implies (x.grants > 0 and not(x.pub) and x.own == -1 and not(x.stage) and x.armd == 0),
      // Owners and markers.
      x.pub implies (x.ph == 1 or x.ph == 3),
      (x.own != -1) implies x.ph == 1,
      (x.eid != 0 and x.ph == 1) implies x.att >= 1,
      (x.eid != 0 and x.ph == 1 and x.own == -1) implies x.pub,
      x.stage implies x.att > 0,
      // Quarantine seals an uncertain head and blocks it.
      x.quar implies (x.ph == 2 and pos == c + 1 and not(x.rec)),
      // A waiter sits at exactly head plus one of a queue source, never issued.
      x.wait implies (x.ph == 0 and x.att == 0 and pos == c + 2 and bindMode(src) == 1),
      (x.eid != 0 and not(x.wait) and x.ph < 3) implies pos == c + 1,
    }
  }

  val safe = all {
    slotOk(st, 0, 1), slotOk(st, 0, 2), slotOk(st, 0, 3),
    slotOk(st, 1, 1), slotOk(st, 1, 2), slotOk(st, 1, 3),
    headCount(st, 0) <= 1, headCount(st, 1) <= 1,
    waitCount(st, 0) <= 1, waitCount(st, 1) <= 1,
    // Skip admits no waiter.
    waitCount(st, 0) == 0,
    st.c0 >= 0 and st.c0 <= 3 and st.c1 >= 0 and st.c1 <= 3,
    // The lock names the one issued row of its owner.
    (st.lock == -1) == (st.held == 0),
    (st.held != 0) implies (heldRow(st).ph == 1 and heldRow(st).own == st.lock),
    // One receipt per confirmed position.
    nrec(st) == st.c0 + st.c1,
    // The cursor moves only through one confirming ack. Reconciliation never moves it.
    st.adv implies (inp.op == "ack" and st.res == "confirm"),
    (inp.op == "reconcile") implies not(st.adv),
    // A refused ack changes nothing.
    (inp.op == "ack" and inp.tokOk == false) implies not(st.adv),
    st.bnd0 == "local-sink-1,skip" and st.bnd1 == "local-sink-2,queue",
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  // A failed attempt with no effect is retried once, then delivered fresh and acked.
  run safe_retry_ack_run = init
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "accept" and st.a1.rev == 1 and st.a1.ph == 0 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0)).expect(acc and st.res == "issue" and st.a1.ph == 1 and st.a1.rev == 2 and st.a1.att == 1 and st.lock == 0 and safe)
    .then(publish(0, 1)).expect(not(acc) and st.res == "uncertain" and st.a1.ph == 2 and st.a1.rev == 3 and st.a1.fault == "failed" and st.lock == -1 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(acc and st.res == "grant_retry" and st.eff == "grant" and st.a1.ph == 0 and st.a1.rev == 4 and st.a1.grants == 1 and st.a1.gfx == 0 and st.a1.links == 0 and st.c0 == 0 and safe)
    .then(deliver(1, 0, 1, 1, true, 0, 3, 0)).expect(not(acc) and st.res == "stale" and st.a1.att == 1 and st.lock == -1 and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(acc and st.res == "duplicate" and st.rres == "grant_retry" and st.rrev == 4 and st.a1.rev == 4 and st.a1.grants == 1 and safe)
    .then(deliver(1, 0, 1, 1, true, 0, 4, 0)).expect(acc and st.res == "issue" and st.a1.att == 2 and st.a1.rev == 5 and st.lock == 1 and safe)
    .then(stage(1)).expect(acc and st.a1.stage and safe)
    .then(arm(1)).expect(acc and st.a1.arm == 1 and st.a1.armd == 1 and safe)
    .then(link(1)).expect(acc and st.a1.arm == 2 and st.a1.links == 1 and st.a1.fin == 1 and not(st.a1.stage) and safe)
    .then(publish(1, 0)).expect(acc and st.res == "published" and st.a1.pub and st.a1.pubd == 1 and st.a1.rev == 6 and st.lock == -1 and safe)
    .then(ack(0, 1, 1, true, 0, 6, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and st.adv and st.a1.ph == 3 and st.a1.rec and st.a1.rev == 7 and safe)
    .then(ack(0, 1, 1, true, 0, 6, 0)).expect(acc and st.res == "already" and st.c0 == 1 and not(st.adv) and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 7, 0, 0, false, true)).expect(not(acc) and st.res == "not_uncertain" and st.c0 == 1 and safe)
    .then(receive(0, 2, 2, 0)).expect(acc and st.res == "accept" and st.a2.ph == 0 and st.a1.links == 1 and st.a1.att == 2 and st.a1.fault == "failed" and safe)

  // The owner dies after arming and before the link. The final is missing, yet
  // a retry is refused. Stale authority of the dead owner is rejected. Only a
  // quarantine seals the head, and the source stays blocked.
  run armed_loss_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0))
    .then(stage(0))
    .then(arm(0))
    .then(crash(0)).expect(acc and st.res == "crash" and st.lock == -1 and st.a1.ph == 1 and st.a1.own == 0 and st.a1.arm == 1 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 2, 0, 0, false, true)).expect(not(acc) and st.res == "not_uncertain" and st.a1.ph == 1 and safe)
    .then(deliver(1, 0, 1, 1, true, 0, 2, 0)).expect(not(acc) and st.res == "mark_uncertain" and st.a1.ph == 2 and st.a1.own == -1 and st.a1.rev == 3 and st.a1.fault == "owner_lost" and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "remain_uncertain" and st.a1.ph == 2 and st.a1.grants == 0 and st.a1.links == 0 and safe)
    .then(ack(0, 1, 1, true, 0, 3, 0)).expect(not(acc) and st.res == "missing" and st.c0 == 0 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(acc and st.res == "seal_quarantine" and st.eff == "seal" and st.a1.quar and st.a1.rev == 4 and st.a1.links == 0 and st.c0 == 0 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(acc and st.res == "duplicate" and st.rres == "seal_quarantine" and st.rrev == 4 and st.a1.rev == 4 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "conflict" and st.a1.grants == 0 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 4, 0)).expect(not(acc) and st.res == "quarantined" and st.a1.att == 1 and st.lock == -1 and safe)
    .then(ack(0, 1, 1, true, 0, 4, 0)).expect(not(acc) and st.res == "quarantined" and st.c0 == 0 and st.a1.ph == 2 and safe)
    .then(receive(0, 2, 2, 0)).expect(not(acc) and st.res == "quarantined" and st.a2.eid == 0 and safe)
    .then(receive(1, 1, 1, 0)).expect(acc and st.res == "accept" and st.b1.eid == 1 and safe)
    .then(deliver(0, 1, 1, 1, true, 1, 1, 0)).expect(acc and st.res == "issue" and st.lock == 0 and safe)
    .then(stage(0)).then(arm(0)).then(link(0))
    .then(publish(0, 0)).expect(acc and st.res == "published" and st.b1.rev == 3 and safe)
    .then(ack(1, 1, 1, true, 1, 3, 0)).expect(acc and st.res == "confirm" and st.c1 == 1 and st.c0 == 0 and st.a1.quar and safe)

  // A final deleted after a link is never retried and is sealed as a dead letter.
  run deleted_final_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0))
    .then(stage(0)).then(arm(0))
    .then(link(0)).expect(acc and st.a1.fin == 1 and st.a1.links == 1 and safe)
    .then(crash(0))
    .then(deliver(1, 0, 1, 1, true, 0, 2, 0)).expect(st.res == "mark_uncertain" and st.a1.ph == 2 and st.a1.rev == 3 and safe)
    .then(tamper(0, 1, 0)).expect(acc and st.a1.fin == 0 and st.a1.links == 1 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "remain_uncertain" and st.a1.ph == 2 and st.a1.grants == 0 and safe)
    .then(ack(0, 1, 1, true, 0, 3, 0)).expect(not(acc) and st.res == "missing" and st.c0 == 0 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(acc and st.res == "seal_quarantine" and st.a1.quar and st.a1.links == 1 and st.c0 == 0 and safe)

  // An altered final is a mismatch: never acked, never retried, sealed on request.
  run mismatch_quarantine_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0))
    .then(stage(0)).then(arm(0)).then(link(0))
    .then(crash(0))
    .then(deliver(1, 0, 1, 1, true, 0, 2, 0)).expect(st.res == "mark_uncertain" and st.a1.rev == 3)
    .then(tamper(0, 1, 2)).expect(acc and st.a1.fin == 2 and safe)
    .then(ack(0, 1, 1, true, 0, 3, 0)).expect(not(acc) and st.res == "mismatch" and st.c0 == 0 and not(st.a1.rec) and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "remain_uncertain" and st.a1.grants == 0 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(acc and st.res == "seal_quarantine" and st.a1.quar and st.a1.fin == 2 and not(st.a1.rec) and st.c0 == 0 and safe)
    .then(ack(0, 1, 1, true, 0, 4, 0)).expect(not(acc) and st.res == "quarantined" and st.c0 == 0 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 4, 0)).expect(not(acc) and st.res == "quarantined" and st.lock == -1 and safe)

  // The wrong sink is refused for deliver, ack and reconcile. Nothing changes.
  run wrong_sink_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 1, 1, 0)).expect(not(acc) and st.res == "wrong_sink" and st.a1.ph == 0 and st.a1.att == 0 and st.lock == -1 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0)).expect(acc and st.res == "issue" and safe)
    .then(publish(0, 2)).expect(not(acc) and st.res == "uncertain" and st.a1.fault == "interrupted" and st.a1.rev == 3 and safe)
    .then(reconcile(1, 0, 1, 1, true, 1, 3, 0, 0, false, true)).expect(not(acc) and st.res == "wrong_sink" and st.a1.ph == 2 and st.a1.grants == 0 and safe)
    .then(ack(0, 1, 1, true, 1, 3, 0)).expect(not(acc) and st.res == "wrong_sink" and st.c0 == 0 and safe)
    .then(reconcile(1, 0, 1, 1, false, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "refuse" and st.a1.grants == 0 and safe)
    .then(reconcile(1, 0, 2, 1, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "refuse" and st.a1.ph == 2 and safe)

  // A stale revision never acts. Confirmed repeats stay read-only.
  run stale_revision_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 0, 0)).expect(not(acc) and st.res == "stale" and st.a1.ph == 0 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 2, 0)).expect(not(acc) and st.res == "stale" and st.lock == -1 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0)).expect(acc and st.res == "issue" and st.a1.rev == 2 and safe)
    .then(stage(0)).then(arm(0)).then(link(0))
    .then(publish(0, 0)).expect(acc and st.a1.rev == 3 and safe)
    .then(ack(0, 1, 1, true, 0, 2, 0)).expect(not(acc) and st.res == "stale" and st.c0 == 0 and st.a1.ph == 1 and safe)
    .then(ack(0, 1, 1, true, 0, 3, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 1, 0, 0, false, true)).expect(not(acc) and st.res == "stale" and st.c0 == 1 and safe)

  // Two callers race to retry the same uncertain head: one grant, one fresh issue.
  run competing_retries_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0))
    .then(publish(0, 2)).expect(not(acc) and st.a1.ph == 2 and st.a1.rev == 3)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(acc and st.res == "grant_retry" and st.a1.rev == 4 and st.a1.grants == 1 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(acc and st.res == "duplicate" and st.rres == "grant_retry" and st.rrev == 4 and st.a1.grants == 1 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(not(acc) and st.res == "conflict" and st.a1.quar == false and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 4, 0, 0, false, true)).expect(not(acc) and st.res == "not_uncertain" and st.a1.grants == 1 and safe)
    .then(deliver(1, 0, 1, 1, true, 0, 4, 0)).expect(acc and st.res == "issue" and st.a1.att == 2 and st.a1.rev == 5 and st.lock == 1 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 4, 0)).expect(not(acc) and st.res == "busy" and st.a1.att == 2 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 5, 0)).expect(not(acc) and st.res == "busy" and st.a1.att == 2 and safe)
    .then(crash(1)).expect(acc and st.lock == -1 and st.a1.own == 1 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 5, 0)).expect(not(acc) and st.res == "mark_uncertain" and st.a1.rev == 6 and st.a1.fault == "interrupted" and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 6, 0, 0, false, true)).expect(acc and st.res == "grant_retry" and st.a1.grants == 2 and st.a1.links == 0 and st.a1.att == 2 and st.a1.rev == 7 and safe)

  // Skip refuses every overlap. Queue admits one waiter at head plus one, which is
  // promoted with the head confirmation and may issue only then.
  run overlap_policies_run = init
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "accept" and safe)
    .then(receive(0, 2, 2, 0)).expect(not(acc) and st.res == "overlap" and st.a2.eid == 0 and safe)
    .then(receive(0, 3, 3, 0)).expect(not(acc) and st.res == "overlap" and safe)
    .then(receive(1, 1, 1, 0)).expect(acc and st.res == "accept" and st.b1.eid == 1 and safe)
    .then(receive(1, 3, 3, 0)).expect(not(acc) and st.res == "gap" and st.b3.eid == 0 and safe)
    .then(receive(1, 2, 2, 0)).expect(acc and st.res == "accept_waiting" and st.b2.wait and st.b2.rev == 1 and safe)
    .then(receive(1, 3, 3, 0)).expect(not(acc) and st.res == "overlap" and st.b3.eid == 0 and safe)
    .then(receive(1, 2, 2, 0)).expect(acc and st.res == "duplicate" and safe)
    .then(receive(1, 2, 2, 1)).expect(not(acc) and st.res == "conflict" and safe)
    .then(deliver(0, 1, 2, 2, true, 1, 1, 0)).expect(not(acc) and st.res == "not_head" and st.b2.att == 0 and st.lock == -1 and safe)
    .then(deliver(0, 1, 1, 1, true, 1, 1, 0)).expect(acc and st.res == "issue" and st.b1.rev == 2 and safe)
    .then(stage(0)).then(arm(0)).then(link(0))
    .then(publish(0, 0)).expect(acc and st.b1.rev == 3 and safe)
    .then(ack(1, 1, 1, true, 1, 3, 0)).expect(acc and st.res == "confirm" and st.c1 == 1 and st.b1.rev == 4 and not(st.b2.wait) and st.b2.rev == 2 and st.b2.ph == 0 and safe)
    .then(receive(1, 3, 3, 0)).expect(acc and st.res == "accept_waiting" and st.b3.wait and safe)
    .then(deliver(1, 1, 2, 2, true, 1, 2, 0)).expect(acc and st.res == "issue" and st.b2.att == 1 and st.b3.att == 0 and safe)

  // Unknown evidence, lost custody, cancellation, a wrong token, an unknown event,
  // a busy lock and a seal request on provable absence all leave uncertainty.
  run unknown_custody_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0))
    .then(publish(0, 1)).expect(st.a1.ph == 2 and st.a1.rev == 3)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 0, 0, true, true)).expect(not(acc) and st.res == "remain_uncertain" and st.a1.ph == 2 and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 0, 0, false, false)).expect(not(acc) and st.res == "remain_uncertain" and st.a1.grants == 0 and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 0, 1, false, true)).expect(not(acc) and st.res == "cancel" and st.a1.ph == 2 and safe)
    .then(reconcile(0, 0, 1, 1, false, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "refuse" and safe)
    .then(reconcile(0, 0, 1, 2, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "unknown" and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(not(acc) and st.res == "remain_uncertain" and not(st.a1.quar) and safe)
    .then(reconcile(0, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(acc and st.res == "grant_retry" and st.a1.rev == 4 and safe)
    .then(deliver(0, 0, 1, 1, true, 0, 4, 0)).expect(acc and st.res == "issue" and st.lock == 0 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 5, 0, 0, false, true)).expect(not(acc) and st.res == "busy" and st.a1.ph == 1 and safe)

  // Exact durable evidence is only ever confirmed by the explicit ack.
  run exact_evidence_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0, 1, 0))
    .then(stage(0)).then(arm(0)).then(link(0))
    .then(publish(0, 2)).expect(not(acc) and st.a1.ph == 2 and st.a1.fin == 1 and st.a1.fault == "interrupted" and st.a1.rev == 3 and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 0, 0, false, true)).expect(not(acc) and st.res == "remain_uncertain" and st.a1.grants == 0 and st.c0 == 0 and not(st.adv) and safe)
    .then(reconcile(1, 0, 1, 1, true, 0, 3, 1, 0, false, true)).expect(not(acc) and st.res == "remain_uncertain" and not(st.a1.quar) and st.c0 == 0 and safe)
    .then(ack(0, 1, 1, true, 0, 3, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and st.a1.links == 1 and st.a1.att == 1 and st.a1.rec and safe)
}
