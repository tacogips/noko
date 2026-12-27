// Independent bounded controller model. A session number abstracts one mutual
// handshake. The digest integers name entire canonical inputs. Sending is an
// effect of a committed decision, and delivery is a separate input action.
module lease {
  type Tuple = { peer: int, instance: int, epoch: int, gen: int, deadline: int, digest: int }
  type Peer = { instance: int, session: int, contact: int }
  type Input = {
    op: str, peer: int, instance: int, session: int, epoch: int, policy: int,
    now: int, tuple: Tuple, challenge: int, digest: int
  }
  type State = {
    epoch: int, now: int, peers: List[Peer], held: bool, veto: bool,
    tuple: Tuple, challenge: int, phase: str, charges: int, publications: int,
    result: int, authorizations: List[bool]
  }
  type Decision = { state: State, decision: str, effect: str }

  pure val emptyTuple: Tuple = { peer: 0, instance: 0, epoch: 0, gen: 0, deadline: 0, digest: 0 }
  pure val emptyPeer: Peer = { instance: 0, session: 0, contact: 0 }
  pure val initial: State = {
    epoch: 1, now: 0, peers: [emptyPeer, emptyPeer], held: false, veto: false,
    tuple: emptyTuple, challenge: 0, phase: "Queued", charges: 0, publications: 0,
    result: 0, authorizations: [false, false]
  }
  pure val zero: Input = {
    op: "init", peer: 0, instance: 0, session: 0, epoch: 1, policy: 7,
    now: 0, tuple: emptyTuple, challenge: 0, digest: 0
  }

  var st: State
  var inp: Input
  var decision: str
  var effect: str

  pure def reply(s: State, d: str, e: str): Decision = { state: s, decision: d, effect: e }
  pure def answer(s: State, d: str): Decision = reply(s, d, "None")
  pure def active(s: State): bool = Set("Reserved", "Ready", "Charged").contains(s.phase)
  pure def connected(p: Peer, now: int): bool = p.session != 0 and now >= p.contact and now - p.contact < 1000
  pure def withoutSession(p: Peer): Peer = { ...p, session: 0 }
  pure def expire(p: Peer, now: int): Peer = if (connected(p, now)) p else withoutSession(p)


  pure def tryReserve(s: State, e: Input): Decision =
    if (s.veto) answer(s, "Refused_Cancelled")
    else if (s.held or s.phase != "Queued" or not(connected(s.peers[e.peer], e.now))) answer(s, "Refused_State")
    else if (e.digest == 0 or (s.tuple.gen != 0 and e.digest != s.tuple.digest)) answer(s, "Conflict")
    else if (s.tuple.gen >= 2 or s.charges >= 2) answer(s, "Refused_Limit")
    else reply({ ...s, held: true, phase: "Reserved", tuple: {
      peer: e.peer, instance: s.peers[e.peer].instance, epoch: s.epoch,
      gen: s.tuple.gen + 1, deadline: e.now + 5000, digest: e.digest
    } }, "Reserved", "Assign")

  pure def stop(s: State): Decision = {
    val n = { ...s, held: false, challenge: 0 }
    if (s.phase == "Done") answer(n, "Stop_Freed")
    else if (s.veto) answer({ ...n, phase: "Cancelled" }, "Cancelled_Job")
    else if (s.tuple.gen < 2) answer({ ...n, phase: "Queued" }, "Retry_Queued")
    else answer({ ...n, phase: "Exhausted" }, "Exhausted_Job")
  }

  pure def publication(s: State, e: Input): Decision =
    if (s.phase == "Done")
      if (s.result == e.digest) reply(s, "Duplicate", "Ack") else answer(s, "Conflict")
    else if (s.phase == "Charged")
      reply({ ...s, phase: "Done", publications: 1, result: e.digest }, "Published", "Ack")
    else answer(s, "Refused_State")

  pure def current(s: State, e: Input): Decision =
    if (s.tuple.gen == 0 or e.peer != s.tuple.peer or e.tuple != s.tuple) answer(s, "Fenced")
    else if (e.op == "challenge") {
      if (s.held and Set("Lost", "Done").contains(s.phase) and e.challenge != 0)
        reply({ ...s, challenge: e.challenge }, "Accepted", "Stop")
      else answer(s, "Invalid")
    }
    else if (e.op == "stopped")
      if (s.held and s.challenge != 0 and e.challenge == s.challenge) stop(s) else answer(s, "Fenced")
    else if (e.op == "result" and s.phase == "Done") publication(s, e)
    else if (not(s.held) or s.tuple.epoch != s.epoch) answer(s, "Fenced")
    else if (s.veto) answer(s, "Refused_Cancelled")
    else if (e.now >= s.tuple.deadline) answer(s, "Refused_Late")
    else if (e.op == "ready") {
      if (s.phase == "Reserved") answer({ ...s, phase: "Ready" }, "Accepted")
      else if (Set("Ready", "Charged", "Done").contains(s.phase)) answer(s, "Duplicate")
      else answer(s, "Refused_State")
    }
    else if (e.op == "authorize") {
      if (s.phase == "Ready") reply({ ...s, phase: "Charged", charges: s.charges + 1,
        authorizations: s.authorizations.replaceAt(s.tuple.gen - 1, true) }, "Authorized", "Go")
      else if (Set("Charged", "Done").contains(s.phase)) answer(s, "Duplicate")
      else answer(s, "Refused_State")
    }
    else if (e.op == "result") publication(s, e)
    else answer(s, "Invalid")

