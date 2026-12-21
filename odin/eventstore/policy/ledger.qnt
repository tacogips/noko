// Quint model of the R5 local event ledger (docs/migration/noko-event-delivery.md,
// "Checked transitions"). It models two sources, three positions per source,
// two event IDs, two owners that race for the exclusive store lock, the sink
// file and the receipt of each event. Positions and counters are small so the
// model checker can explore it. The signed 64-bit limit is covered by the
// Lean proof and by native tests, not here.
//
// Row phases: 0 pending, 1 issued, 2 uncertain, 3 confirmed.
// Sink: 0 absent, 1 holds the exact frame, 2 altered.
//
// Every state records the operation and its inputs, the decision slug in `res`
// and the effect in `eff`. odin/eventstore/policy/replay rebuilds each state
// from the inputs alone, calling the production decision procedures for
// receive, deliver, settle and ack, and compares every field. `safe` is written
// from the design text over the recorded state.
module ledger {
  type Inp = { op: str, owner: int, src: int, pos: int, eid: int, tokOk: bool, flag: int }

  type Slot = { eid: int, ph: int, pub: bool, tok: int, gen: int, rec: bool, sink: int, writes: int }

  type St = {
    c0: int, c1: int,
    a1: Slot, a2: Slot, a3: Slot, b1: Slot, b2: Slot, b3: Slot,
    lock: int, held: int, nextTok: int, nextGen: int,
    res: str, eff: str
  }

  type Out = { s: St, ok: bool }

  var inp: Inp
  var st: St
  var acc: bool

  pure val empty: Slot = { eid: 0, ph: 0, pub: false, tok: 0, gen: 0, rec: false, sink: 0, writes: 0 }

  pure val initSt: St = {
    c0: 0, c1: 0,
    a1: empty, a2: empty, a3: empty, b1: empty, b2: empty, b3: empty,
    lock: -1, held: 0, nextTok: 1, nextGen: 1,
    res: "init", eff: "none"
  }

  pure def getSlot(s: St, src: int, pos: int): Slot =
    if (src == 0) (if (pos == 1) s.a1 else if (pos == 2) s.a2 else s.a3)
    else (if (pos == 1) s.b1 else if (pos == 2) s.b2 else s.b3)

  pure def putSlot(s: St, src: int, pos: int, x: Slot): St =
    if (src == 0) (if (pos == 1) { ...s, a1: x } else if (pos == 2) { ...s, a2: x } else { ...s, a3: x })
    else (if (pos == 1) { ...s, b1: x } else if (pos == 2) { ...s, b2: x } else { ...s, b3: x })

  pure def cur(s: St, src: int): int = if (src == 0) s.c0 else s.c1
  pure def setCur(s: St, src: int, v: int): St = if (src == 0) { ...s, c0: v } else { ...s, c1: v }

  pure def mark(s: St, r: str, e: str): St = { ...s, res: r, eff: e }

  // Position of the event ID in this source, 0 when it was never received.
  pure def findPos(s: St, src: int, eid: int): int =
    if (getSlot(s, src, 1).eid == eid) 1
    else if (getSlot(s, src, 2).eid == eid) 2
    else if (getSlot(s, src, 3).eid == eid) 3
    else 0

  pure def isOpen(x: Slot): bool = x.eid != 0 and x.ph < 3
  pure def openCount(s: St, src: int): int =
    (if (isOpen(getSlot(s, src, 1))) 1 else 0) +
    (if (isOpen(getSlot(s, src, 2))) 1 else 0) +
    (if (isOpen(getSlot(s, src, 3))) 1 else 0)

  // ---------------------------------------------------------------------
  // The decisions, written from the design text.
  // ---------------------------------------------------------------------
  pure def recvDecide(pos: int, cursor: int, found: bool, same: bool, held: bool, unsettled: bool): str =
    if (pos <= 0 or cursor < 0) "invalid"
    else if (found) (if (same) "duplicate" else "conflict")
    else if (held) "conflict"
    else if (unsettled) "overlap"
    else if (pos != cursor + 1) "gap"
    else "accept"

