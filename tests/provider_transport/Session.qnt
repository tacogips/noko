// Independent finite model of the provider HTTPS dialer session
// (docs/migration/noko-provider-transport.md, odin/providertransport).
// Written from the design, not generated from Odin. Time is in ticks, one tick
// is one second (replay multiplies by 1_000_000_000). Address ids are listed in
// Session.vectors.md. Every action records its operation name and its complete
// input record so an ITF replay can drive the production decisions from inputs
// alone. Probes (cancel, revoke) are set by explicit signal operations and read
// by every guard, like the host callbacks.
//
// Resolver lifetime has two parts. `resolverLive` is the logical lifetime: it
// starts at an admitted dial and ends at seal or at the first teardown. The
// Darwin API delivers one reply per family port and a delivered port is consumed,
// so a native cancel is only legal for a family that has no delivery. The native
// outstanding set is therefore `resolverLive` minus the delivered families
// (`done4`, `done6`) and `resolverCancels` counts logical teardowns of a live
// resolver. The replay derives the native port counts and the cancelled set from
// these fields and compares them exactly.
//
// Snapshot order is A records, then AAAA records, whatever the callback order.
// A family that failed (error status or more than MAX_RECORDS records in one
// delivery) ends the wait at the next seal, as the production wait loop does.
module session {
  pure val MAX_RECORDS = 64
  pure val CONNECT_CAP = 10
  pure val HEAD_CAP = 60
  pure val IDLE_CAP = 60
  pure val PORT = 443

  type Input = {
    kind: str, dest: int, row: int, shape: str,
    fam: int, n: int, ids: List[int], last: bool, err: bool,
    ok: bool, peer: int, port: int, tls: str,
    now: int, req: int, sent: int, rkind: str, amount: int,
    limit: int, deadline: int, dur: int
  }

  type Mark = { now: int, end: int, dest: int, pin: int, peer: int }

  type State = {
    stage: str, fault: str, phase: str, dest: int, targetOk: bool,
    dials: int, resolverStarts: int, connects: int, connectTo: int,
    acc: List[int], acc6: List[int], n4: int, n6: int, dialLim: int,
    total: int, done4: bool, done6: bool, resErr: bool, sealed: bool,
    pin: int, pinSet: bool, peerOk: bool, peerId: int, tlsDone: bool,
    trustPending: bool, recheckOk: bool, handed: bool, closed: bool,
    writes: int, bytes: int, possible: bool, lastWrite: Mark,
    writesAtFault: int, writesAtRelease: int,
    rx: int, headSeen: bool, eof: bool, ioFailed: bool,
    start: int, turnEnd: int, prev: int, phaseEnd: int, opEnd: int,
    cancelled: bool, revoked: bool, fired: bool, clockFault: bool,
    fdOpen: bool, fdCloses: int, resolverLive: bool, resolverCancels: int, tlsLive: bool,
    late: int, reentry: bool, frees: int
  }

  type Out = { res: str, st: State }

  pure val noInput: Input = {
    kind: "", dest: 0, row: 0, shape: "exact",
    fam: 0, n: 0, ids: [], last: false, err: false,
    ok: true, peer: 0, port: 443, tls: "ok",
    now: 0, req: 0, sent: 0, rkind: "payload", amount: 0,
    limit: 0, deadline: 0, dur: 0
  }

  pure val noMark: Mark = { now: -1, end: -1, dest: 0, pin: 0, peer: 0 }

  pure val blank: State = {
    stage: "Bound", fault: "None", phase: "Setup", dest: 0, targetOk: false,
    dials: 0, resolverStarts: 0, connects: 0, connectTo: 0,
    acc: [], acc6: [], n4: 0, n6: 0, dialLim: 0, total: 0, done4: false, done6: false, resErr: false, sealed: false,
    pin: 0, pinSet: false, peerOk: false, peerId: 0, tlsDone: false,
    trustPending: false, recheckOk: false, handed: false, closed: false,
    writes: 0, bytes: 0, possible: false, lastWrite: noMark,
    writesAtFault: -1, writesAtRelease: -1,
    rx: 0, headSeen: false, eof: false, ioFailed: false,
    start: 0, turnEnd: 0, prev: 0, phaseEnd: 0, opEnd: 0,
    cancelled: false, revoked: false, fired: false, clockFault: false,
    fdOpen: false, fdCloses: 0, resolverLive: false, resolverCancels: 0, tlsLive: false,
    late: 0, reentry: false, frees: 0
  }

  var op: str
  var inp: Input
  var res: str
  var m: State

  // ---------------------------------------------------------------- helpers

  // Public ids 1..3. See Session.vectors.md for the byte tuples.
  pure def isPublic(id: int): bool = id >= 1 and id <= 3
  pure def allPublic(l: List[int]): bool = l.foldl(true, (a, x) => a and isPublic(x))
  // The final snapshot: A records first, then AAAA records.
  pure def snap(s: State): List[int] = s.acc.concat(s.acc6)
  // A delivered family that production classifies as failed.
  pure def famFailed(s: State): bool =
    s.resErr or (s.done4 and s.n4 > MAX_RECORDS) or (s.done6 and s.n6 > MAX_RECORDS)
  pure def minI(a: int, b: int): int = if (a < b) a else b
  pure def maxI(a: int, b: int): int = if (a > b) a else b
  pure def mk(r: str, t: State): Out = { res: r, st: t }
  pure def inert(s: State): bool = s.stage == "Terminal" or s.stage == "Released"
  // The dial callback is serialized: these states exist only while it runs.
  pure def midDial(s: State): bool =
    s.stage == "Dialing" or s.stage == "Resolved" or s.stage == "Connected" or
    s.stage == "PeerVerified" or (s.stage == "Secure" and not(s.handed))
  pure def connOpen(s: State): bool =
    s.handed and not(s.closed) and s.stage == "Secure" and s.fault == "None"

