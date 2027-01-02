// Quint model of odin/servingadmission, the generation-aware admission state
// machine of `noko workflow serve --generation`
// (docs/migration/noko-service-generation.md, "Acceptance after approval").
//
// Every action records its name and all of its inputs in the post state, then
// the full admission state and the effect of the decision: whether it was
// accepted, the control outcome, and the fields of the ACK. A refused action
// leaves every protected variable unchanged. `now` is a monotonic tick in
// nanoseconds. The model keeps it non-decreasing through `clock`.
//
// `safe` is written from the design text over the recorded variables and does
// not call the transition functions. odin/servingadmission/replay applies each
// recorded step to the public production procedures and compares every field.
module servingadmission {
  type St = {
    generation: int, retired: bool, leaseLive: bool, leaseOwner: int, leaseDeadline: int,
    queued: int, running: int, ticket: int, readGranted: bool
  }
  type Eff = {
    accepted: bool, outcome: str, ackState: str, ackRequest: int, ackRunning: int, ackQueued: int
  }
  type Res = { s: St, e: Eff }

  var op: str
  var inG: int
  var inR: int
  var inK: int
  var inSecs: int
  var inHas: bool
  var inNow: int
  var accepted: bool
  var outcome: str
  var ackState: str
  var ackRequest: int
  var ackRunning: int
  var ackQueued: int
  var generation: int
  var retired: bool
  var leaseLive: bool
  var leaseOwner: int
  var leaseDeadline: int
  var queued: int
  var running: int
  var ticket: int
  var readGranted: bool
  var clock: int

  pure val NS = 1000000000

  pure def res(s: St, e: Eff): Res = { s: s, e: e }

  pure val noEff: Eff = { accepted: false, outcome: "none", ackState: "none", ackRequest: 0, ackRunning: 0, ackQueued: 0 }
  pure val okEff: Eff = { accepted: true, outcome: "none", ackState: "none", ackRequest: 0, ackRunning: 0, ackQueued: 0 }
  pure val staleEff: Eff = { accepted: false, outcome: "stale", ackState: "none", ackRequest: 0, ackRunning: 0, ackQueued: 0 }
  pure val ignoredEff: Eff = { accepted: false, outcome: "ignored", ackState: "none", ackRequest: 0, ackRunning: 0, ackQueued: 0 }
  pure val retiredEff: Eff = { accepted: true, outcome: "retired", ackState: "none", ackRequest: 0, ackRunning: 0, ackQueued: 0 }

  pure def ackEff(s: St, name: str, r: int): Eff =
    { accepted: true, outcome: "ack", ackState: name, ackRequest: r, ackRunning: s.running, ackQueued: s.queued }

  pure def clampSecs(x: int): int = if (x < 1) 1 else if (x > 600) 600 else x

  // A lease at or past its deadline is gone. Only a live generation expires.
  pure def expire(s: St, now: int): St =
    if (not(s.retired) and s.leaseLive and now >= s.leaseDeadline)
      { ...s, leaseLive: false, leaseOwner: 0, leaseDeadline: 0 }
    else s

  pure def retireSt(s: St): St =
    { ...s, retired: true, leaseLive: false, leaseOwner: 0, leaseDeadline: 0, queued: 0,
      ticket: if (s.running == 0) 0 else s.ticket }

  pure def closeSt(x: St, r: int, seconds: int, now: int): St =
    { ...x, leaseLive: true, leaseOwner: r, leaseDeadline: now + seconds * NS }

  pure def openSt(x: St): St =
    { ...x, leaseLive: false, leaseOwner: 0, leaseDeadline: 0 }

  // The control after expiry has run on a current, live generation.
  pure def controlLive(x: St, kind: str, r: int, secs: int, has: bool, now: int): Res =
    if (kind == "close")
      res(closeSt(x, r, if (has) clampSecs(secs) else 120, now),
          ackEff(closeSt(x, r, if (has) clampSecs(secs) else 120, now), "CLOSED", r))
    else if (kind == "confirm")
      res(x, ackEff(x, if (x.leaseLive and x.leaseOwner == r) "CLOSED" else "EXPIRED", r))
    else if (kind == "open")
      res(openSt(x), ackEff(openSt(x), "OPEN", r))
    else res(retireSt(x), retiredEff)

  pure def control(s: St, kind: str, g: int, r: int, secs: int, has: bool, now: int): Res =
    if (s.retired) res(s, ignoredEff)
    else if (g != s.generation) res(s, staleEff)
    else controlLive(expire(s, now), kind, r, secs, has, now)