  pure def delDecide(ph: int, pub: bool, auth: bool, cancelled: bool): str =
    if (not(auth)) "refuse"
    else if (ph == 3) "confirmed"
    else if (ph == 0) (if (cancelled) "cancel" else "issue")
    else if (ph == 1) (if (pub) "awaiting_ack" else "mark_uncertain")
    else "blocked"

  pure def settleOf(outcome: int): str = if (outcome == 0) "keep" else "uncertain"

  pure def evidenceOf(sink: int): str =
    if (sink == 0) "missing" else if (sink == 1) "verified" else "mismatch"

  pure def ackDecide(ph: int, auth: bool, ev: str, cursor: int, pos: int, cancelled: bool): str =
    if (not(auth)) "refuse"
    else if (ph == 3) "already"
    else if (ph == 0) "not_pending"
    else if (ev == "missing") "missing"
    else if (ev == "mismatch") "mismatch"
    else if (cancelled) "cancel"
    else if (pos != cursor + 1) "conflict"
    else "confirm"

  // ---------------------------------------------------------------------
  // Transitions as pure functions. A busy lock refuses every other request.
  // ---------------------------------------------------------------------
  pure def refuse(s: St, r: str, ok: bool): Out = { s: mark(s, r, "none"), ok: ok }

  pure def receiveFree(s: St, src: int, pos: int, eid: int, alt: int): Out = {
    val found = findPos(s, src, eid)
    val keyFound = found != 0
    val same = keyFound and found == pos and alt == 0
    val held = (not(keyFound)) and getSlot(s, src, pos).eid != 0
    val v = recvDecide(pos, cur(s, src), keyFound, same, held, openCount(s, src) > 0)
    if (v == "accept")
      {
        s: { ...putSlot(s, src, pos, { ...empty, eid: eid, tok: s.nextTok }), nextTok: s.nextTok + 1, res: v, eff: "insert" },
        ok: true
      }
    else refuse(s, v, v == "duplicate")
  }

  pure def doReceive(s: St, src: int, pos: int, eid: int, alt: int): Out =
    if (s.lock != -1) refuse(s, "busy", false) else receiveFree(s, src, pos, eid, alt)

  pure def deliverRow(s: St, owner: int, src: int, pos: int, p: int, tokOk: bool, cancel: int): Out = {
    val row = getSlot(s, src, p)
    val d = delDecide(row.ph, row.pub, tokOk and p == pos, cancel == 1)
    if (d == "issue")
      {
        s: { ...putSlot(s, src, p, { ...row, ph: 1, gen: s.nextGen }),
             lock: owner, held: src * 10 + p, nextGen: s.nextGen + 1, res: d, eff: "issue" },
        ok: true
      }
    else if (d == "mark_uncertain")
      { s: mark(putSlot(s, src, p, { ...row, ph: 2 }), d, "mark_uncertain"), ok: false }
    else refuse(s, d, d == "awaiting_ack" or d == "confirmed")
  }

  pure def doDeliver(s: St, owner: int, src: int, pos: int, eid: int, tokOk: bool, cancel: int): Out =
    if (s.lock != -1) refuse(s, "busy", false)
    else if (findPos(s, src, eid) == 0) refuse(s, "unknown", false)
    else deliverRow(s, owner, src, pos, findPos(s, src, eid), tokOk, cancel)

  pure def publishHeld(s: St, outcome: int): Out = {
    val src = s.held / 10
    val pos = s.held % 10
    val row = getSlot(s, src, pos)
    if (settleOf(outcome) == "keep")
      {
        s: { ...putSlot(s, src, pos, { ...row, pub: true, sink: 1, writes: row.writes + 1 }),
             lock: -1, held: 0, res: "published", eff: "marker" },
        ok: true
      }
    else
      {
        s: { ...putSlot(s, src, pos, { ...row, ph: 2 }), lock: -1, held: 0, res: "uncertain", eff: "uncertain" },
        ok: false
      }
  }

