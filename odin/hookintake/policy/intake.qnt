// Quint model of verified local hook intake (docs/migration/noko-verified-events.md,
// "Durable invariant" and "Acceptance and proof"). It models two sources, four
// replay keys, three relay IDs, two content digests, two outcome slots per
// source, two one-shot owners that race for one writer lock, the request gate,
// cancellation before and inside the transaction, a crash on either side of the
// commit, the derived checkpoint with lag, ahead and hole tampering, and the
// delivery ack that moves the R5 cursor. Quotas are small so saturation is
// reachable: three keys and two outcomes per source. The signed 64-bit limits
// are covered by the Lean proof and by native tests, not here.
//
// Every state records the operation and its inputs in `inp`, the decision slug
// in `res`, the effect counts, the status code and the receipt. The runner in
// odin/hookintake/policy/replay rebuilds each state from the inputs alone and
// calls the production decisions of odin/hookintake/policy: gate_decide,
// admit_decide, admit_effects, admit_status and checkpoint_decide. It compares
// verdict, effects, keys, counts, receipts, the delivery cursor and the intake
// checkpoint of both sources at every step. `safe` is written from the design
// text over the recorded state.
//
// Slot phase: 0 empty, 1 pending R5 row, 2 confirmed R5 row, 3 dead letter.
// Source bad: 0 clean, 1 checkpoint ahead, 2 hole in the intake evidence.
// Status code is recorded only where the policy defines one: 200, 202, 204,
// 409, 422, 429 and 503. Other results carry zero.
module intake {
  type Inp = {
    op: str, owner: int, src: int, key: int, rid: int, dig: int,
    auth: bool, scope: bool, fresh: bool, fetched: bool, sup: bool,
    canc: bool, late: bool, crash: int, flag: int
  }

  type Slot = { rid: int, dig: int, ph: int }

  type Src = {
    k1: int, k2: int, k3: int, k4: int,
    o1: Slot, o2: Slot,
    cur: int, ck: int, bad: int
  }

  type St = {
    a: Src, b: Src, lock: int,
    res: str, ek: int, eo: int, ep: int, ed: int, ec: int, code: int, rcpt: int
  }

  type Out = { s: St, ok: bool }

  var inp: Inp
  var st: St
  var acc: bool

  pure val KEYQ: int = 3
  pure val OUTQ: int = 2

  pure val emptySlot: Slot = { rid: 0, dig: 0, ph: 0 }

  pure val emptySrc: Src = {
    k1: 0, k2: 0, k3: 0, k4: 0, o1: emptySlot, o2: emptySlot, cur: 0, ck: 0, bad: 0
  }

  pure val initSt: St = {
    a: emptySrc, b: emptySrc, lock: -1,
    res: "init", ek: 0, eo: 0, ep: 0, ed: 0, ec: 0, code: 0, rcpt: 0
  }

  pure def getSrc(s: St, i: int): Src = if (i == 0) s.a else s.b
  pure def putSrc(s: St, i: int, x: Src): St = if (i == 0) { ...s, a: x } else { ...s, b: x }

  pure def getKey(x: Src, k: int): int =
    if (k == 1) x.k1 else if (k == 2) x.k2 else if (k == 3) x.k3 else x.k4
  pure def setKey(x: Src, k: int, v: int): Src =
    if (k == 1) { ...x, k1: v } else if (k == 2) { ...x, k2: v } else if (k == 3) { ...x, k3: v } else { ...x, k4: v }

  pure def getOut(x: Src, i: int): Slot = if (i == 1) x.o1 else x.o2
  pure def setOut(x: Src, i: int, o: Slot): Src = if (i == 1) { ...x, o1: o } else { ...x, o2: o }

  pure def keyCount(x: Src): int =
    (if (x.k1 != 0) 1 else 0) + (if (x.k2 != 0) 1 else 0) + (if (x.k3 != 0) 1 else 0) + (if (x.k4 != 0) 1 else 0)
  pure def outCount(x: Src): int = (if (x.o1.ph != 0) 1 else 0) + (if (x.o2.ph != 0) 1 else 0)
  pure def pendingCount(x: Src): int = (if (x.o1.ph == 1) 1 else 0) + (if (x.o2.ph == 1) 1 else 0)
  pure def confirmedCount(x: Src): int = (if (x.o1.ph == 2) 1 else 0) + (if (x.o2.ph == 2) 1 else 0)
  pure def findRelay(x: Src, r: int): int =
    if (x.o1.ph != 0 and x.o1.rid == r) 1 else if (x.o2.ph != 0 and x.o2.rid == r) 2 else 0
  pure def pendingSlot(x: Src): int = if (x.o1.ph == 1) 1 else if (x.o2.ph == 1) 2 else 0