  pure def queueOp(s: St, g: int, k: int, now: int): Res =
    if (s.retired or g != s.generation or k == 0 or s.queued != 0 or s.running != 0) res(s, noEff)
    else res({ ...expire(s, now), queued: 1, ticket: k, readGranted: false }, okEff)

  pure def startOp(s: St, g: int, k: int, now: int): Res =
    if (s.retired or g != s.generation or s.queued != 1 or s.ticket != k) res(s, noEff)
    else if (expire(s, now).leaseLive) res(expire(s, now), noEff)
    else res({ ...expire(s, now), queued: 0, running: 1, readGranted: false }, okEff)

  pure def readOp(s: St, g: int, k: int): Res =
    if (s.retired or g != s.generation or s.running != 1 or s.ticket != k or s.readGranted) res(s, noEff)
    else res({ ...s, readGranted: true }, okEff)

  pure def finishOp(s: St, g: int, k: int): Res =
    if (g != s.generation or s.queued + s.running != 1 or s.ticket != k) res(s, noEff)
    else res({ ...s, queued: 0, running: 0, ticket: 0, readGranted: false }, okEff)

  // Control loss: the host revokes the generation without any ACK.
  pure def eofOp(s: St): Res = res(retireSt(s), okEff)

  val cur: St = {
    generation: generation, retired: retired, leaseLive: leaseLive, leaseOwner: leaseOwner,
    leaseDeadline: leaseDeadline, queued: queued, running: running, ticket: ticket, readGranted: readGranted
  }

  action commit(o: str, g: int, r: int, k: int, secs: int, has: bool, now: int, x: Res): bool = all {
    now >= clock,
    op' = o, inG' = g, inR' = r, inK' = k, inSecs' = secs, inHas' = has, inNow' = now,
    accepted' = x.e.accepted, outcome' = x.e.outcome, ackState' = x.e.ackState,
    ackRequest' = x.e.ackRequest, ackRunning' = x.e.ackRunning, ackQueued' = x.e.ackQueued,
    generation' = x.s.generation, retired' = x.s.retired, leaseLive' = x.s.leaseLive,
    leaseOwner' = x.s.leaseOwner, leaseDeadline' = x.s.leaseDeadline, queued' = x.s.queued,
    running' = x.s.running, ticket' = x.s.ticket, readGranted' = x.s.readGranted,
    clock' = now,
  }

  action initWith(g: int): bool = all {
    op' = "init", inG' = g, inR' = 0, inK' = 0, inSecs' = 0, inHas' = false, inNow' = 0,
    accepted' = true, outcome' = "none", ackState' = "none", ackRequest' = 0, ackRunning' = 0, ackQueued' = 0,
    generation' = g, retired' = false, leaseLive' = false, leaseOwner' = 0, leaseDeadline' = 0,
    queued' = 0, running' = 0, ticket' = 0, readGranted' = false, clock' = 0,
  }

  action doClose(g: int, r: int, secs: int, has: bool, now: int): bool =
    commit("close", g, r, 0, secs, has, now, control(cur, "close", g, r, secs, has, now))
  action doConfirm(g: int, r: int, now: int): bool =
    commit("confirm", g, r, 0, 0, false, now, control(cur, "confirm", g, r, 0, false, now))
  action doOpen(g: int, r: int, now: int): bool =
    commit("open", g, r, 0, 0, false, now, control(cur, "open", g, r, 0, false, now))
  action doRetire(g: int, now: int): bool =
    commit("retire", g, 0, 0, 0, false, now, control(cur, "retire", g, 0, 0, false, now))
  action doQueue(g: int, k: int, now: int): bool =
    commit("queue", g, 0, k, 0, false, now, queueOp(cur, g, k, now))
  action doStart(g: int, k: int, now: int): bool =
    commit("start", g, 0, k, 0, false, now, startOp(cur, g, k, now))
  action doRead(g: int, k: int, now: int): bool =
    commit("read", g, 0, k, 0, false, now, readOp(cur, g, k))
  action doFinish(g: int, k: int, now: int): bool =
    commit("finish", g, 0, k, 0, false, now, finishOp(cur, g, k))
  action doEof(now: int): bool =
    commit("eof", 0, 0, 0, 0, false, now, eofOp(cur))