  // First fault only. Released stays released.
  pure def stopWith(s: State, cause: str): State =
    if (s.stage == "Released") s
    else { ...s, stage: "Terminal",
           fault: if (s.fault == "None") cause else s.fault,
           writesAtFault: if (s.fault == "None") s.writes else s.writesAtFault }

  pure def teardown(s: State): State = { ...s,
    fdCloses: if (s.fdOpen) s.fdCloses + 1 else s.fdCloses, fdOpen: false,
    resolverCancels: if (s.resolverLive) s.resolverCancels + 1 else s.resolverCancels,
    resolverLive: false, tlsLive: false }

  // Order on a fresh tie: cancellation, absolute expiry, revocation, phase.
  // Equality expires.
  pure def gate(s: State, now: int): str =
    if (s.cancelled) "Cancelled"
    else if (now < s.start or now < s.prev) "Clock"
    else if (now >= s.turnEnd) "Turn"
    else if (s.revoked) "Revoked"
    else if (now >= s.phaseEnd or (s.opEnd > 0 and now >= s.opEnd)) "Phase"
    else "Ok"
  pure def gateRes(g: str): str = if (g == "Turn" or g == "Phase") "Timeout" else g
  pure def gateFault(g: str): str =
    if (g == "Cancelled") "Cancelled"
    else if (g == "Revoked") "Revoked"
    else if (g == "Clock") "Policy"
    else "Timeout"
  pure def bumped(s: State, g: str, now: int): State =
    if (g == "Ok" or g == "Revoked" or g == "Phase") { ...s, prev: now } else s
  // A failed gate latches the cause. Before hand-out the dial unwinds locally.
  pure def gateFail(s: State, g: str): State = {
    val t = stopWith(s, gateFault(g))
    val u = { ...t, fired: t.fired or g == "Turn" or g == "Phase",
              clockFault: t.clockFault or g == "Clock" }
    if (s.handed) u else teardown(u)
  }
  pure def checked(s: State, now: int): Out = {
    val g = gate(s, now)
    if (g == "Ok") mk("Ok", { ...s, prev: now })
    else mk(gateRes(g), gateFail(bumped(s, g, now), g))
  }
  pure def effEnd(s: State): int = {
    val e = minI(s.phaseEnd, s.turnEnd)
    if (s.opEnd > 0 and s.opEnd < e) s.opEnd else e
  }
  pure def clearOp(o: Out): Out = mk(o.res, { ...o.st, opEnd: 0 })

  // ------------------------------------------------------------- operations

  pure def doDial(s: State, i: Input): Out =
    if (midDial(s)) mk("Policy_Denied", { ...s, reentry: true })
    else if (s.stage != "Bound" or s.dials != 0) mk("Policy_Denied", stopWith(s, "Policy"))
    else {
      val spent = { ...s, dials: 1, dialLim: i.limit }
      if (i.row != s.dest or i.shape != "exact") mk("Policy_Denied", stopWith(spent, "Policy"))
      else {
        val adm = { ...spent, stage: "Dialing", resolverStarts: 1, targetOk: true }
        if (i.limit < 0) mk("Invalid_Input", stopWith(adm, "Policy"))
        else {
          val lim = if (i.limit > 0) minI(CONNECT_CAP, i.limit) else CONNECT_CAP
          val armed = { ...adm, phase: "Setup", phaseEnd: minI(s.start + lim, s.turnEnd), opEnd: 0 }
          val c = checked(armed, i.now)
          if (c.res != "Ok") c else mk("Ok", { ...c.st, resolverLive: true })
        }
      }
    }

  // A native resolver callback. Late, duplicate or sealed callbacks are ignored.
  pure def doAnswer(s: State, i: Input): Out = {
    val open = s.stage == "Dialing" and s.resolverLive and not(s.sealed)
    val famDone = if (i.fam == 4) s.done4 else s.done6
    if (not(open) or famDone) mk("Ignored", { ...s, late: s.late + 1 })
    else mk("Ok", { ...s,
      acc: if (i.fam == 4) s.acc.concat(i.ids) else s.acc,
      acc6: if (i.fam == 4) s.acc6 else s.acc6.concat(i.ids),
      n4: if (i.fam == 4) s.n4 + i.n else s.n4,
      n6: if (i.fam == 4) s.n6 else s.n6 + i.n,
      total: s.total + i.n,
      resErr: s.resErr or i.err,
      done4: if (i.fam == 4) (i.last or i.err) else s.done4,
      done6: if (i.fam == 6) (i.last or i.err) else s.done6 })
  }

  pure def doSeal(s: State, i: Input): Out =
    if (inert(s)) mk("Failed", s)
    else {
      val c = checked(s, i.now)
      if (c.res != "Ok") c
      else if (s.stage != "Dialing" or s.sealed)
        mk("Policy_Denied", teardown(stopWith(c.st, "Policy")))
      else if (not(s.done4 and s.done6)) {
        // One failed family ends the wait. The family without a delivery is
        // cancelled by the teardown, a delivered one never is.
        if (famFailed(s)) mk("Resolution", teardown(stopWith({ ...c.st, sealed: true }, "Resolution")))
        else mk("Incomplete", c.st)
      }
      else {
        val sealedS = { ...c.st, sealed: true, resolverLive: false }
        val bad = famFailed(s) or s.total == 0 or s.total > MAX_RECORDS or not(allPublic(snap(s)))
        if (bad) mk("Resolution", teardown(stopWith(sealedS, "Resolution")))
        else mk("Ok", { ...sealedS, stage: "Resolved", pin: snap(s).nth(0), pinSet: true })
      }
    }