  pure def mark(s: St, r: str): St =
    { ...s, res: r, ek: 0, eo: 0, ep: 0, ed: 0, ec: 0, code: 0, rcpt: 0 }

  pure def refuse(s: St, r: str, ok: bool): Out = { s: mark(s, r), ok: ok }

  // ---------------------------------------------------------------------
  // The decisions, written from the design text.
  // ---------------------------------------------------------------------

  // Authentication first, then scope, freshness, cancellation and only then
  // the fetched drop.
  pure def gateDecide(auth: bool, scope: bool, fresh: bool, canc: bool, fetched: bool): str =
    if (not(auth)) "unauthorized"
    else if (not(scope)) "forbidden"
    else if (not(fresh)) "stale"
    else if (canc) "cancel_gate"
    else if (fetched) "drop_fetched"
    else "proceed"

  // Replay key first, then relay ID, then capacity. An existing exact retry
  // resolves at capacity and under cancellation.
  pure def admitDecide(rf: bool, rsame: bool, rdead: bool, qf: bool, qsame: bool, qdead: bool,
                       keyCount: int, outs: int, cursor: int, nextPos: int, unsettled: bool,
                       sup: bool, late: bool): str =
    if (rf) (if (not(rsame)) "conflict" else if (rdead) "duplicate_dead" else "duplicate")
    else if (qf) (
      if (not(qsame)) "conflict"
      else if (keyCount >= KEYQ) "pressure"
      else if (late) "cancel"
      else if (qdead) "alias_dead"
      else "alias"
    )
    else if (late) "cancel"
    else if (keyCount >= KEYQ or outs >= OUTQ) "pressure"
    else if (not(sup)) "dead_letter"
    else if (unsettled) "pressure"
    else if (nextPos != cursor + 1) "exhausted"
    else "accept"

  pure def codeOf(v: str): int =
    if (v == "accept") 202
    else if (v == "duplicate" or v == "alias") 200
    else if (v == "dead_letter" or v == "duplicate_dead" or v == "alias_dead") 422
    else if (v == "conflict") 409
    else if (v == "pressure") 429
    else 503

  pure def newKeys(v: str): int = if (v == "accept" or v == "dead_letter" or v == "alias" or v == "alias_dead") 1 else 0
  pure def newOuts(v: str): int = if (v == "accept" or v == "dead_letter") 1 else 0
  pure def newPend(v: str): int = if (v == "accept") 1 else 0
  pure def newDead(v: str): int = if (v == "dead_letter") 1 else 0

  // Checkpoint against the contiguous and the highest stored intake sequence.
  pure def cpDecide(stored: int, contiguous: int, highest: int): str =
    if (highest != contiguous) "hole"
    else if (stored > contiguous) "ahead"
    else if (stored == contiguous) "equal"
    else "lagging"

  // ---------------------------------------------------------------------
  // Transitions as pure functions
  // ---------------------------------------------------------------------

  // The one atomic write of a verdict. The checkpoint follows the intake
  // sequence of a new outcome. An alias adds a key and nothing else.
  pure def commitReq(x: Src, v: str, k: int, r: int, d: int): Src = {
    val seq = outCount(x) + 1
    if (v == "accept") { ...setOut(setKey(x, k, seq), seq, { rid: r, dig: d, ph: 1 }), ck: seq }
    else if (v == "dead_letter") { ...setOut(setKey(x, k, seq), seq, { rid: r, dig: d, ph: 3 }), ck: seq }
    else if (v == "alias" or v == "alias_dead") setKey(x, k, findRelay(x, r))
    else x
  }

  pure def receiptOf(x: Src, v: str, k: int, r: int): int =
    if (v == "accept" or v == "dead_letter") outCount(x) + 1
    else if (v == "duplicate" or v == "duplicate_dead") getKey(x, k)
    else if (v == "alias" or v == "alias_dead") findRelay(x, r)
    else 0