  // The owner that holds the lock finishes its one publication attempt.
  // outcome: 0 published and synced, 1 failed, 2 interrupted.
  pure def doPublish(s: St, owner: int, outcome: int): Out =
    if (s.lock != owner or s.held == 0) refuse(s, "no_owner", false) else publishHeld(s, outcome)

  pure def crashHeld(s: St, wrote: int): Out = {
    val src = s.held / 10
    val pos = s.held % 10
    val row = getSlot(s, src, pos)
    val sink = if (wrote == 1) 1 else row.sink
    {
      s: { ...putSlot(s, src, pos, { ...row, sink: sink, writes: row.writes + wrote }),
           lock: -1, held: 0, res: "crash", eff: "none" },
      ok: true
    }
  }

  // The owner dies after issue. The sink write may or may not have happened.
  pure def doCrash(s: St, owner: int, wrote: int): Out =
    if (s.lock != owner or s.held == 0) refuse(s, "idle", false) else crashHeld(s, wrote)

  // Someone alters (mode 2) or deletes (mode 0) the sink file of a slot.
  pure def doTamper(s: St, src: int, pos: int, mode: int): Out = {
    val row = getSlot(s, src, pos)
    if (row.eid == 0 or row.sink == 0) refuse(s, "idle", false)
    else { s: mark(putSlot(s, src, pos, { ...row, sink: mode }), "tamper", "none"), ok: true }
  }

  pure def ackRow(s: St, src: int, pos: int, p: int, tokOk: bool, cancel: int): Out = {
    val row = getSlot(s, src, p)
    val auth = tokOk and p == pos
    val ev = if (auth and (row.ph == 1 or row.ph == 2)) evidenceOf(row.sink) else "missing"
    val v = ackDecide(row.ph, auth, ev, cur(s, src), p, cancel == 1)
    if (v == "confirm")
      {
        s: { ...setCur(putSlot(s, src, p, { ...row, ph: 3, pub: true, rec: true }), src, p), res: v, eff: "confirm" },
        ok: true
      }
    else refuse(s, v, v == "already")
  }

  pure def doAck(s: St, src: int, pos: int, eid: int, tokOk: bool, cancel: int): Out =
    if (s.lock != -1) refuse(s, "busy", false)
    else if (findPos(s, src, eid) == 0) refuse(s, "unknown", false)
    else ackRow(s, src, pos, findPos(s, src, eid), tokOk, cancel)

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------
  action commit(i: Inp, o: Out): bool = all {
    inp' = i,
    st' = o.s,
    acc' = o.ok,
  }

  action init: bool = all {
    inp' = { op: "init", owner: 0, src: 0, pos: 0, eid: 0, tokOk: true, flag: 0 },
    st' = initSt,
    acc' = true,
  }

  action receive(src: int, pos: int, eid: int, alt: int): bool =
    commit({ op: "receive", owner: 0, src: src, pos: pos, eid: eid, tokOk: true, flag: alt },
           doReceive(st, src, pos, eid, alt))

  action deliver(owner: int, src: int, pos: int, eid: int, tokOk: bool, cancel: int): bool =
    commit({ op: "deliver", owner: owner, src: src, pos: pos, eid: eid, tokOk: tokOk, flag: cancel },
           doDeliver(st, owner, src, pos, eid, tokOk, cancel))

  action publish(owner: int, outcome: int): bool =
    commit({ op: "publish", owner: owner, src: 0, pos: 0, eid: 0, tokOk: true, flag: outcome },
           doPublish(st, owner, outcome))

  action crash(owner: int, wrote: int): bool =
    commit({ op: "crash", owner: owner, src: 0, pos: 0, eid: 0, tokOk: true, flag: wrote },
           doCrash(st, owner, wrote))