  pure def peerTransition(s: State, e: Input): Decision = {
    val p = s.peers[e.peer]
    if (e.epoch != s.epoch or e.policy != 7 or e.instance == 0 or e.session == 0 or
        (p.instance != 0 and p.instance != e.instance)) answer(s, "Fenced")
    else if (e.op == "join") {
      if (connected(p, e.now) and p.session != e.session) answer(s, "Conflict")
      else answer({ ...s, peers: s.peers.replaceAt(e.peer, { instance: e.instance, session: e.session, contact: e.now }),
        challenge: if (p.session != e.session and s.held and e.peer == s.tuple.peer) 0 else s.challenge }, "Accepted")
    }
    else if (p.session != e.session) answer(s, "Fenced")
    else if (e.op == "disconnect") answer({ ...s, peers: s.peers.replaceAt(e.peer, withoutSession(p)),
      challenge: if (s.tuple.peer == e.peer) 0 else s.challenge }, "Accepted")
    else if (not(connected(p, e.now))) answer(s, "Fenced")
    else if (e.op == "contact")
      answer({ ...s, peers: s.peers.replaceAt(e.peer, { ...p, contact: e.now }) }, "Accepted")
    else current(s, e)
  }

  pure def transition(s: State, e: Input): Decision = {
    val n = { ...s, now: e.now }
    if (e.now < s.now) answer(s, "Invalid")
    else if (e.op == "reserve") tryReserve(n, e)
    else if (e.op == "tick") {
      val t = { ...n, peers: [expire(s.peers[0], e.now), expire(s.peers[1], e.now)],
        challenge: if (connected(s.peers[s.tuple.peer], e.now)) s.challenge else 0 }
      if (active(s) and (s.veto or e.now >= s.tuple.deadline))
        reply({ ...t, phase: "Lost" }, "Marked_Lost", "Stop")
      else answer(t, "Idle")
    }
    else if (e.op == "takeover") {
      if (e.epoch <= s.epoch) answer(n, "Invalid")
      else reply({ ...n, epoch: e.epoch, peers: [withoutSession(s.peers[0]), withoutSession(s.peers[1])], challenge: 0,
        phase: if (active(s)) "Lost" else s.phase }, "Epoch_Advanced", if (s.held) "Stop" else "None")
    }
    else if (e.op == "cancel") {
      if (s.tuple.gen != 0 and e.peer != s.tuple.peer) answer(n, "Fenced")
      else reply({ ...n, veto: true, phase: if (s.phase == "Queued") "Cancelled" else s.phase },
        if (s.veto) "Cancel_Repeat" else "Cancel_Recorded", if (s.held) "Stop" else "None")
    }
    else if (e.op == "lose") {
      if (not(s.held) or e.tuple != s.tuple) answer(n, "Fenced")
      else if (active(s)) reply({ ...n, phase: "Lost" }, "Marked_Lost", "Stop")
      else answer(n, "Refused_State")
    }
    else peerTransition(n, e)
  }

  val safe = and {
    st.charges == (if (st.authorizations[0]) 1 else 0) + (if (st.authorizations[1]) 1 else 0),
    st.charges <= st.tuple.gen, st.tuple.gen <= 2,
    st.publications == (if (st.phase == "Done") 1 else 0),
    not(active(st) or st.phase == "Lost") or st.held,
    not(st.held) or st.tuple.gen > 0,
    not(st.veto) or st.phase != "Queued",
    st.challenge == 0 or (st.held and Set("Lost", "Done").contains(st.phase)),
    effect != "Go" or decision == "Authorized",
    effect != "Ack" or Set("Published", "Duplicate").contains(decision)
  }

  action init = all { st' = initial, inp' = zero, decision' = "Opened", effect' = "None" }

  action call(e: Input): bool = {
    val r = transition(st, e)
    all { st' = r.state, inp' = e, decision' = r.decision, effect' = r.effect }
  }

  pure def event(o: str, p: int, e: int, now: int, t: Tuple, k: int, d: int): Input = {
    op: o, peer: p, instance: 11 + p, session: 20 + e * 2 + p, epoch: e, policy: 7,
    now: now, tuple: t, challenge: k, digest: d
  }
  pure val a: Tuple = { peer: 0, instance: 11, epoch: 1, gen: 1, deadline: 5000, digest: 9 }
  pure val b: Tuple = { ...a, peer: 1, instance: 12, epoch: 2, gen: 2, deadline: 10000 }

  action invoke(op: str, peer: int, epoch: int, now: int, t: Tuple, challenge: int, digest: int): bool =
    call(event(op, peer, epoch, now, t, challenge, digest))