  // Runs under the writer lock. A writable open validates the checkpoint and
  // repairs a lagging one before the decision. The repair is its own commit.
  pure def admitLocked(s: St, owner: int, src: int, key: int, rid: int, dig: int,
                       sup: bool, late: bool, crash: int): Out = {
    val x0 = getSrc(s, src)
    if (x0.bad != 0) refuse({ ...s, lock: -1 }, "corrupt", false)
    else {
      val x = if (x0.ck < outCount(x0)) { ...x0, ck: outCount(x0) } else x0
      val s1 = { ...putSrc(s, src, x), lock: -1 }
      val seq = getKey(x, key)
      val rseq = findRelay(x, rid)
      val rowR = getOut(x, seq)
      val rowQ = getOut(x, rseq)
      val v = admitDecide(
        seq != 0, rowR.rid == rid and rowR.dig == dig, rowR.ph == 3,
        rseq != 0, rowQ.dig == dig, rowQ.ph == 3,
        keyCount(x), outCount(x), x.cur, x.cur + 1, pendingCount(x) > 0, sup, late)
      if (crash == 1) refuse(s1, "crash_before", false)
      else {
        val s2 = putSrc(s1, src, commitReq(x, v, key, rid, dig))
        {
          s: { ...s2, res: v, ek: newKeys(v), eo: newOuts(v), ep: newPend(v), ed: newDead(v), ec: 0,
               code: codeOf(v), rcpt: receiptOf(x, v, key, rid) },
          ok: crash == 0 and (v == "accept" or v == "duplicate" or v == "alias")
        }
      }
    }
  }

  pure def doRequest(s: St, owner: int, src: int, key: int, rid: int, dig: int,
                     auth: bool, scope: bool, fresh: bool, fetched: bool, sup: bool,
                     canc: bool, late: bool, crash: int): Out = {
    val g = gateDecide(auth, scope, fresh, canc, fetched)
    if (g == "drop_fetched") { s: { ...mark(s, g), code: 204 }, ok: true }
    else if (g != "proceed") refuse(s, g, false)
    else if (s.lock != -1 and s.lock != owner) refuse(s, "busy", false)
    else admitLocked(s, owner, src, key, rid, dig, sup, late, crash)
  }

  pure def doHold(s: St, owner: int): Out =
    if (s.lock == -1) { s: mark({ ...s, lock: owner }, "locked"), ok: true }
    else refuse(s, "busy", false)

  pure def doRelease(s: St, owner: int): Out =
    if (s.lock == owner) { s: mark({ ...s, lock: -1 }, "released"), ok: true }
    else refuse(s, "idle", false)

  // Delivery ack of the one pending R5 row. This is the only way the delivery
  // cursor moves. Intake never calls it.
  pure def doAck(s: St, owner: int, src: int): Out = {
    val x = getSrc(s, src)
    val p = pendingSlot(x)
    if (s.lock != -1 and s.lock != owner) refuse(s, "busy", false)
    else if (p == 0) refuse(s, "not_pending", false)
    else {
      s: mark(putSrc(s, src, setOut({ ...x, cur: x.cur + 1 }, p, { ...getOut(x, p), ph: 2 })), "confirm"),
      ok: true
    }
  }

  // Lag lowers the checkpoint, ahead raises it past the evidence and hole
  // adds a gap. Corruption stays until the store is rebuilt.
  pure def doTamper(s: St, src: int, mode: int): Out = {
    val x = getSrc(s, src)
    if (x.bad != 0) refuse(s, "idle", false)
    else if (mode == 0) (
      if (x.ck > 0) { s: mark(putSrc(s, src, { ...x, ck: x.ck - 1 }), "tamper"), ok: true }
      else refuse(s, "idle", false)
    )
    else if (mode == 1) { s: mark(putSrc(s, src, { ...x, ck: outCount(x) + 1, bad: 1 }), "tamper"), ok: true }
    else { s: mark(putSrc(s, src, { ...x, bad: 2 }), "tamper"), ok: true }
  }