  pure val GENS = Set(1, 2)
  pure val RS = Set(1, 2)
  pure val KS = Set(1, 2, 3)
  pure val SECS = Set(-1, 0, 1, 2, 700)
  pure val DTS = Set(0, 1, 999999999, 1000000000, 119999999999, 120000000000)

  action init: bool = {
    nondet g = GENS.oneOf()
    initWith(g)
  }

  action step: bool = {
    nondet g = GENS.oneOf()
    nondet r = RS.oneOf()
    nondet k = KS.oneOf()
    nondet secs = SECS.oneOf()
    nondet has = Set(true, false).oneOf()
    nondet dt = DTS.oneOf()
    val now = clock + dt
    any {
      doClose(g, r, secs, has, now),
      doConfirm(g, r, now),
      doOpen(g, r, now),
      doRetire(g, now),
      doQueue(g, k, now),
      doStart(g, k, now),
      doRead(g, k, now),
      doFinish(g, k, now),
      doEof(now),
    }
  }

  // Written from the design text over the recorded variables.
  val safe: bool = all {
    queued >= 0,
    running >= 0,
    queued + running <= 1,
    readGranted implies (running == 1),
    retired implies (queued == 0),
    leaseLive implies (not(retired) and leaseOwner != 0),
    not(leaseLive) implies (leaseOwner == 0 and leaseDeadline == 0),
    (queued + running == 1) == (ticket != 0),
    (outcome == "ack") implies (ackRunning == running and ackQueued == queued and not(retired)),
    (outcome == "retired") implies retired,
    ((outcome == "stale") or (outcome == "ignored")) implies not(accepted),
    ((op == "start") and accepted) implies (running == 1 and not(leaseLive)),
    ((op == "read") and accepted) implies (readGranted and running == 1),
  }

  // Deterministic witnesses. Every run records the full input of every step.
  run cold_start_run = initWith(1)
    .then(doQueue(1, 1, 0)).then(doStart(1, 1, 0)).then(doRead(1, 1, 0)).then(doFinish(1, 1, 0))
    .expect(accepted and queued == 0 and running == 0 and ticket == 0 and not(readGranted) and not(retired))

  run close_confirm_open_run = initWith(1)
    .then(doClose(1, 5, 0, false, 100))
    .expect(outcome == "ack" and ackState == "CLOSED" and ackRequest == 5 and leaseDeadline == 100 + 120 * NS)
    .then(doConfirm(1, 5, 101)).expect(ackState == "CLOSED")
    .then(doConfirm(1, 6, 102)).expect(ackState == "EXPIRED" and leaseLive and leaseOwner == 5)
    .then(doOpen(1, 8, 103)).expect(ackState == "OPEN" and not(leaseLive))
    .then(doConfirm(1, 5, 104)).expect(ackState == "EXPIRED")

  run lease_replacement_run = initWith(1)
    .then(doClose(1, 5, 0, false, 0)).then(doClose(1, 6, 0, false, 10))
    .expect(leaseOwner == 6)
    .then(doConfirm(1, 5, 11)).expect(ackState == "EXPIRED" and leaseOwner == 6)
    .then(doConfirm(1, 6, 12)).expect(ackState == "CLOSED")

  run stale_generation_run = initWith(1)
    .then(doClose(2, 5, 0, false, 0)).expect(outcome == "stale" and not(leaseLive))
    .then(doOpen(2, 5, 1)).expect(outcome == "stale")
    .then(doRetire(2, 2)).expect(outcome == "stale" and not(retired))
    .then(doQueue(2, 1, 3)).expect(not(accepted) and queued == 0)
    .then(doQueue(1, 1, 4)).expect(accepted and queued == 1)

  run lease_expiry_edge_run = initWith(1)
    .then(doClose(1, 5, 1, true, 0)).expect(leaseDeadline == NS)
    .then(doQueue(1, 1, 1)).expect(accepted and leaseLive)
    .then(doStart(1, 1, 999999999)).expect(not(accepted) and leaseLive and queued == 1)
    .then(doConfirm(1, 5, 999999999)).expect(ackState == "CLOSED")
    .then(doStart(1, 1, 1000000000)).expect(accepted and not(leaseLive) and running == 1)

  run late_confirm_after_expiry_run = initWith(1)
    .then(doClose(1, 5, 1, true, 0))
    .then(doConfirm(1, 5, 1000000000)).expect(ackState == "EXPIRED" and not(leaseLive))