  action tamper(src: int, pos: int, mode: int): bool =
    commit({ op: "tamper", owner: 0, src: src, pos: pos, eid: 0, tokOk: true, flag: mode },
           doTamper(st, src, pos, mode))

  action ack(src: int, pos: int, eid: int, tokOk: bool, cancel: int): bool =
    commit({ op: "ack", owner: 0, src: src, pos: pos, eid: eid, tokOk: tokOk, flag: cancel },
           doAck(st, src, pos, eid, tokOk, cancel))

  action step: bool = any {
    all {
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet eid = oneOf(Set(1, 2))
      nondet alt = oneOf(Set(0, 1))
      receive(src, pos, eid, alt)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet src = oneOf(Set(0, 1))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet eid = oneOf(Set(1, 2))
      nondet tokOk = oneOf(Set(true, false))
      nondet cancel = oneOf(Set(0, 1))
      deliver(owner, src, pos, eid, tokOk, cancel)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet outcome = oneOf(Set(0, 1, 2))
      publish(owner, outcome)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet wrote = oneOf(Set(0, 1))
      crash(owner, wrote)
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
      nondet eid = oneOf(Set(1, 2))
      nondet tokOk = oneOf(Set(true, false))
      nondet cancel = oneOf(Set(0, 1))
      ack(src, pos, eid, tokOk, cancel)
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
      (x.eid == 0) implies (x.ph == 0 and not(x.pub) and not(x.rec) and x.sink == 0 and x.writes == 0 and x.gen == 0 and x.tok == 0),
      // One receipt per confirmed row, and only for it.
      x.rec == (x.ph == 3),
      // The success marker belongs to issued or confirmed rows only.
      x.pub implies (x.ph == 1 or x.ph == 3),
      // At most one publication per row, ever.
      x.writes <= 1,
      // Pending rows have no owner generation, every later phase has one.
      (x.eid != 0 and x.ph == 0) implies x.gen == 0,
      (x.eid != 0 and x.ph >= 1) implies x.gen > 0,
      // An unsettled row sits right after the cursor.
      isOpen(x) implies (pos == c + 1),
      // A confirmed row has its frame in the sink.
      (x.ph == 3 and x.eid != 0) implies x.writes == 1,
    }
  }