  action joinA = invoke("join", 0, 1, 0, emptyTuple, 0, 0)
  action joinB = invoke("join", 1, 1, 0, emptyTuple, 0, 0)
  action reserveA = invoke("reserve", 0, 1, 0, emptyTuple, 0, 9)
  action readyA = invoke("ready", 0, 1, 0, a, 0, 0)
  action goA = invoke("authorize", 0, 1, 0, a, 0, 0)
  action resultA = invoke("result", 0, 1, 0, a, 0, 51)
  action disconnectA = invoke("disconnect", 0, 1, 0, a, 0, 0)
  action tickEnd = invoke("tick", 0, 1, 5000, a, 0, 0)
  action take = invoke("takeover", 0, 2, 5000, a, 0, 0)
  action challengeA = invoke("challenge", 0, 2, 5000, a, 31, 0)
  action stopA = invoke("stopped", 0, 2, 5000, a, 31, 0)

  run offerAndOriginTest = init.then(joinA).then(joinB).then(reserveA)
    .then(invoke("ready", 1, 1, 0, a, 0, 0)).expect(decision == "Fenced")
    .then(invoke("ready", 0, 1, 0, { ...a, digest: 10 }, 0, 0)).expect(decision == "Fenced")
    .then(call({ ...event("ready", 0, 1, 0, a, 0, 0), policy: 6 })).expect(decision == "Fenced")
    .then(readyA).expect(decision == "Accepted" and effect == "None")
    .then(resultA).expect(decision == "Refused_State")
    .then(goA).then(goA).expect(st.charges == 1 and decision == "Duplicate")
    .then(resultA).then(resultA).expect(st.publications == 1 and effect == "Ack")
    .then(invoke("result", 0, 1, 0, a, 0, 52)).expect(decision == "Conflict")

  run expiryTakeoverRetryTest = init.then(joinA).then(reserveA).then(readyA).then(goA)
    .then(disconnectA).expect(st.held)
    .then(tickEnd).then(take)
    .then(invoke("join", 0, 1, 5000, a, 0, 0)).expect(decision == "Fenced")
    .then(invoke("join", 0, 2, 5000, a, 0, 0))
    .then(invoke("join", 1, 2, 5000, a, 0, 0))
    .then(invoke("reserve", 1, 2, 5000, a, 0, 9)).expect(decision == "Refused_State")
    .then(invoke("result", 0, 2, 5000, a, 0, 51)).expect(decision == "Fenced")
    .then(challengeA)
    .then(invoke("stopped", 1, 2, 5000, a, 31, 0)).expect(decision == "Fenced")
    .then(invoke("stopped", 0, 2, 5000, a, 32, 0)).expect(decision == "Fenced")
    .then(stopA).expect(st.charges == 1 and not(st.held))
    .then(invoke("reserve", 1, 2, 5000, a, 0, 9))
    .then(invoke("ready", 1, 2, 5000, b, 0, 0))
    .then(invoke("authorize", 1, 2, 5000, b, 0, 0))
    .then(invoke("result", 1, 2, 5000, b, 0, 52))
    .expect(st.publications == 1 and st.charges == 2 and safe)

  action contactAt(t: int): bool = invoke("contact", 0, 1, t, a, 0, 0)
  run equalityTest = init.then(joinA).then(reserveA).then(readyA)
    .then(contactAt(500)).then(contactAt(1000)).then(contactAt(1500)).then(contactAt(2000))
    .then(contactAt(2500)).then(contactAt(3000)).then(contactAt(3500)).then(contactAt(4000))
    .then(contactAt(4500)).then(contactAt(5000))
    .then(invoke("authorize", 0, 1, 5000, a, 0, 0)).expect(decision == "Refused_Late" and st.charges == 0)

  run cancellationTest = init.then(joinA).then(reserveA).then(readyA)
    .then(invoke("cancel", 0, 1, 0, a, 0, 0))
    .then(goA).expect(decision == "Refused_Cancelled" and st.charges == 0)
    .then(invoke("tick", 0, 1, 0, a, 0, 0))
    .then(invoke("challenge", 0, 1, 0, a, 1, 0))
    .then(invoke("stopped", 0, 1, 0, a, 1, 0)).expect(st.phase == "Cancelled" and not(st.held))

  action step = {
    nondet op = Set("join", "contact", "disconnect", "reserve", "ready", "authorize",
      "result", "challenge", "stopped", "tick", "takeover", "lose", "cancel").oneOf()
    nondet peer = Set(0, 1).oneOf()
    nondet skew = Set(0, 1).oneOf()
    nondet offset = Set(0, 250, 1000, 5000).oneOf()
    nondet challenge = Set(0, 1, 2).oneOf()
    nondet digest = Set(9, 10).oneOf()
    nondet tuple = Set(st.tuple, a, b, emptyTuple).oneOf()
    invoke(op, peer, st.epoch + skew, st.now + offset, tuple, challenge, digest)
  }
}