  pure def doConnect(s: State, i: Input): Out =
    if (inert(s)) mk("Failed", s)
    else {
      val c = checked(s, i.now)
      if (c.res != "Ok") c
      else if (s.stage != "Resolved" or s.connects != 0)
        mk("Policy_Denied", teardown(stopWith(c.st, "Policy")))
      else if (not(i.ok))
        mk("Connect", teardown(stopWith({ ...c.st, connects: 1, connectTo: s.pin }, "Connect")))
      else mk("Ok", { ...c.st, connects: 1, connectTo: s.pin, stage: "Connected", fdOpen: true })
    }

  // The actual peer is compared against the whole pinned tuple before TLS.
  pure def doPeer(s: State, i: Input): Out =
    if (inert(s)) mk("Failed", s)
    else if (s.stage != "Connected" or not(s.pinSet))
      mk("Policy_Denied", teardown(stopWith(s, "Policy")))
    else if (i.peer != s.pin or i.port != PORT) mk("Peer", teardown(stopWith(s, "Peer")))
    else {
      val c = checked(s, i.now)
      if (c.res != "Ok") c
      else mk("Ok", { ...c.st, stage: "PeerVerified", peerOk: true, peerId: i.peer })
    }

  // "stall" is trust evaluation that does not finish. Only time, cancellation
  // or revocation can end it.
  pure def doTls(s: State, i: Input): Out =
    if (inert(s)) mk("Failed", s)
    else {
      val c = checked(s, i.now)
      if (c.res != "Ok") c
      else if (s.stage != "PeerVerified") mk("Policy_Denied", teardown(stopWith(c.st, "Policy")))
      else if (i.tls == "stall") mk("Pending", { ...c.st, trustPending: true, tlsLive: true })
      else if (i.tls == "validation")
        mk("Tls_Validation", teardown(stopWith(c.st, "Tls_Validation")))
      else if (i.tls == "protocol")
        mk("Tls_Protocol", teardown(stopWith(c.st, "Tls_Protocol")))
      else mk("Ok", { ...c.st, stage: "Secure", tlsDone: true, tlsLive: true, trustPending: false })
    }

  // Recheck the same socket, then hand out the connection and start the head phase.
  pure def doHandout(s: State, i: Input): Out =
    if (inert(s)) mk("Failed", s)
    else if (s.stage != "Secure" or s.handed) mk("Policy_Denied", teardown(stopWith(s, "Policy")))
    else if (i.peer != s.pin or i.port != PORT)
      mk("Policy_Denied", teardown(stopWith(s, "Policy")))
    else {
      val c = checked({ ...s, recheckOk: true }, i.now)
      if (c.res != "Ok") c
      else if (i.limit < 0) mk("Invalid_Input", teardown(stopWith(c.st, "Policy")))
      else {
        val lim = if (i.limit > 0) minI(HEAD_CAP, i.limit) else HEAD_CAP
        mk("Ok", { ...c.st, handed: true, phase: "Head",
                   phaseEnd: minI(s.start + lim, s.turnEnd), opEnd: 0 })
      }
    }

  pure def doTick(s: State, i: Input): Out =
    if (inert(s)) mk("Failed", s) else checked(s, i.now)

  // Every application send attempt is guarded again, including partial ones.
  // The possible write is latched before the send and never cleared.
  pure def doWrite(s: State, i: Input): Out =
    if (not(connOpen(s))) mk("Error", s)
    else {
      val g = gate(s, i.now)
      if (g != "Ok") clearOp(mk(gateRes(g), gateFail(bumped(s, g, i.now), g)))
      else {
        val s1 = { ...s, prev: i.now }
        val end = effEnd(s1)
        if (i.now >= end) clearOp(mk("Timeout", stopWith({ ...s1, fired: true }, "Timeout")))
        else {
          val counted = { ...s1, writes: s.writes + 1, possible: true, bytes: s.bytes + i.sent,
            lastWrite: { now: i.now, end: end, dest: s.dest, pin: s.pin, peer: s.peerId } }
          // A send that moves no bytes is a hard failure of the send. The attempt
          // stays counted and the session stops, as for a truncated read.
          if (i.sent == 0) clearOp(mk("Error", stopWith({ ...counted, ioFailed: true }, "Policy")))
          else clearOp(mk(if (i.sent >= i.req) "Ok" else "Partial", counted))
        }
      }
    }

  // Only a decoded payload read counts as progress, and only through the
  // client's set_deadline. Metadata and head bytes never move a deadline.
  pure def doRead(s: State, i: Input): Out =
    if (not(connOpen(s))) mk("Error", s)
    else {
      val g = gate(s, i.now)
      if (g != "Ok") clearOp(mk(gateRes(g), gateFail(bumped(s, g, i.now), g)))
      else {
        val s1 = { ...s, prev: i.now }
        if (i.rkind == "eof") clearOp(mk("Eof", { ...s1, eof: true }))
        else if (i.rkind == "truncated")
          clearOp(mk("Error", stopWith({ ...s1, ioFailed: true }, "Policy")))
        else clearOp(mk("Ok", { ...s1, rx: s.rx + i.amount,
                                headSeen: s.headSeen or i.rkind == "head" }))
      }
    }

