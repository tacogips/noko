// Quint model of R5 one-shot routine occurrences (docs/migration/noko-event-occurrence.md,
// "Ledger invariant and ownership"). Two routines, each with its own source,
// three positions per source and four midnight ticks 1 to 4. A tick call
// carries the position, the overlap counts and a policy. Calendar conversion
// and SQLite atomicity are native obligations and stay out of the model. Here
// the observation of one tick is derived from its midnight, so the replay can
// drive the production calendar search and the production decisions.
//
// Tick modes: 0 observed one second after midnight, so the tick is due and
// fresh; 1 observed two hours after, so the tick is stale; 2 an impossible
// rule, so there is no match; 3 observed exactly at midnight, so the previous
// midnight is selected, which is a day old and stale.
// Policies: 0 skip, 1 cancelRunning, 2 queue with the default cap of one,
// 3 concurrent without a cap.
// Source ownership: 0 free, 1 bound to its routine, 2 ordinary receive rows.
// Row phases: 0 pending, 3 confirmed.
//
// Every state records the operation and its inputs, the decision slug in `res`
// and the effect in `eff`. odin/occurrence/replay rebuilds each state from the
// inputs alone through production evaluate, admit and ledger_decide, and
// compares every field. `safe` is written from the design text.
module occurrence {
  type Inp = { op: str, src: int, day: int, pos: int, mode: int, active: int, queued: int, pol: int }

  type Slot = { day: int, ph: int, tok: int, pl: int }

  type St = {
    c0: int, c1: int, own0: int, own1: int,
    a1: Slot, a2: Slot, a3: Slot, b1: Slot, b2: Slot, b3: Slot,
    nextTok: int, pa: int, pq: int,
    res: str, eff: str
  }

  type Out = { s: St, ok: bool }

  var inp: Inp
  var st: St
  var acc: bool

  pure val empty: Slot = { day: 0, ph: 0, tok: 0, pl: 0 }