  // An authorized open. Read-only opens report a lagging checkpoint as stale
  // and never write. Writable opens repair it under the lock. Ahead and hole
  // are refused either way.
  pure def doOpen(s: St, owner: int, src: int, writable: bool): Out = {
    val x = getSrc(s, src)
    val c = outCount(x)
    val rel = cpDecide(x.ck, c, if (x.bad == 2) c + 1 else c)
    if (rel == "ahead" or rel == "hole") refuse(s, "refused", false)
    else if (rel == "equal") refuse(s, "equal", true)
    else if (not(writable)) refuse(s, "stale", true)
    else if (s.lock != -1 and s.lock != owner) refuse(s, "busy", false)
    else { s: mark(putSrc(s, src, { ...x, ck: c }), "repaired"), ok: true }
  }

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------
  action commit(i: Inp, o: Out): bool = all {
    inp' = i,
    st' = o.s,
    acc' = o.ok,
  }

  action init: bool = all {
    inp' = { op: "init", owner: 0, src: 0, key: 0, rid: 0, dig: 0, auth: true, scope: true, fresh: true,
             fetched: false, sup: true, canc: false, late: false, crash: 0, flag: 0 },
    st' = initSt,
    acc' = true,
  }

  action request(owner: int, src: int, key: int, rid: int, dig: int,
                 auth: bool, scope: bool, fresh: bool, fetched: bool, sup: bool,
                 canc: bool, late: bool, crash: int): bool =
    commit({ op: "request", owner: owner, src: src, key: key, rid: rid, dig: dig, auth: auth, scope: scope,
             fresh: fresh, fetched: fetched, sup: sup, canc: canc, late: late, crash: crash, flag: 0 },
           doRequest(st, owner, src, key, rid, dig, auth, scope, fresh, fetched, sup, canc, late, crash))

  action hold(owner: int): bool =
    commit({ op: "hold", owner: owner, src: 0, key: 0, rid: 0, dig: 0, auth: true, scope: true, fresh: true,
             fetched: false, sup: true, canc: false, late: false, crash: 0, flag: 0 },
           doHold(st, owner))

  action release(owner: int): bool =
    commit({ op: "release", owner: owner, src: 0, key: 0, rid: 0, dig: 0, auth: true, scope: true, fresh: true,
             fetched: false, sup: true, canc: false, late: false, crash: 0, flag: 0 },
           doRelease(st, owner))

  action ack(owner: int, src: int): bool =
    commit({ op: "ack", owner: owner, src: src, key: 0, rid: 0, dig: 0, auth: true, scope: true, fresh: true,
             fetched: false, sup: true, canc: false, late: false, crash: 0, flag: 0 },
           doAck(st, owner, src))

  action tamper(src: int, mode: int): bool =
    commit({ op: "tamper", owner: 0, src: src, key: 0, rid: 0, dig: 0, auth: true, scope: true, fresh: true,
             fetched: false, sup: true, canc: false, late: false, crash: 0, flag: mode },
           doTamper(st, src, mode))

  action openSrc(owner: int, src: int, writable: int): bool =
    commit({ op: "open", owner: owner, src: src, key: 0, rid: 0, dig: 0, auth: true, scope: true, fresh: true,
             fetched: false, sup: true, canc: false, late: false, crash: 0, flag: writable },
           doOpen(st, owner, src, writable == 1))

  // Plain requests. goodBy is a fully authorized request with a supported kind.
  action goodBy(owner: int, src: int, key: int, rid: int, dig: int): bool =
    request(owner, src, key, rid, dig, true, true, true, false, true, false, false, 0)
  action good(src: int, key: int, rid: int, dig: int): bool = goodBy(0, src, key, rid, dig)
  action unsupported(src: int, key: int, rid: int, dig: int): bool =
    request(0, src, key, rid, dig, true, true, true, false, false, false, false, 0)

  // One draw selects the gate fact, so the random walk reaches every gate
  // result and the store with useful frequency.
  action step: bool = any {
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet src = oneOf(Set(0, 1))
      nondet key = oneOf(Set(1, 2, 3, 4))
      nondet rid = oneOf(Set(1, 2, 3))
      nondet dig = oneOf(Set(1, 2))
      nondet g = oneOf(Set(0, 1, 2, 3, 4, 5, 6, 7, 8, 9))
      nondet kind = oneOf(Set(0, 1, 2, 3))
      nondet l = oneOf(Set(0, 1, 2, 3, 4, 5))
      nondet c = oneOf(Set(0, 1, 2, 3, 4, 5, 6, 7))
      request(owner, src, key, rid, dig, g != 1, g != 2, g != 3, g == 4, kind != 0, g == 5, l == 0,
              if (c == 0) 1 else if (c == 1) 2 else 0)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      hold(owner)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      release(owner)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet src = oneOf(Set(0, 1))
      ack(owner, src)
    },
    all {
      nondet src = oneOf(Set(0, 1))
      nondet mode = oneOf(Set(0, 1, 2))
      tamper(src, mode)
    },
    all {
      nondet owner = oneOf(Set(0, 1))
      nondet src = oneOf(Set(0, 1))
      nondet writable = oneOf(Set(0, 1))
      openSrc(owner, src, writable)
    },
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------
  pure def keyOk(x: Src, k: int): bool = {
    val v = getKey(x, k)
    v == 0 or (v >= 1 and v <= 2 and getOut(x, v).ph != 0)
  }

  pure def keysTo(x: Src, i: int): int =
    (if (x.k1 == i) 1 else 0) + (if (x.k2 == i) 1 else 0) + (if (x.k3 == i) 1 else 0) + (if (x.k4 == i) 1 else 0)

  pure def slotOk(x: Src, i: int): bool = {
    val o = getOut(x, i)
    all {
      o.ph >= 0 and o.ph <= 3,
      // An empty slot carries nothing.
      (o.ph == 0) implies (o.rid == 0 and o.dig == 0),
      // Every outcome has at least one replay key and every key has an outcome.
      (o.ph != 0) implies (keysTo(x, i) >= 1 and o.rid >= 1),
      // Every stored outcome has a stable receipt role.
      (o.ph != 0) implies (o.ph == 1 or o.ph == 2 or o.ph == 3),
    }
  }

  pure def srcOk(x: Src): bool = all {
    keyOk(x, 1), keyOk(x, 2), keyOk(x, 3), keyOk(x, 4),
    slotOk(x, 1), slotOk(x, 2),
    // The intake sequence is contiguous from 1.
    (x.o1.ph == 0) implies (x.o2.ph == 0),
    // One outcome per scoped relay ID.
    not(x.o1.ph != 0 and x.o2.ph != 0 and x.o1.rid == x.o2.rid),
    // Counts stay within quotas.
    keyCount(x) <= KEYQ, outCount(x) <= OUTQ, outCount(x) <= keyCount(x),
    // One unsettled R5 row and the cursor is the confirmed prefix.
    pendingCount(x) <= 1,
    x.cur == confirmedCount(x),
    // The checkpoint never passes the evidence unless the store was tampered.
    (x.bad == 0) implies (x.ck <= outCount(x)),
    (x.bad == 1) implies (x.ck == outCount(x) + 1),
    (x.bad == 2) implies (x.ck <= outCount(x)),
    x.bad >= 0 and x.bad <= 2,
    x.cur >= 0 and x.cur <= OUTQ,
  }

  pure def noEffect(r: str): bool =
    not(r == "accept" or r == "dead_letter" or r == "alias" or r == "alias_dead")

  val safe = all {
    srcOk(st.a), srcOk(st.b),
    st.lock >= -1 and st.lock <= 1,
    // Intake never moves the delivery cursor, and dead letters allocate no R5 row.
    st.ec == 0,
    st.ep + st.ed == st.eo,
    st.eo <= st.ek,
    st.ep <= 1 and st.ed <= 1 and st.ek <= 1,
    // Refusals, drops, duplicates and conflicts write nothing.
    noEffect(st.res) implies (st.ek == 0 and st.eo == 0 and st.ep == 0 and st.ed == 0),
    (st.res == "drop_fetched") implies (st.code == 204 and st.eo == 0),
    // A request that failed authority never reaches the store.
    (inp.op == "request" and (not(inp.auth) or not(inp.scope) or not(inp.fresh))) implies
      (st.res == "unauthorized" or st.res == "forbidden" or st.res == "stale"),
    // A dead letter has the terminal status and no pending row.
    (st.res == "dead_letter") implies (st.code == 422 and st.ep == 0 and st.ed == 1),
    (st.res == "accept") implies (st.code == 202 and st.ep == 1 and st.rcpt >= 1),
    st.rcpt >= 0 and st.rcpt <= OUTQ,
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  // Accept, exact retry, ack, retry after ack, and release of the next slot.
  run happy_run = init
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "accept" and st.code == 202 and st.rcpt == 1 and st.ek == 1 and st.eo == 1 and st.ep == 1 and st.ed == 0 and st.ec == 0 and st.a.cur == 0 and st.a.ck == 1 and st.a.o1.ph == 1 and st.a.k1 == 1 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.code == 200 and st.rcpt == 1 and st.ek == 0 and st.eo == 0 and st.a.ck == 1 and safe)
    .then(ack(0, 0)).expect(acc and st.res == "confirm" and st.a.cur == 1 and st.a.o1.ph == 2 and st.a.ck == 1 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and st.a.cur == 1 and safe)
    .then(good(0, 2, 2, 1)).expect(acc and st.res == "accept" and st.rcpt == 2 and st.a.cur == 1 and st.a.ck == 2 and st.a.o2.ph == 1 and safe)

  // Authority failures and fetched drops never touch the store, even while
  // another owner holds the lock.
  run reject_run = init
    .then(request(0, 0, 1, 1, 1, false, true, true, false, true, false, false, 0)).expect(not(acc) and st.res == "unauthorized" and st.a.o1.ph == 0 and st.a.k1 == 0 and safe)
    .then(request(0, 0, 1, 1, 1, true, false, true, false, true, false, false, 0)).expect(not(acc) and st.res == "forbidden" and st.a.o1.ph == 0 and safe)
    .then(request(0, 0, 1, 1, 1, true, true, false, true, true, false, false, 0)).expect(not(acc) and st.res == "stale" and st.a.o1.ph == 0 and safe)
    .then(request(0, 0, 1, 1, 1, false, false, false, true, true, true, true, 2)).expect(not(acc) and st.res == "unauthorized" and st.a.ck == 0 and safe)
    .then(request(0, 0, 1, 1, 1, true, true, true, true, true, false, false, 0)).expect(acc and st.res == "drop_fetched" and st.code == 204 and st.eo == 0 and st.a.o1.ph == 0 and st.a.ck == 0 and safe)
    .then(hold(1)).expect(acc and st.lock == 1)
    .then(request(0, 0, 1, 1, 1, false, true, true, false, true, false, false, 0)).expect(not(acc) and st.res == "unauthorized" and st.lock == 1 and safe)
    .then(request(0, 0, 1, 1, 1, true, true, true, true, true, false, false, 0)).expect(acc and st.res == "drop_fetched" and st.lock == 1 and safe)
    .then(release(1)).expect(acc and st.res == "released" and st.lock == -1)

  // A new key for the same relay content aliases the one outcome.
  run alias_run = init
    .then(good(0, 1, 1, 1)).expect(st.res == "accept")
    .then(good(0, 2, 1, 1)).expect(acc and st.res == "alias" and st.code == 200 and st.rcpt == 1 and st.ek == 1 and st.eo == 0 and st.ep == 0 and st.a.k2 == 1 and st.a.o2.ph == 0 and st.a.ck == 1 and safe)
    .then(good(0, 2, 1, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and st.ek == 0 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and st.a.o2.ph == 0 and safe)

  // Reused key with changed content and reused relay ID with changed content conflict.
  run conflict_run = init
    .then(good(0, 1, 1, 1)).expect(st.res == "accept")
    .then(good(0, 1, 1, 2)).expect(not(acc) and st.res == "conflict" and st.code == 409 and st.rcpt == 0 and st.eo == 0 and safe)
    .then(good(0, 1, 2, 1)).expect(not(acc) and st.res == "conflict" and st.ek == 0 and safe)
    .then(good(0, 2, 1, 2)).expect(not(acc) and st.res == "conflict" and st.a.k2 == 0 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.a.ck == 1 and st.a.o2.ph == 0 and safe)

  // One unsettled row blocks new work. Outcome and key quotas refuse new
  // allocations without eviction. Existing retries still resolve at capacity.
  // Ack releases the blocked slot.
  run saturation_run = init
    .then(good(0, 1, 1, 1)).expect(st.res == "accept")
    .then(good(0, 2, 2, 1)).expect(not(acc) and st.res == "pressure" and st.code == 429 and st.a.o2.ph == 0 and st.a.k2 == 0 and safe)
    .then(ack(0, 0)).expect(st.res == "confirm" and st.a.cur == 1)
    .then(good(0, 2, 2, 1)).expect(acc and st.res == "accept" and st.rcpt == 2 and st.a.cur == 1 and safe)
    .then(ack(0, 0)).expect(st.res == "confirm" and st.a.cur == 2 and safe)
    .then(good(0, 3, 3, 1)).expect(not(acc) and st.res == "pressure" and st.a.k3 == 0 and st.a.ck == 2 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and safe)
    .then(good(0, 2, 2, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 2 and safe)
    .then(good(0, 3, 1, 1)).expect(acc and st.res == "alias" and st.rcpt == 1 and st.a.k3 == 1 and safe)
    .then(good(0, 4, 2, 1)).expect(not(acc) and st.res == "pressure" and st.a.k4 == 0 and safe)
    .then(good(0, 3, 1, 1)).expect(acc and st.res == "duplicate" and safe)
    .then(good(1, 1, 1, 1)).expect(acc and st.res == "accept" and st.b.cur == 0 and st.a.cur == 2 and safe)

  // Cancellation before the effect and inside the transaction writes nothing.
  // It never hides an existing outcome.
  run cancel_run = init
    .then(request(0, 0, 1, 1, 1, true, true, true, false, true, true, false, 0)).expect(not(acc) and st.res == "cancel_gate" and st.a.ck == 0 and st.a.k1 == 0 and safe)
    .then(request(0, 0, 1, 1, 1, true, true, true, false, true, false, true, 0)).expect(not(acc) and st.res == "cancel" and st.code == 503 and st.eo == 0 and st.a.k1 == 0 and st.a.o1.ph == 0 and st.a.ck == 0 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "accept" and safe)
    .then(request(0, 0, 1, 1, 1, true, true, true, false, true, false, true, 0)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and safe)
    .then(request(0, 0, 2, 1, 1, true, true, true, false, true, false, true, 0)).expect(not(acc) and st.res == "cancel" and st.a.k2 == 0 and safe)
    .then(request(0, 0, 2, 2, 1, true, true, true, false, true, false, true, 0)).expect(not(acc) and st.res == "cancel" and st.a.o2.ph == 0 and safe)

  // A crash before the commit leaves nothing and releases the lock. A fresh
  // retry succeeds.
  run crash_before_run = init
    .then(hold(0)).expect(acc and st.lock == 0)
    .then(request(0, 0, 1, 1, 1, true, true, true, false, true, false, false, 1)).expect(not(acc) and st.res == "crash_before" and st.lock == -1 and st.a.k1 == 0 and st.a.o1.ph == 0 and st.a.ck == 0 and st.eo == 0 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "accept" and st.rcpt == 1 and safe)

  // A crash after the commit and before the reply keeps the outcome. The fresh
  // retry resolves to the same receipt and writes nothing.
  run crash_after_run = init
    .then(request(0, 0, 1, 1, 1, true, true, true, false, true, false, false, 2)).expect(not(acc) and st.res == "accept" and st.lock == -1 and st.a.k1 == 1 and st.a.o1.ph == 1 and st.a.ck == 1 and st.rcpt == 1 and st.eo == 1 and safe)
    .then(good(0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and st.eo == 0 and st.a.cur == 0 and safe)
    .then(request(0, 0, 3, 2, 1, true, true, true, false, false, false, false, 2)).expect(not(acc) and st.res == "dead_letter" and st.a.o2.ph == 3 and st.rcpt == 2 and safe)

  // A lagging checkpoint is stale for a read-only open and is repaired by a
  // writable open or by the next admission. Ahead and hole are refused and
  // stop every admission of that source only.
  run repair_run = init
    .then(good(0, 1, 1, 1)).expect(st.a.ck == 1)
    .then(tamper(0, 0)).expect(acc and st.a.ck == 0 and safe)
    .then(openSrc(0, 0, 0)).expect(acc and st.res == "stale" and st.a.ck == 0 and safe)
    .then(openSrc(0, 0, 1)).expect(acc and st.res == "repaired" and st.a.ck == 1 and safe)
    .then(openSrc(0, 0, 1)).expect(acc and st.res == "equal" and st.a.ck == 1 and safe)
    .then(tamper(0, 0)).expect(st.a.ck == 0)
    .then(good(0, 2, 2, 1)).expect(not(acc) and st.res == "pressure" and st.a.ck == 1 and st.a.o2.ph == 0 and safe)
    .then(tamper(0, 1)).expect(acc and st.a.bad == 1 and st.a.ck == 2 and safe)
    .then(openSrc(0, 0, 1)).expect(not(acc) and st.res == "refused" and st.a.ck == 2 and safe)
    .then(openSrc(0, 0, 0)).expect(not(acc) and st.res == "refused" and safe)
    .then(good(0, 2, 2, 1)).expect(not(acc) and st.res == "corrupt" and st.a.k2 == 0 and st.a.ck == 2 and safe)
    .then(good(1, 1, 1, 1)).expect(acc and st.res == "accept" and st.b.ck == 1 and safe)
    .then(tamper(1, 2)).expect(acc and st.b.bad == 2 and safe)
    .then(openSrc(0, 1, 1)).expect(not(acc) and st.res == "refused" and st.b.ck == 1 and safe)
    .then(good(1, 2, 2, 1)).expect(not(acc) and st.res == "corrupt" and st.b.o2.ph == 0 and safe)

  // A supported-kind failure becomes a terminal dead letter with no R5 row. It
  // stays terminal on retry, aliases keep it dead and a conflict is refused.
  run dead_letter_run = init
    .then(unsupported(0, 1, 1, 1)).expect(not(acc) and st.res == "dead_letter" and st.code == 422 and st.rcpt == 1 and st.ek == 1 and st.eo == 1 and st.ep == 0 and st.ed == 1 and st.ec == 0 and st.a.o1.ph == 3 and st.a.cur == 0 and st.a.ck == 1 and safe)
    .then(unsupported(0, 1, 1, 1)).expect(not(acc) and st.res == "duplicate_dead" and st.code == 422 and st.rcpt == 1 and st.eo == 0 and st.ed == 0 and safe)
    .then(good(0, 1, 1, 1)).expect(not(acc) and st.res == "duplicate_dead" and st.a.o1.ph == 3 and safe)
    .then(unsupported(0, 2, 1, 1)).expect(not(acc) and st.res == "alias_dead" and st.code == 422 and st.rcpt == 1 and st.ek == 1 and st.eo == 0 and st.a.k2 == 1 and safe)
    .then(unsupported(0, 1, 1, 2)).expect(not(acc) and st.res == "conflict" and safe)
    .then(good(0, 3, 2, 1)).expect(acc and st.res == "accept" and st.rcpt == 2 and st.a.o2.ph == 1 and st.a.cur == 0 and safe)
    .then(ack(0, 0)).expect(acc and st.res == "confirm" and st.a.cur == 1 and st.a.o1.ph == 3 and st.a.o2.ph == 2 and safe)

  // Two one-shot owners meet only inside the lock. The loser is busy, writes
  // nothing, and a fresh retry resolves to the winner's outcome.
  run owners_run = init
    .then(hold(0)).expect(acc and st.res == "locked" and st.lock == 0)
    .then(goodBy(1, 0, 1, 1, 1)).expect(not(acc) and st.res == "busy" and st.lock == 0 and st.a.o1.ph == 0 and safe)
    .then(ack(1, 0)).expect(not(acc) and st.res == "busy" and safe)
    .then(release(1)).expect(not(acc) and st.res == "idle" and st.lock == 0)
    .then(release(0)).expect(acc and st.res == "released" and st.lock == -1)
    .then(goodBy(1, 0, 1, 1, 1)).expect(acc and st.res == "accept" and st.lock == -1 and safe)
    .then(goodBy(0, 0, 1, 1, 1)).expect(acc and st.res == "duplicate" and st.rcpt == 1 and st.a.ck == 1 and safe)
    .then(hold(1)).expect(acc and st.lock == 1)
    .then(goodBy(1, 1, 1, 1, 1)).expect(acc and st.res == "accept" and st.lock == -1 and st.b.o1.ph == 1 and safe)

  // Two sources reuse keys, relay IDs and digests without interference.
  run independent_sources_run = init
    .then(good(0, 1, 1, 1)).expect(st.res == "accept")
    .then(good(1, 1, 1, 1)).expect(acc and st.res == "accept" and st.b.o1.ph == 1 and safe)
    .then(ack(0, 0)).expect(st.a.cur == 1 and st.b.cur == 0 and st.b.o1.ph == 1 and safe)
    .then(good(1, 1, 1, 2)).expect(not(acc) and st.res == "conflict" and safe)
    .then(good(1, 2, 1, 1)).expect(acc and st.res == "alias" and st.b.k2 == 1 and st.a.k2 == 0 and safe)
    .then(good(0, 2, 1, 2)).expect(not(acc) and st.res == "conflict" and st.a.k2 == 0 and safe)
}