  pure def doDeadline(s: State, i: Input): Out =
    if (s.stage == "Released" or midDial(s)) mk("Ignored", s)
    else {
      val headEnd = minI(s.start + HEAD_CAP, s.turnEnd)
      val idle = minI(i.now + IDLE_CAP, s.turnEnd)
      val e = minI(i.deadline, maxI(headEnd, idle))
      mk("Ok", { ...s, phaseEnd: maxI(e, 0), phase: if (s.headSeen) "Body" else s.phase })
    }

  pure def doTimeout(s: State, i: Input): Out =
    if (s.stage == "Released" or midDial(s) or i.dur <= 0) mk("False", s)
    else mk("True", { ...s, opEnd: i.now + i.dur })

  pure def doClose(s: State, i: Input): Out =
    if (s.stage == "Released") mk("Noop", s)
    else if (midDial(s)) mk("Refused", { ...s, reentry: true })
    else mk("Ok", { ...teardown(s), closed: true })

  pure def doRelease(s: State, i: Input): Out =
    if (s.stage == "Released") mk("Noop", s)
    else if (midDial(s)) mk("Refused", { ...s, reentry: true })
    else mk("Ok", { ...teardown(s), stage: "Released", closed: true,
                    frees: s.frees + 1, writesAtRelease: s.writes })

  pure def doReenter(s: State, i: Input): Out =
    if (s.stage == "Released") mk("Ignored", s)
    else if (i.kind == "dial") mk("Policy_Denied", { ...s, reentry: true })
    else if (i.kind == "conn") mk("Error", { ...stopWith(s, "Policy"), reentry: true })
    else mk("Refused", { ...s, reentry: true })

  pure def doLate(s: State, i: Input): Out = mk("Ignored", { ...s, late: s.late + 1 })

  // -------------------------------------------------------------- actions

  action commit(name: str, i: Input, o: Out): bool = all {
    op' = name, inp' = i, res' = o.res, m' = o.st
  }