  pure val initSt: St = {
    c0: 0, c1: 0, own0: 0, own1: 0,
    a1: empty, a2: empty, a3: empty, b1: empty, b2: empty, b3: empty,
    nextTok: 1, pa: 0, pq: 0,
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
  pure def own(s: St, src: int): int = if (src == 0) s.own0 else s.own1
  pure def setOwn(s: St, src: int, v: int): St = if (src == 0) { ...s, own0: v } else { ...s, own1: v }

  pure def mark(s: St, r: str, e: str): St = { ...s, res: r, eff: e }

  pure def findDay(s: St, src: int, day: int): int =
    if (getSlot(s, src, 1).day == day) 1
    else if (getSlot(s, src, 2).day == day) 2
    else if (getSlot(s, src, 3).day == day) 3
    else 0

  pure def isOpen(x: Slot): bool = x.day != 0 and x.ph < 3
  pure def openCount(s: St, src: int): int =
    (if (isOpen(getSlot(s, src, 1))) 1 else 0) +
    (if (isOpen(getSlot(s, src, 2))) 1 else 0) +
    (if (isOpen(getSlot(s, src, 3))) 1 else 0)

  pure def lastDay(s: St, src: int): int =
    if (getSlot(s, src, 3).day != 0) getSlot(s, src, 3).day
    else if (getSlot(s, src, 2).day != 0) getSlot(s, src, 2).day
    else getSlot(s, src, 1).day

  // ---------------------------------------------------------------------
  // Decisions, written from the design text.
  // ---------------------------------------------------------------------
  pure def outcomeOf(mode: int): str =
    if (mode == 2) "no_match" else if (mode == 0) "eligible" else "stale"

  pure def decideOf(pol: int, active: int, queued: int): str =
    if (pol == 3) "start"
    else if (active == 0) "start"
    else if (pol == 0) "skip"
    else if (pol == 1) "cancel_and_start"
    else if (queued < 1) "enqueue"
    else "full"

  pure def projA(pol: int, active: int, d: str): int =
    if (d == "start" or d == "cancel_and_start") (if (pol == 3) active + 1 else 1) else active

  pure def projQ(queued: int, d: str): int = if (d == "enqueue") queued + 1 else queued

  pure def payloadOf(pol: int, active: int, queued: int): int = pol * 100 + active * 10 + queued

  pure def ledgerDecide(s: St, src: int, day: int, pos: int, d: str, pl: int): str = {
    val found = findDay(s, src, day)
    val same = found == pos and getSlot(s, src, found).pl == pl
    val held = getSlot(s, src, pos).day != 0
    if (own(s, src) == 2) "conflict"
    else if (found != 0) (if (same) "duplicate" else "conflict")
    else if (d == "skip") "skipped"
    else if (d == "full") "full"
    else if (held) "conflict"
    else if (openCount(s, src) > 0) "overlap"
    else if (pos != cur(s, src) + 1) "gap"
    else if (day <= lastDay(s, src)) "rollback"
    else "accept"
  }

  // ---------------------------------------------------------------------
  // Transitions
  // ---------------------------------------------------------------------
  pure def refuse(s: St, r: str, ok: bool): Out = { s: mark(s, r, "none"), ok: ok }

  pure def doTick(s: St, src: int, day: int, pos: int, mode: int, active: int, queued: int, pol: int): Out = {
    val d = decideOf(pol, active, queued)
    val pl = payloadOf(pol, active, queued)
    val v = ledgerDecide(s, src, day, pos, d, pl)
    if (outcomeOf(mode) != "eligible") refuse({ ...s, pa: 0, pq: 0 }, outcomeOf(mode), true)
    else if (v == "accept")
      {
        s: { ...setOwn(putSlot(s, src, pos, { day: day, ph: 0, tok: s.nextTok, pl: pl }), src, 1),
             nextTok: s.nextTok + 1, pa: projA(pol, active, d), pq: projQ(queued, d), res: v, eff: "insert" },
        ok: true
      }
    else refuse({ ...s, pa: projA(pol, active, d), pq: projQ(queued, d) }, v, v == "duplicate" or v == "skipped")
  }

  pure def doAck(s: St, src: int): Out = {
    val p = cur(s, src) + 1
    val row = getSlot(s, src, p)
    if (p > 3 or not(isOpen(row))) refuse(s, "idle", false)
    else { s: { ...setCur(putSlot(s, src, p, { ...row, ph: 3 }), src, p), res: "confirm", eff: "confirm" }, ok: true }
  }

  pure def doOrdinary(s: St, src: int): Out =
    if (own(s, src) == 1) refuse(s, "conflict", false)
    else if (own(s, src) == 0) { s: mark(setOwn(s, src, 2), "accept", "ordinary"), ok: true }
    else refuse(s, "accept", true)

  // The process dies before the commit (0) or after it with the reply lost (1).
  // Either way the committed state is exactly what it was.
  pure def doCrash(s: St, src: int, after: int): Out = refuse(s, "crash", true)

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------
  action commit(i: Inp, o: Out): bool = all {
    inp' = i,
    st' = o.s,
    acc' = o.ok,
  }

  action init: bool = all {
    inp' = { op: "init", src: 0, day: 0, pos: 0, mode: 0, active: 0, queued: 0, pol: 0 },
    st' = initSt,
    acc' = true,
  }

  action tick(src: int, day: int, pos: int, mode: int, active: int, queued: int, pol: int): bool =
    commit({ op: "tick", src: src, day: day, pos: pos, mode: mode, active: active, queued: queued, pol: pol },
           doTick(st, src, day, pos, mode, active, queued, pol))

  action ack(src: int): bool =
    commit({ op: "ack", src: src, day: 0, pos: 0, mode: 0, active: 0, queued: 0, pol: 0 }, doAck(st, src))

  action ordinary(src: int): bool =
    commit({ op: "ordinary", src: src, day: 0, pos: 0, mode: 0, active: 0, queued: 0, pol: 0 }, doOrdinary(st, src))

  action crash(src: int, after: int): bool =
    commit({ op: "crash", src: src, day: 0, pos: 0, mode: 0, active: 0, queued: after, pol: 0 }, doCrash(st, src, after))

  action step: bool = any {
    all {
      nondet src = oneOf(Set(0, 1))
      nondet day = oneOf(Set(1, 2, 3, 4))
      nondet pos = oneOf(Set(1, 2, 3))
      nondet mode = oneOf(Set(0, 0, 0, 1, 2, 3))
      nondet active = oneOf(Set(0, 1, 2))
      nondet queued = oneOf(Set(0, 1))
      nondet pol = oneOf(Set(0, 1, 2, 3))
      tick(src, day, pos, mode, active, queued, pol)
    },
    all {
      nondet src = oneOf(Set(0, 1))
      ack(src)
    },
    all {
      nondet src = oneOf(Set(0, 1))
      ordinary(src)
    },
    all {
      nondet src = oneOf(Set(0, 1))
      nondet after = oneOf(Set(0, 1))
      crash(src, after)
    },
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------
  pure def slotOk(s: St, src: int, pos: int): bool = {
    val x = getSlot(s, src, pos)
    val c = cur(s, src)
    val before = if (pos == 1) 0 else getSlot(s, src, pos - 1).day
    all {
      (x.day != 0) implies ((x.ph == 3) == (pos <= c)),
      (pos <= c) implies (x.day != 0),
      (x.day == 0) implies (x.ph == 0 and x.tok == 0 and x.pl == 0),
      // Accepted seconds strictly increase along the positions.
      (x.day != 0) implies (x.day > before),
      // No hole: a row exists only when its predecessor does.
      (x.day != 0 and pos > 1) implies (before != 0),
      // An unsettled row sits right after the cursor.
      isOpen(x) implies (pos == c + 1),
      // Occurrence rows only live in a source bound to the routine.
      (x.day != 0) implies (own(s, src) == 1),
    }
  }

  pure def srcOk(s: St, src: int): bool = all {
    slotOk(s, src, 1), slotOk(s, src, 2), slotOk(s, src, 3),
    openCount(s, src) <= 1,
    // Binding and its first row commit together or not at all.
    (own(s, src) == 1) == (getSlot(s, src, 1).day != 0),
    // At most one position and one token per second.
    cur(s, src) >= 0 and cur(s, src) <= 3,
  }

  val safe = all {
    srcOk(st, 0), srcOk(st, 1),
    // Tokens are unique and below the next token.
    st.a1.tok < st.nextTok and st.a2.tok < st.nextTok and st.a3.tok < st.nextTok,
    st.b1.tok < st.nextTok and st.b2.tok < st.nextTok and st.b3.tok < st.nextTok,
    // Nothing is written for no match, stale, skip, full or a crash.
    (inp.op == "tick" and (st.res == "no_match" or st.res == "stale" or st.res == "skipped" or st.res == "full")) implies st.eff == "none",
    (inp.op == "crash") implies st.eff == "none",
    // An accepted tick always starts a pending row.
    (st.eff == "insert") implies (inp.op == "tick" and st.res == "accept"),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  // Accept, retry exactly, settle, next second, retry after settlement.
  run happy_run = init
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept" and st.a1.ph == 0 and st.own0 == 1 and st.c0 == 0 and st.pa == 1 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "duplicate" and st.nextTok == 2 and safe)
    .then(ack(0)).expect(acc and st.res == "confirm" and st.c0 == 1 and st.a1.ph == 3 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "duplicate" and st.c0 == 1 and st.nextTok == 2 and safe)
    .then(tick(0, 2, 2, 0, 0, 0, 0)).expect(acc and st.res == "accept" and st.a2.day == 2 and safe)

  // A changed request, an occupied position and a changed decision conflict.
  run conflict_run = init
    .then(tick(0, 1, 1, 0, 0, 0, 0))
    .then(tick(0, 1, 1, 0, 1, 0, 0)).expect(not(acc) and st.res == "conflict" and st.nextTok == 2 and safe)
    .then(tick(0, 2, 1, 0, 0, 0, 0)).expect(not(acc) and st.res == "conflict" and st.a1.day == 1 and safe)
    .then(tick(0, 1, 2, 0, 0, 0, 0)).expect(not(acc) and st.res == "conflict" and st.a2.day == 0 and safe)

  // One unsettled tick per source. Overlap is refused before gap checks.
  run overlap_run = init
    .then(tick(0, 1, 1, 0, 0, 0, 0))
    .then(tick(0, 2, 2, 0, 0, 0, 0)).expect(not(acc) and st.res == "overlap" and st.a2.day == 0 and st.nextTok == 2 and safe)
    .then(tick(0, 3, 3, 0, 0, 0, 0)).expect(not(acc) and st.res == "overlap" and safe)
    .then(tick(1, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept" and st.own1 == 1 and safe)

  run gap_run = init
    .then(tick(0, 1, 2, 0, 0, 0, 0)).expect(not(acc) and st.res == "gap" and st.own0 == 0 and st.nextTok == 1 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept" and safe)

  // After settlement an older unseen second is refused, the last second is not repeated.
  run rollback_run = init
    .then(tick(0, 2, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept")
    .then(ack(0)).expect(st.c0 == 1)
    .then(tick(0, 1, 2, 0, 0, 0, 0)).expect(not(acc) and st.res == "rollback" and st.a2.day == 0 and st.nextTok == 2 and safe)
    .then(tick(0, 2, 2, 0, 0, 0, 0)).expect(not(acc) and st.res == "conflict" and safe)
    .then(tick(0, 2, 1, 0, 0, 0, 0)).expect(acc and st.res == "duplicate" and safe)
    .then(tick(0, 3, 2, 0, 0, 0, 0)).expect(acc and st.res == "accept" and st.a2.day == 3 and safe)

  // Skip and a full queue write nothing. The queue cap defaults to one.
  run overlap_policy_run = init
    .then(tick(0, 1, 1, 0, 1, 0, 0)).expect(acc and st.res == "skipped" and st.eff == "none" and st.own0 == 0 and st.nextTok == 1 and st.pa == 1 and safe)
    .then(tick(0, 1, 1, 0, 1, 1, 2)).expect(not(acc) and st.res == "full" and st.eff == "none" and st.own0 == 0 and st.pq == 1 and safe)
    .then(tick(0, 1, 1, 0, 1, 0, 2)).expect(acc and st.res == "accept" and st.pa == 1 and st.pq == 1 and st.a1.pl == 210 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 2)).expect(not(acc) and st.res == "conflict" and safe)
    .then(ack(0))
    .then(tick(0, 2, 2, 0, 2, 0, 1)).expect(acc and st.res == "accept" and st.pa == 1 and safe)
    .then(ack(0))
    .then(tick(0, 3, 3, 0, 2, 0, 3)).expect(acc and st.res == "accept" and st.pa == 3 and safe)

  // No match, stale and the exact boundary write nothing.
  run due_boundary_run = init
    .then(tick(0, 1, 1, 2, 0, 0, 0)).expect(acc and st.res == "no_match" and st.eff == "none" and st.own0 == 0 and safe)
    .then(tick(0, 1, 1, 1, 0, 0, 0)).expect(acc and st.res == "stale" and st.eff == "none" and safe)
    .then(tick(0, 1, 1, 3, 0, 0, 0)).expect(acc and st.res == "stale" and st.eff == "none" and st.nextTok == 1 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept" and safe)

  // A crash before the commit leaves nothing. After it the retry is a duplicate.
  run crash_run = init
    .then(crash(0, 0)).expect(acc and st.own0 == 0 and st.nextTok == 1 and st.eff == "none" and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept")
    .then(crash(0, 1)).expect(acc and st.own0 == 1 and st.a1.day == 1 and st.nextTok == 2 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "duplicate" and st.nextTok == 2 and safe)

  // Two routines keep separate sources, cursors and ticks.
  run second_routine_run = init
    .then(tick(0, 1, 1, 0, 0, 0, 0))
    .then(tick(1, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept" and st.b1.tok == 2 and safe)
    .then(ack(0)).expect(st.c0 == 1 and st.c1 == 0 and st.b1.ph == 0 and safe)
    .then(ack(1)).expect(st.c0 == 1 and st.c1 == 1 and safe)
    .then(tick(0, 2, 2, 0, 0, 0, 0)).expect(acc and st.res == "accept" and st.c1 == 1 and safe)

  // An ordinary source collision is refused in both orders.
  run ordinary_collision_run = init
    .then(ordinary(0)).expect(acc and st.own0 == 2 and safe)
    .then(tick(0, 1, 1, 0, 0, 0, 0)).expect(not(acc) and st.res == "conflict" and st.a1.day == 0 and st.nextTok == 1 and safe)
    .then(tick(1, 1, 1, 0, 0, 0, 0)).expect(acc and st.res == "accept")
    .then(ordinary(1)).expect(not(acc) and st.res == "conflict" and st.own1 == 1 and safe)

  // A tick that cannot be acknowledged yet.
  run idle_ack_run = init
    .then(ack(0)).expect(not(acc) and st.res == "idle" and st.c0 == 0 and safe)
}