  run close_blocks_start_run = initWith(1)
    .then(doQueue(1, 1, 0))
    .then(doClose(1, 5, 0, false, 1)).expect(ackQueued == 1 and ackRunning == 0)
    .then(doStart(1, 1, 2)).expect(not(accepted) and queued == 1)
    .then(doOpen(1, 5, 3))
    .then(doStart(1, 1, 4)).expect(accepted and running == 1)
    .then(doClose(1, 7, 0, false, 5)).expect(ackRunning == 1 and ackQueued == 0)
    .then(doRead(1, 1, 6)).expect(accepted and readGranted)
    .then(doRead(1, 1, 7)).expect(not(accepted) and readGranted)
    .then(doFinish(1, 1, 8)).expect(accepted and running == 0 and not(readGranted) and leaseLive)

  run retire_between_queue_and_start_run = initWith(1)
    .then(doQueue(1, 1, 0))
    .then(doRetire(1, 1)).expect(outcome == "retired" and retired and queued == 0 and not(leaseLive))
    .then(doStart(1, 1, 2)).expect(not(accepted))
    .then(doClose(1, 5, 0, false, 3)).expect(outcome == "ignored")
    .then(doQueue(1, 2, 4)).expect(not(accepted))
    .then(doFinish(1, 1, 5)).expect(not(accepted) and running == 0)

  run retire_during_run_run = initWith(1)
    .then(doQueue(1, 1, 0)).then(doStart(1, 1, 1))
    .then(doRetire(1, 2)).expect(retired and running == 1 and ticket == 1)
    .then(doRead(1, 1, 3)).expect(not(accepted) and not(readGranted))
    .then(doOpen(1, 1, 4)).expect(outcome == "ignored")
    .then(doFinish(1, 1, 5)).expect(accepted and running == 0 and ticket == 0 and retired)
    .then(doQueue(1, 2, 6)).expect(not(accepted))

  run eof_run = initWith(1)
    .then(doClose(1, 5, 0, false, 0))
    .then(doQueue(1, 1, 1)).then(doEof(2))
    .expect(retired and queued == 0 and not(leaseLive) and outcome == "none" and accepted)
    .then(doStart(1, 1, 3)).expect(not(accepted))
    .then(doConfirm(1, 5, 4)).expect(outcome == "ignored")

  run eof_while_running_run = initWith(1)
    .then(doQueue(1, 1, 0)).then(doStart(1, 1, 1)).then(doEof(2))
    .then(doRead(1, 1, 3)).expect(not(accepted))
    .then(doFinish(1, 1, 4)).expect(accepted and running == 0 and retired)

  run duplicate_and_wrong_ticket_run = initWith(1)
    .then(doQueue(1, 1, 0))
    .then(doQueue(1, 2, 1)).expect(not(accepted) and ticket == 1)
    .then(doStart(1, 2, 2)).expect(not(accepted) and queued == 1)
    .then(doStart(1, 1, 3)).expect(accepted)
    .then(doStart(1, 1, 4)).expect(not(accepted) and running == 1)
    .then(doFinish(1, 2, 5)).expect(not(accepted) and running == 1)
    .then(doFinish(1, 1, 6)).expect(accepted and running == 0)
    .then(doFinish(1, 1, 7)).expect(not(accepted))
    .then(doQueue(1, 0, 8)).expect(not(accepted))
    .then(doQueue(1, 3, 9)).expect(accepted and ticket == 3)
    .then(doFinish(1, 1, 10)).expect(not(accepted) and queued == 1 and ticket == 3)

  run wrong_generation_slot_run = initWith(2)
    .then(doQueue(1, 1, 0)).expect(not(accepted))
    .then(doQueue(2, 1, 1)).then(doStart(1, 1, 2)).expect(not(accepted))
    .then(doStart(2, 1, 3)).then(doRead(1, 1, 4)).expect(not(accepted))
    .then(doFinish(1, 1, 5)).expect(not(accepted) and running == 1)
    .then(doFinish(2, 1, 6)).expect(accepted)

  run seconds_clamp_run = initWith(1)
    .then(doClose(1, 1, -1, true, 0)).expect(leaseDeadline == NS)
    .then(doClose(1, 1, 0, true, 0)).expect(leaseDeadline == NS)
    .then(doClose(1, 1, 700, true, 0)).expect(leaseDeadline == 600 * NS)
    .then(doClose(1, 1, 2, true, 0)).expect(leaseDeadline == 2 * NS)
    .then(doClose(1, 1, 2, false, 0)).expect(leaseDeadline == 120 * NS)
}