  val safe = all {
    slotOk(st, 0, 1), slotOk(st, 0, 2), slotOk(st, 0, 3),
    slotOk(st, 1, 1), slotOk(st, 1, 2), slotOk(st, 1, 3),
    // Allow one unsettled row per source.
    openCount(st, 0) <= 1,
    openCount(st, 1) <= 1,
    // The cursor never passes the positions of the model.
    st.c0 >= 0 and st.c0 <= 3 and st.c1 >= 0 and st.c1 <= 3,
    // The lock names the one issued row of its owner.
    (st.lock == -1) == (st.held == 0),
    (st.held != 0) implies (getSlot(st, st.held / 10, st.held % 10).ph == 1),
    // A refused request never changes the cursors.
    (inp.op == "ack" and inp.tokOk == false) implies (st.res == "refuse" or st.res == "busy" or st.res == "unknown"),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  // Receive, deliver, publish, ack, then exact retries of each step.
  run happy_run = init
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "accept" and st.a1.ph == 0 and st.c0 == 0 and safe)
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "duplicate" and st.nextTok == 2 and safe)
    .then(deliver(0, 0, 1, 1, true, 0)).expect(acc and st.res == "issue" and st.a1.ph == 1 and st.lock == 0 and safe)
    .then(publish(0, 0)).expect(acc and st.res == "published" and st.a1.pub and st.a1.sink == 1 and st.lock == -1 and safe)
    .then(deliver(1, 0, 1, 1, true, 0)).expect(acc and st.res == "awaiting_ack" and st.a1.writes == 1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and st.a1.ph == 3 and st.a1.rec and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "already" and st.c0 == 1 and safe)
    .then(deliver(1, 0, 1, 1, true, 0)).expect(acc and st.res == "confirmed" and st.a1.writes == 1 and safe)
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "duplicate" and st.c0 == 1 and safe)
    .then(receive(0, 2, 2, 0)).expect(acc and st.res == "accept" and st.a2.ph == 0 and safe)

  // Changed bytes, an occupied position and a second ID at the same position conflict.
  run conflict_run = init
    .then(receive(0, 1, 1, 0))
    .then(receive(0, 1, 1, 1)).expect(not(acc) and st.res == "conflict" and st.nextTok == 2 and safe)
    .then(receive(0, 1, 2, 0)).expect(not(acc) and st.res == "conflict" and st.a1.eid == 1 and safe)
    .then(receive(0, 2, 1, 0)).expect(not(acc) and st.res == "conflict" and safe)

  // One unsettled row per source. Overlap does not consume the next input.
  run overlap_run = init
    .then(receive(0, 1, 1, 0))
    .then(receive(0, 2, 2, 0)).expect(not(acc) and st.res == "overlap" and st.a2.eid == 0 and st.nextTok == 2 and safe)
    .then(receive(1, 1, 1, 0)).expect(acc and st.res == "accept" and st.b1.eid == 1 and safe)
    .then(receive(0, 3, 2, 0)).expect(not(acc) and st.res == "overlap" and safe)

  run gap_run = init
    .then(receive(0, 2, 1, 0)).expect(not(acc) and st.res == "gap" and st.a2.eid == 0 and safe)
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "accept" and safe)

  // Wrong token or cursor never issues and never advances.
  run wrong_authority_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, false, 0)).expect(not(acc) and st.res == "refuse" and st.a1.ph == 0 and st.lock == -1 and safe)
    .then(deliver(0, 0, 2, 1, true, 0)).expect(not(acc) and st.res == "refuse" and st.a1.ph == 0 and safe)
    .then(deliver(0, 0, 1, 1, true, 0)).expect(acc and st.res == "issue" and safe)
    .then(publish(0, 0))
    .then(ack(0, 1, 1, false, 0)).expect(not(acc) and st.res == "refuse" and st.c0 == 0 and st.a1.ph == 1 and safe)
    .then(ack(0, 2, 1, true, 0)).expect(not(acc) and st.res == "refuse" and st.c0 == 0 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and safe)
    .then(ack(0, 1, 1, false, 0)).expect(not(acc) and st.res == "refuse" and st.c0 == 1 and st.a1.ph == 3 and safe)

  // Pending cannot be acknowledged.
  run pending_ack_run = init
    .then(receive(0, 1, 1, 0))
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "not_pending" and st.c0 == 0 and safe)

  // The owner dies after issue and before publication. Nothing proves it
  // published, so the event is uncertain, never reissued and never confirmed.
  run crash_before_publish_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0)).expect(st.lock == 0)
    .then(crash(0, 0)).expect(acc and st.lock == -1 and st.a1.ph == 1 and not(st.a1.pub) and st.a1.writes == 0 and safe)
    .then(deliver(1, 0, 1, 1, true, 0)).expect(not(acc) and st.res == "mark_uncertain" and st.a1.ph == 2 and st.a1.writes == 0 and safe)
    .then(deliver(1, 0, 1, 1, true, 0)).expect(not(acc) and st.res == "blocked" and st.a1.writes == 0 and st.lock == -1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "missing" and st.c0 == 0 and st.a1.ph == 2 and safe)
    .then(receive(0, 1, 1, 0)).expect(acc and st.res == "duplicate" and safe)
    .then(receive(0, 2, 2, 0)).expect(not(acc) and st.res == "overlap" and safe)

  // The owner dies after the sink write and before the marker. A later owner
  // marks uncertainty, then verified evidence recovers it to confirmed.
  run crash_after_publish_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0))
    .then(crash(0, 1)).expect(st.a1.sink == 1 and st.a1.writes == 1 and not(st.a1.pub) and st.lock == -1 and safe)
    .then(deliver(1, 0, 1, 1, true, 0)).expect(st.res == "mark_uncertain" and st.a1.ph == 2 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and st.a1.ph == 3 and st.a1.writes == 1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "already" and safe)

  // A second process cannot take the lock, publish, ack or settle for the owner.
  run busy_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0))
    .then(deliver(1, 0, 1, 1, true, 0)).expect(not(acc) and st.res == "busy" and st.lock == 0 and st.a1.ph == 1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "busy" and st.c0 == 0 and safe)
    .then(receive(1, 1, 1, 0)).expect(not(acc) and st.res == "busy" and st.b1.eid == 0 and safe)
    .then(publish(1, 0)).expect(not(acc) and st.res == "no_owner" and st.a1.writes == 0 and st.lock == 0 and safe)
    .then(publish(0, 0)).expect(acc and st.res == "published" and st.lock == -1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "confirm" and safe)

  // Cancellation before issue leaves the row pending. After verified evidence
  // it leaves the cursor where it was.
  run cancel_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 1)).expect(not(acc) and st.res == "cancel" and st.a1.ph == 0 and st.lock == -1 and safe)
    .then(deliver(0, 0, 1, 1, true, 0)).expect(st.res == "issue")
    .then(publish(0, 0))
    .then(ack(0, 1, 1, true, 1)).expect(not(acc) and st.res == "cancel" and st.c0 == 0 and st.a1.ph == 1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(acc and st.res == "confirm" and st.c0 == 1 and safe)

  // An interrupted or failed attempt is uncertain and never publishes again.
  run interrupted_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0))
    .then(publish(0, 2)).expect(not(acc) and st.res == "uncertain" and st.a1.ph == 2 and st.a1.writes == 0 and st.lock == -1 and safe)
    .then(deliver(0, 0, 1, 1, true, 0)).expect(not(acc) and st.res == "blocked" and st.a1.writes == 0 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "missing" and st.c0 == 0 and safe)

  // Altered or deleted sink evidence blocks the cursor and the reissue.
  run altered_evidence_run = init
    .then(receive(0, 1, 1, 0))
    .then(deliver(0, 0, 1, 1, true, 0))
    .then(publish(0, 0))
    .then(tamper(0, 1, 2)).expect(acc and st.a1.sink == 2 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "mismatch" and st.c0 == 0 and st.a1.ph == 1 and safe)
    .then(tamper(0, 1, 0)).expect(acc and st.a1.sink == 0 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "missing" and st.c0 == 0 and safe)
    .then(deliver(0, 0, 1, 1, true, 0)).expect(st.res == "awaiting_ack" and st.a1.writes == 1 and safe)

  // Independent sources reuse IDs and keep their own cursors.
  run independent_sources_run = init
    .then(receive(0, 1, 1, 0))
    .then(receive(1, 1, 1, 0)).expect(acc and st.res == "accept" and safe)
    .then(deliver(0, 0, 1, 1, true, 0))
    .then(publish(0, 0))
    .then(ack(0, 1, 1, true, 0)).expect(st.c0 == 1 and st.c1 == 0 and st.b1.ph == 0 and safe)
    .then(deliver(1, 1, 1, 1, true, 0))
    .then(publish(1, 0))
    .then(ack(1, 1, 1, true, 0)).expect(st.c0 == 1 and st.c1 == 1 and safe)
    .then(receive(0, 2, 1, 0)).expect(not(acc) and st.res == "conflict" and safe)
    .then(receive(0, 2, 2, 0)).expect(acc and st.res == "accept" and safe)

  // A deliver for an unknown event changes nothing.
  run unknown_run = init
    .then(deliver(0, 0, 1, 1, true, 0)).expect(not(acc) and st.res == "unknown" and st.lock == -1 and safe)
    .then(ack(0, 1, 1, true, 0)).expect(not(acc) and st.res == "unknown" and safe)
}