  action initWith(d: int, te: int): bool = {
    val dead = d == 0
    all {
      te > 0,
      op' = "init", inp' = { ...noInput, dest: d, deadline: te },
      res' = if (dead) "Policy_Denied" else "Ok",
      m' = { ...blank, stage: if (dead) "Terminal" else "Bound",
             fault: if (dead) "Policy" else "None", dest: d, turnEnd: te, phaseEnd: te,
             writesAtFault: if (dead) 0 else -1 }
    }
  }

  action dial(row: int, shape: str, lim: int, t: int): bool = {
    val i = { ...noInput, row: row, shape: shape, limit: lim, now: t }
    commit("dial", i, doDial(m, i))
  }
  action answers(fam: int, ids: List[int], n: int, last: bool, err: bool): bool = {
    val i = { ...noInput, fam: fam, ids: ids, n: n, last: last, err: err }
    all { n >= ids.length(), n == 0 or ids.length() > 0, commit("answer", i, doAnswer(m, i)) }
  }
  action seal(t: int): bool = {
    val i = { ...noInput, now: t }
    commit("seal", i, doSeal(m, i))
  }
  action connect(ok: bool, t: int): bool = {
    val i = { ...noInput, ok: ok, now: t }
    commit("connect", i, doConnect(m, i))
  }
  action peer(id: int, port: int, t: int): bool = {
    val i = { ...noInput, peer: id, port: port, now: t }
    commit("peer", i, doPeer(m, i))
  }
  action tls(r: str, t: int): bool = {
    val i = { ...noInput, tls: r, now: t }
    commit("tls", i, doTls(m, i))
  }
  action handout(id: int, port: int, lim: int, t: int): bool = {
    val i = { ...noInput, peer: id, port: port, limit: lim, now: t }
    commit("handout", i, doHandout(m, i))
  }
  action tick(t: int): bool = {
    val i = { ...noInput, now: t }
    commit("tick", i, doTick(m, i))
  }
  action send(req: int, sent: int, t: int): bool = {
    val i = { ...noInput, req: req, sent: sent, now: t }
    all { sent >= 0, sent <= req, commit("write", i, doWrite(m, i)) }
  }
  action recv(kind: str, amount: int, t: int): bool = {
    val i = { ...noInput, rkind: kind, amount: amount, now: t }
    commit("read", i, doRead(m, i))
  }
  action setDeadline(d: int, t: int): bool = {
    val i = { ...noInput, deadline: d, now: t }
    commit("set_deadline", i, doDeadline(m, i))
  }
  action setTimeout(dur: int, t: int): bool = {
    val i = { ...noInput, dur: dur, now: t }
    commit("set_timeout", i, doTimeout(m, i))
  }
  action closeConn: bool = {
    val i = { ...noInput, kind: "close" }
    commit("close", i, doClose(m, i))
  }
  // The one client close of exploration. The client holds no connection, and so
  // has nothing to close, before the hand-out.
  action clientClose = all { m.handed, closeConn }
  action releaseNow: bool = {
    val i = { ...noInput, kind: "release" }
    commit("release", i, doRelease(m, i))
  }
  action reenter(kind: str): bool = {
    val i = { ...noInput, kind: kind }
    all { kind != "conn" or m.handed, commit("reenter", i, doReenter(m, i)) }
  }
  action lateCb(kind: str): bool = {
    val i = { ...noInput, kind: kind }
    commit("late", i, doLate(m, i))
  }
  action signalCancel: bool =
    commit("signal_cancel", { ...noInput, kind: "cancel" }, mk("Ok", { ...m, cancelled: true }))
  action signalRevoke: bool =
    commit("signal_revoke", { ...noInput, kind: "revoke" }, mk("Ok", { ...m, revoked: true }))

  // ----------------------------------------------------------- exploration

  action init = {
    nondet d = oneOf(Set(0, 1, 2, 3, 4, 5))
    nondet te = oneOf(Set(12, 100))
    initWith(d, te)
  }

  action step = {
    nondet dt = oneOf(Set(-1, 0, 1, 9, 10))
    nondet row = oneOf(Set(1, 2, 3, 4, 5))
    nondet shape = oneOf(Set("exact", "userinfo"))
    nondet fam = oneOf(Set(4, 6))
    nondet ids = oneOf(Set([], [1], [3], [4], [1, 4], [4, 1]))
    nondet n = oneOf(Set(0, 1, 2, 65))
    nondet flag = oneOf(Set(true, false))
    nondet who = oneOf(Set(1, 2, 3))
    nondet port = oneOf(Set(443, 8443))
    nondet r = oneOf(Set("ok", "validation", "protocol", "stall"))
    nondet rk = oneOf(Set("head", "metadata", "payload", "eof", "truncated"))
    nondet req = oneOf(Set(1, 4))
    nondet sent = oneOf(Set(0, 1, 4))
    nondet dur = oneOf(Set(-1, 1, 5))
    nondet lim = oneOf(Set(0, 3))
    val t = m.prev + dt
    // Exploration only takes steps that the production dial can take. The dial
    // is one serialized procedure and the pinned client holds no connection
    // before the hand-out, so a seal outside Dialing, a connect outside
    // Resolved, a peer check outside Connected, a second hand-out, a hand-out
    // with limits that differ from the dial, an unknown peer id, a connection
    // call or limit setter during the dial have no production path. Their
    // transitions stay defined above and the replay fails on any trace that
    // contains one of them.
    any {
      dial(row, shape, lim, t), answers(fam, ids, n, flag, false), answers(fam, ids, n, true, true),
      all { m.stage == "Dialing" or inert(m), seal(t) },
      all { m.stage == "Resolved" or inert(m), connect(flag, t) },
      all { m.stage == "Connected" or inert(m), peer(who, port, t) },
      tls(r, t),
      all { m.pinSet, inert(m) or not(m.handed), handout(m.pin, port, m.dialLim, t) },
      all { inert(m) or not(m.handed), handout(who, port, m.dialLim, t) },
      tick(t),
      all { not(midDial(m)), send(req, sent, t) },
      all { not(midDial(m)), recv(rk, 3, t) },
      all { not(midDial(m)), setDeadline(t + dur, t) },
      all { not(midDial(m)), setTimeout(dur, t) },
      clientClose, releaseNow,
      reenter("dial"), reenter("conn"), reenter("release"), lateCb("tls"),
      signalCancel, signalRevoke
    }
  }

  // ------------------------------------------------------------- invariants

  def safe = and {
    m.dials <= 1, m.connects <= 1, m.resolverStarts <= 1, m.fdCloses <= 1,
    m.resolverCancels <= 1, m.frees <= 1,
    not(m.resolverStarts == 1) or m.dials == 1,
    // one connect only after a sealed public answer and to the pinned tuple
    not(m.connects == 1) or (m.dials == 1 and m.pinSet and m.sealed and
      m.resolverStarts == 1 and m.connectTo == m.pin),
    // a stop is permanent: the fault only exists in terminal or released stages
    not(m.fault != "None") or inert(m),
    not(m.stage == "Secure") or (m.fault == "None" and m.peerOk and m.pinSet and m.tlsDone and
      m.dials == 1 and m.connects == 1 and m.peerId == m.pin),
    // exact binding and the whole chain of guards before any application write
    not(m.writes > 0) or (m.possible and m.handed and m.peerOk and m.recheckOk and m.tlsDone and
      m.pinSet and m.targetOk and m.dials == 1 and m.connects == 1),
    not(m.writes > 0) or (m.lastWrite.now < m.lastWrite.end and m.lastWrite.end <= m.turnEnd and
      m.lastWrite.pin == m.pin and m.lastWrite.peer == m.pin and m.lastWrite.dest == m.dest),
    m.possible == (m.writes > 0),
    // monotone stop and no write after release
    not(m.fault != "None") or m.writes == m.writesAtFault,
    not(m.stage == "Released") or (m.writes == m.writesAtRelease and not(m.fdOpen) and
      not(m.resolverLive) and not(m.tlsLive) and m.frees == 1 and m.closed),
    not(m.frees == 1) or m.stage == "Released",
    // descriptor and handle ownership
    not(m.fdOpen) or (m.connects == 1 and m.fdCloses == 0),
    not(m.fdCloses == 1) or not(m.fdOpen),
    not(m.closed) or (not(m.fdOpen) and not(m.tlsLive)),
    not(m.resolverLive) or m.stage == "Dialing",
    not(m.trustPending) or m.stage == "PeerVerified" or inert(m),
    // deadlines never exceed the turn end and the clock never regresses
    m.phaseEnd <= m.turnEnd, m.prev >= m.start,
    // the pin is the first record of a finite, wholly public snapshot
    not(m.pinSet) or (snap(m).length() > 0 and snap(m).nth(0) == m.pin and allPublic(snap(m)) and
      m.total >= 1 and m.total <= MAX_RECORDS and not(m.resErr)),
    not(m.stage == "Resolved" or m.stage == "Connected" or m.stage == "PeerVerified" or
      m.stage == "Secure") or (m.pinSet and m.targetOk)
  }

  // ------------------------------------------------------ deterministic runs

  action toDialing(te: int): bool = initWith(1, te).then(dial(1, "exact", 0, 0))
  action toResolved(te: int): bool = toDialing(te)
    .then(answers(4, [1], 1, true, false)).then(answers(6, [], 0, true, false)).then(seal(1))
  action toConnected(te: int): bool = toResolved(te).then(connect(true, 2))
  action toPeer(te: int): bool = toConnected(te).then(peer(1, 443, 3))
  action toSecure(te: int): bool = toPeer(te).then(tls("ok", 4))
  action toHead(te: int): bool = toSecure(te).then(handout(1, 443, 0, 5))

  run successTest = toHead(50)
    .expect(m.handed and m.phase == "Head" and m.phaseEnd == 50 and m.recheckOk)
    .then(send(100, 60, 6)).expect(res == "Partial" and m.writes == 1 and m.bytes == 60 and m.possible)
    .then(send(40, 40, 7)).expect(res == "Ok" and m.writes == 2 and m.lastWrite.end == 50)
    .then(recv("head", 200, 8)).expect(m.headSeen and m.rx == 200)
    .then(setDeadline(30, 9)).expect(m.phaseEnd == 30 and m.phase == "Body")
    .then(recv("payload", 10, 20)).expect(res == "Ok" and m.phaseEnd == 30)
    .then(setDeadline(45, 21)).expect(m.phaseEnd == 45)
    .then(recv("eof", 0, 22)).expect(res == "Eof" and m.eof and m.fault == "None")
    .then(closeConn).expect(m.fdCloses == 1 and not(m.fdOpen))
    .then(releaseNow)
    .expect(m.stage == "Released" and m.writes == 2 and m.possible and m.frees == 1 and
      m.fault == "None" and safe)

  run policy_row_mismatchTest = initWith(5, 50).then(dial(1, "exact", 0, 0))
    .expect(res == "Policy_Denied" and m.stage == "Terminal" and m.fault == "Policy" and
      m.dials == 1 and m.resolverStarts == 0 and not(m.resolverLive) and safe)
  run policy_userinfoTest = initWith(1, 50).then(dial(1, "userinfo", 0, 0))
    .expect(m.fault == "Policy" and m.resolverStarts == 0 and m.connects == 0)
    .then(dial(1, "exact", 0, 1)).expect(m.dials == 1 and m.resolverStarts == 0 and safe)
  run none_destinationTest = initWith(0, 50).then(dial(0, "exact", 0, 0))
    .expect(m.stage == "Terminal" and m.fault == "Policy" and m.dials == 0 and safe)

  run repeated_dialTest = toHead(50).then(dial(1, "exact", 0, 6))
    .expect(res == "Policy_Denied" and m.stage == "Terminal" and m.fault == "Policy" and
      m.dials == 1 and m.fdOpen and m.writes == 0)
    .then(send(1, 1, 7)).expect(res == "Error" and m.writes == 0 and not(m.possible))
    .then(closeConn).expect(m.fdCloses == 1 and safe)
  run dial_reentryTest = toDialing(50).then(dial(1, "exact", 0, 1))
    .expect(res == "Policy_Denied" and m.stage == "Dialing" and m.reentry and m.dials == 1)

  run mixed_answersTest = toDialing(50)
    .then(answers(4, [1, 4], 2, true, false)).then(answers(6, [], 0, true, false)).then(seal(1))
    .expect(res == "Resolution" and m.fault == "Resolution" and m.connects == 0 and
      not(m.pinSet) and not(m.resolverLive) and safe)
    .then(connect(true, 2)).expect(res == "Failed" and m.connects == 0 and not(m.fdOpen))
  run mixed_answers_reversedTest = toDialing(50)
    .then(answers(4, [4, 1], 2, true, false)).then(answers(6, [3], 1, true, false)).then(seal(1))
    .expect(m.fault == "Resolution" and m.connects == 0)
  run no_answersTest = toDialing(50)
    .then(answers(4, [], 0, true, false)).then(answers(6, [], 0, true, false)).then(seal(1))
    .expect(res == "Resolution" and m.total == 0 and m.connects == 0)
  run too_many_recordsTest = toDialing(50)
    .then(answers(4, [1], 65, true, false)).then(answers(6, [], 0, true, false)).then(seal(1))
    .expect(res == "Resolution" and m.total == 65 and m.connects == 0)
  run exactly_64_recordsTest = toDialing(50)
    .then(answers(4, [1], 64, true, false)).then(answers(6, [], 0, true, false)).then(seal(1))
    .expect(res == "Ok" and m.stage == "Resolved" and m.pin == 1 and m.total == 64 and safe)
  run resolver_errorTest = toDialing(50)
    .then(answers(4, [], 0, false, true)).then(answers(6, [3], 1, true, false)).then(seal(1))
    .expect(res == "Resolution" and m.resErr and m.connects == 0)
  run mixed_families_pin_firstTest = toDialing(50)
    .then(answers(6, [3], 1, true, false)).then(answers(4, [1, 2], 2, true, false)).then(seal(1))
    .expect(m.pin == 1 and m.stage == "Resolved" and m.pinSet and m.acc == [1, 2] and m.acc6 == [3] and safe)

  run incomplete_then_stallTest = toDialing(50)
    .then(answers(4, [1], 1, true, false)).then(seal(1))
    .expect(res == "Incomplete" and m.stage == "Dialing" and not(m.sealed))
    .then(tick(9)).expect(res == "Ok" and m.stage == "Dialing")
    .then(tick(10))
    .expect(res == "Timeout" and m.fault == "Timeout" and m.fired and m.resolverCancels == 1 and
      not(m.resolverLive) and m.connects == 0 and safe)
    .then(answers(6, [3], 1, true, false)).expect(res == "Ignored" and m.late == 1 and m.acc == [1])
  // One family failed and the other has no delivery. The early seal refuses at
  // once and the teardown cancels only the family without a delivery.
  run early_seal_family_failedTest = toDialing(50)
    .then(answers(4, [], 0, false, true))
    .expect(m.done4 and not(m.done6) and m.resErr and m.resolverLive)
    .then(seal(1))
    .expect(res == "Resolution" and m.fault == "Resolution" and m.sealed and m.stage == "Terminal" and
      m.resolverCancels == 1 and not(m.resolverLive) and not(m.done6) and not(m.pinSet) and
      m.connects == 0 and safe)
    .then(answers(6, [3], 1, true, false)).expect(res == "Ignored" and m.late == 1 and not(m.done6))
  // A stalled dial. Reentry during the dial is refused and sets the flag. No
  // connection call is made during the dial. After the timeout the session is
  // Terminal, so a write finds no connection and counts nothing.
  run stalled_dial_write_reentryTest = toDialing(50)
    .then(answers(4, [1], 1, true, false)).then(seal(1))
    .expect(res == "Incomplete" and m.stage == "Dialing" and not(m.sealed))
    .then(reenter("dial")).expect(res == "Policy_Denied" and m.reentry and m.stage == "Dialing")
    .then(reenter("release")).expect(res == "Refused" and m.stage == "Dialing" and m.frees == 0)
    .then(tick(10))
    .expect(res == "Timeout" and m.fault == "Timeout" and m.fired and m.resolverCancels == 1 and
      not(m.resolverLive) and safe)
    .then(send(1, 1, 11)).expect(res == "Error" and m.writes == 0 and not(m.possible))
    .then(reenter("dial")).expect(res == "Policy_Denied" and m.reentry and m.stage == "Terminal" and
      m.writes == 0 and safe)
  run late_callbacksTest = toResolved(50)
    .then(answers(4, [2], 1, true, false)).expect(res == "Ignored" and m.late == 1 and m.pin == 1)
    .then(lateCb("resolver")).expect(m.late == 2 and m.stage == "Resolved" and safe)

  run cancel_in_resolutionTest = toDialing(50).then(signalCancel).then(tick(1))
    .expect(res == "Cancelled" and m.fault == "Cancelled" and m.resolverCancels == 1 and
      not(m.resolverLive) and safe)
    .then(signalRevoke).then(tick(2)).expect(res == "Failed" and m.fault == "Cancelled")
  run revoke_before_phaseTest = toDialing(50).then(signalRevoke).then(tick(10))
    .expect(res == "Revoked" and m.fault == "Revoked" and not(m.fired) and safe)
  run turn_beats_revokeTest = initWith(1, 5).then(dial(1, "exact", 0, 0)).then(signalRevoke).then(tick(5))
    .expect(res == "Timeout" and m.fault == "Timeout" and m.fired)
  run cancel_beats_allTest = initWith(1, 5).then(dial(1, "exact", 0, 0))
    .then(signalRevoke).then(signalCancel).then(tick(5))
    .expect(res == "Cancelled" and m.fault == "Cancelled")
  run clock_regressionTest = initWith(1, 50).then(dial(1, "exact", 0, 5)).then(tick(4))
    .expect(res == "Clock" and m.fault == "Policy" and m.clockFault and not(m.fired) and safe)
  run dial_budget_equalityTest = initWith(1, 50).then(dial(1, "exact", 0, 10))
    .expect(res == "Timeout" and m.fault == "Timeout" and m.resolverStarts == 1 and
      not(m.resolverLive) and safe)
  run tighter_client_limitTest = initWith(1, 50).then(dial(1, "exact", 3, 0))
    .expect(m.phaseEnd == 3).then(tick(3)).expect(res == "Timeout" and m.fault == "Timeout")

  run connect_failureTest = toResolved(50).then(connect(false, 2))
    .expect(res == "Connect" and m.fault == "Connect" and m.connects == 1 and
      not(m.fdOpen) and m.fdCloses == 0 and safe)
  run peer_port_mismatchTest = toConnected(50).then(peer(1, 8443, 3))
    .expect(res == "Peer" and m.fault == "Peer" and m.fdCloses == 1 and not(m.peerOk) and safe)
    .then(tls("ok", 4)).expect(res == "Failed" and not(m.tlsDone))
  run peer_address_mismatchTest = toConnected(50).then(peer(2, 443, 3))
    .expect(m.fault == "Peer" and m.fdCloses == 1 and m.writes == 0)
  run tls_validationTest = toPeer(50).then(tls("validation", 4))
    .expect(res == "Tls_Validation" and m.fault == "Tls_Validation" and m.fdCloses == 1 and
      not(m.tlsDone) and safe)
  run tls_protocolTest = toPeer(50).then(tls("protocol", 4))
    .expect(m.fault == "Tls_Protocol" and m.fdCloses == 1)
  run stalled_trustTest = toPeer(50).then(tls("stall", 4))
    .expect(res == "Pending" and m.trustPending and m.stage == "PeerVerified" and m.tlsLive)
    .then(tick(9)).expect(res == "Ok" and m.trustPending)
    .then(tick(10))
    .expect(res == "Timeout" and m.fault == "Timeout" and m.fdCloses == 1 and
      not(m.tlsLive) and m.writes == 0 and safe)
    .then(send(1, 1, 11)).expect(res == "Error" and m.writes == 0 and not(m.possible))
  run stalled_trust_cancelTest = toPeer(50).then(tls("stall", 4)).then(signalCancel).then(tick(5))
    .expect(res == "Cancelled" and m.fdCloses == 1 and not(m.tlsLive) and m.writes == 0)
  run rebind_before_handoutTest = toSecure(50).then(handout(2, 443, 0, 5))
    .expect(res == "Policy_Denied" and m.fault == "Policy" and not(m.handed) and
      m.fdCloses == 1 and m.writes == 0 and safe)

  run head_timeout_and_trickleTest = toSecure(100).then(handout(1, 443, 0, 5))
    .expect(m.phaseEnd == 60)
    .then(recv("metadata", 1, 30)).then(recv("metadata", 1, 59))
    .expect(res == "Ok" and m.phaseEnd == 60 and not(m.headSeen))
    .then(recv("metadata", 1, 60))
    .expect(res == "Timeout" and m.fault == "Timeout" and m.fired and m.writes == 0 and safe)
  run turn_cap_on_headTest = toSecure(20).then(handout(1, 443, 0, 5))
    .expect(m.phaseEnd == 20).then(send(1, 1, 20))
    .expect(res == "Timeout" and m.writes == 0 and not(m.possible))
  run op_timeout_equalityTest = toSecure(100).then(handout(1, 443, 0, 5))
    .then(setTimeout(5, 10)).expect(res == "True" and m.opEnd == 15)
    .then(send(10, 10, 14)).expect(res == "Ok" and m.lastWrite.end == 15 and m.opEnd == 0)
    .then(setTimeout(1, 15)).then(send(1, 1, 16))
    .expect(res == "Timeout" and m.writes == 1 and m.fault == "Timeout" and m.possible and safe)
  run set_timeout_nonpositiveTest = toSecure(100).then(handout(1, 443, 0, 5))
    .then(setTimeout(0, 6)).expect(res == "False" and m.opEnd == 0)
  run partial_then_revokeTest = toSecure(100).then(handout(1, 443, 0, 5))
    .then(send(10, 3, 6)).expect(res == "Partial" and m.writes == 1 and m.bytes == 3)
    .then(signalRevoke).then(send(7, 7, 7))
    .expect(res == "Revoked" and m.fault == "Revoked" and m.writes == 1 and m.bytes == 3 and
      m.possible and safe)
    .then(closeConn).then(releaseNow).expect(m.possible and m.writes == 1 and m.frees == 1 and safe)
  run decoded_progressTest = toSecure(100).then(handout(1, 443, 0, 5))
    .then(recv("head", 10, 6)).then(setDeadline(500, 7))
    .expect(m.phaseEnd == 67)
    .then(recv("payload", 5, 40)).then(setDeadline(500, 40))
    .expect(m.phaseEnd == 100 and m.phase == "Body")
  run truncated_not_eofTest = toHead(50).then(recv("truncated", 0, 6))
    .expect(res == "Error" and m.ioFailed and not(m.eof) and m.fault == "Policy" and
      m.stage == "Terminal" and safe)
  run write_after_closeTest = toHead(50).then(closeConn).then(send(1, 1, 6))
    .expect(res == "Error" and m.writes == 0 and m.fdCloses == 1 and safe)

  run idempotent_teardownTest = toHead(50).then(closeConn).then(closeConn)
    .expect(m.fdCloses == 1 and res == "Ok")
    .then(releaseNow).then(releaseNow)
    .expect(res == "Noop" and m.frees == 1 and m.fdCloses == 1 and m.stage == "Released" and safe)
    .then(lateCb("tls")).expect(res == "Ignored" and m.late == 1 and m.frees == 1)
    .then(send(1, 1, 7)).expect(res == "Error" and m.writes == 0)
  run reentryTest = toHead(50).then(reenter("release"))
    .expect(res == "Refused" and m.reentry and m.stage == "Secure" and m.frees == 0)
    .then(reenter("conn")).expect(m.fault == "Policy" and m.stage == "Terminal" and m.writes == 0)
    .then(closeConn).then(releaseNow).expect(m.frees == 1 and m.fdCloses == 1 and safe)
  // Directed checks of the clientClose guard, run by the gate and not replayed.
  // With the guard the first of the two runs stops at its first step. A private
  // copy without it must reach the end: a closed session with an open descriptor.
  run close_before_handout_guard = initWith(1, 50).then(clientClose).then(dial(1, "exact", 0, 0))
    .then(answers(4, [1], 1, true, false)).then(answers(6, [], 0, true, false)).then(seal(1))
    .then(connect(true, 2)).expect(m.closed and m.fdOpen and not(safe))
  run close_after_handout_guard = toHead(50).then(clientClose)
    .expect(res == "Ok" and m.closed and not(m.fdOpen) and safe)

  run release_unusedTest = initWith(2, 50).then(releaseNow)
    .expect(m.stage == "Released" and m.frees == 1 and m.dials == 0 and not(m.possible) and safe)
  run release_mid_dial_refusedTest = toResolved(50).then(releaseNow)
    .expect(res == "Refused" and m.stage == "Resolved" and m.frees == 0)
}
