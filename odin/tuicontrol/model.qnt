// Finite model of odin/tuicontrol. Two targets, small revisions and worker
// generations. A target, chain and revision are small numbers. Each step records
// its input, so replay can drive production with inputs alone.
module terminal_control {
  type State = {
    closed: bool, link: str, phase: str, pending: str, notice: str,
    hasView: bool, fresh: bool, latched: bool,
    vTarget: int, vRev: int, vChain: int, vTerm: bool,
    pTarget: int, pRev: int, pChain: int, pTerm: bool, pGen: int,
    lTarget: int, lRev: int,
    expected: int, gen: int, req: int,
    deadline: int, retryAt: int, pollAt: int,
    attempts: int, spent: int, now: int,
  }

  type Effect = { kind: str, gen: int, req: int, target: int, rev: int, chain: int }

  type Input = {
    op: str, at: int, gen: int, req: int, status: str,
    target: int, rev: int, chain: int, terminal: bool,
  }

  type Outcome = { s: State, fx: Effect }

  pure val ATTEMPTS = 3
  pure val BUDGET = 1000
  pure val CONTROL = 3000
  pure val POLL = 2000
  pure val CYCLE = 3700
  pure val NOFX: Effect = { kind: "none", gen: 0, req: 0, target: 0, rev: 0, chain: 0 }

  pure def delayOf(i: int): int = if (i == 0) 100 else if (i == 1) 200 else 400

  pure def only(s: State): Outcome = { s: s, fx: NOFX }

  pure def prompting(s: State): bool = s.phase == "armed" or s.phase == "ready"

  pure def disarm(s: State): State = if (prompting(s)) { ...s, phase: "idle" } else s

  pure def schedule(s: State, now: int): State =
    if (s.attempts >= ATTEMPTS) { ...s, link: "offline" }
    else if (delayOf(s.attempts) + BUDGET > CYCLE - s.spent) { ...s, link: "offline" }
    else {
      ...s, spent: s.spent + delayOf(s.attempts) + BUDGET,
      retryAt: now + delayOf(s.attempts), link: "recovering",
    }

  pure def outage(s: State, now: int, notice: str): Outcome = {
    s: schedule({ ...s, pending: "none", fresh: false, phase: "idle", notice: notice }, now),
    fx: { ...NOFX, kind: "retire" },
  }

  pure def latchIt(s: State): State = { ...s, latched: true, lTarget: s.pTarget, lRev: s.pRev }

  pure def abandon(s: State, now: int): Outcome =
    if (s.pending == "cancel" or s.phase == "verifying") outage(latchIt(s), now, "unknown")
    else outage(s, now, "stale")

  pure def issue(s: State, now: int, kind: str, budget: int): Outcome = {
    val sent = {
      ...s, req: s.req + 1, deadline: now + budget,
      pending: if (kind == "cancel") "cancel" else "read",
    }
    { s: sent, fx: { ...NOFX, kind: kind, gen: sent.gen, req: sent.req } }
  }

  pure def tickAt(s: State, now: int): Outcome =
    if (s.pending != "none") {
      if (now >= s.deadline) abandon(s, now) else only(s)
    } else if (s.link == "recovering") {
      if (now < s.retryAt) only(s)
      else issue({ ...s, gen: s.gen + 1, attempts: s.attempts + 1 }, now, "start", BUDGET)
    } else if (s.link == "live" and s.phase == "idle" and now >= s.pollAt) {
      issue(s, now, "read", BUDGET)
    } else only(s)

  pure def eligible(s: State): bool = and {
    s.link == "live",
    s.fresh,
    s.hasView,
    s.pending != "cancel",
    not(s.vTerm),
    not(s.latched and s.lTarget == s.vTarget and s.lRev == s.vRev),
  }

  pure def armIt(s: State): State =
    if (prompting(s)) disarm(s)
    else if (s.phase != "idle") s
    else if (not(eligible(s))) { ...s, notice: "notEligible" }
    else {
      ...s, pTarget: s.vTarget, pRev: s.vRev, pChain: s.vChain, pTerm: s.vTerm,
      pGen: s.gen, phase: "armed", notice: "none",
    }

  pure def sameProposal(s: State): bool = and {
    s.pTarget == s.vTarget,
    s.pRev == s.vRev,
    s.pChain == s.vChain,
    s.pTerm == s.vTerm,
    s.pGen == s.gen,
  }

  pure def confirmAt(s: State, now: int): Outcome =
    if (s.phase == "armed") only({ ...s, phase: "idle", notice: "disarmed" })
    else if (s.phase != "ready") only(s)
    else if (s.pending != "none" or not(eligible(s)) or not(sameProposal(s)))
      only({ ...disarm(s), notice: "disarmed" })
    else {
      val out = issue({ ...s, phase: "sending", notice: "none" }, now, "cancel", CONTROL)
      { s: out.s, fx: { ...out.fx, target: s.pTarget, rev: s.pRev, chain: s.pChain } }
    }

  pure def refreshAt(s: State, now: int): Outcome = {
    val d = disarm(s)
    if (d.link == "offline") only(schedule({ ...d, attempts: 0, spent: 0 }, now))
    else if (d.link == "live" and d.pending == "none" and d.phase == "idle") issue(d, now, "read", BUDGET)
    else only(d)
  }

  pure def continues(s: State, i: Input): bool =
    not(s.hasView) or and {
      i.target == s.vTarget,
      i.rev >= s.vRev,
      i.rev > s.vRev or (i.chain == s.vChain and i.terminal == s.vTerm),
    }

  pure def accept(s: State, i: Input): State = {
    val moved = prompting(s) and (i.target != s.pTarget or i.rev != s.pRev
      or i.chain != s.pChain or i.terminal != s.pTerm)
    val a = if (moved) { ...s, phase: "idle", notice: "disarmed" } else s
    val b =
      if (a.phase == "verifying") {
        if (i.rev == a.expected and i.terminal) { ...a, notice: "confirmed", phase: "idle" }
        else { ...latchIt(a), notice: "unknown", phase: "idle" }
      } else if (a.notice == "stale" or a.notice == "mismatch") { ...a, notice: "none" }
      else a
    {
      ...b, vTarget: i.target, vRev: i.rev, vChain: i.chain, vTerm: i.terminal,
      hasView: true, fresh: true, link: "live", pending: "none",
      attempts: 0, spent: 0, pollAt: i.at + POLL,
    }
  }

  pure def cancelReply(s: State, i: Input): Outcome =
    if (i.status == "ok") {
      if (i.target != s.pTarget or i.rev <= s.pRev) abandon(s, i.at)
      else issue({ ...s, phase: "verifying", expected: i.rev }, i.at, "read", BUDGET)
    } else if (i.status == "refused" or i.status == "busy") {
      only({ ...s, pending: "none", phase: "idle", fresh: false, notice: i.status, pollAt: i.at })
    } else abandon(s, i.at)

  pure def replyAt(s: State, i: Input): Outcome =
    if (s.pending == "none" or i.gen != s.gen or i.req != s.req or i.at >= s.deadline) only(s)
    else if (s.pending == "cancel") cancelReply(s, i)
    else if (i.status != "ok") abandon(s, i.at)
    else if (not(continues(s, i))) outage(if (s.phase == "verifying") latchIt(s) else s, i.at, "mismatch")
    else only(accept(s, i))

  pure def lostAt(s: State, i: Input): Outcome =
    if (i.gen != s.gen) only(s)
    else if (s.pending == "none" and s.link != "live") only(s)
    else abandon(s, i.at)

  pure def transition(s: State, i: Input): Outcome =
    if (s.closed) only(s)
    else if (i.op == "tick") tickAt(s, i.at)
    else if (i.op == "arm") only(armIt(s))
    else if (i.op == "confirm") confirmAt(s, i.at)
    else if (i.op == "back" or i.op == "disturb") only(disarm(s))
    else if (i.op == "refresh") refreshAt(s, i.at)
    else if (i.op == "quit") only({ ...disarm(s), closed: true })
    else if (i.op == "drawn")
      only(if (s.phase == "armed" and s.pending == "none" and s.link == "live") { ...s, phase: "ready" } else s)
    else if (i.op == "hidden") only(disarm(s))
    else if (i.op == "reply") replyAt(s, i)
    else lostAt(s, i)

  pure val START_STATE: State = {
    closed: false, link: "recovering", phase: "idle", pending: "none", notice: "none",
    hasView: false, fresh: false, latched: false,
    vTarget: 0, vRev: 0, vChain: 0, vTerm: false,
    pTarget: 0, pRev: 0, pChain: 0, pTerm: false, pGen: 0,
    lTarget: 0, lRev: 0,
    expected: 0, gen: 0, req: 0,
    deadline: 0, retryAt: 100, pollAt: 0,
    attempts: 0, spent: 1100, now: 0,
  }

  var st: State
  var inp: Input
  var fx: Effect
  var prev: State
  // Every proposal whose outcome ever became unknown.
  var doubted: Set[(int, int)]

  pure def blank(op: str, at: int): Input =
    { op: op, at: at, gen: 0, req: 0, status: "ok", target: 1, rev: 0, chain: 0, terminal: false }

  action init = all {
    st' = START_STATE,
    inp' = blank("init", 0),
    fx' = NOFX,
    prev' = START_STATE,
    doubted' = Set(),
  }

  action drive(i: Input): bool = {
    val out = transition(st, i)
    all {
      st' = { ...out.s, now: i.at },
      inp' = i,
      fx' = out.fx,
      prev' = st,
      doubted' = if (out.s.latched) doubted.union(Set((out.s.lTarget, out.s.lRev))) else doubted,
    }
  }

  action wait(ms: int): bool = drive(blank("tick", st.now + ms))
  action key(op: str): bool = drive(blank(op, st.now))

  action answer(status: str, target: int, rev: int, chain: int, terminal: bool): bool =
    drive({ ...blank("reply", st.now), gen: st.gen, req: st.req, status: status,
      target: target, rev: rev, chain: chain, terminal: terminal })

  action misdirected(genOffset: int, reqOffset: int): bool =
    drive({ ...blank("reply", st.now), gen: st.gen - genOffset, req: st.req - reqOffset,
      rev: st.vRev + 1, chain: st.vRev + 1, terminal: true })

  action crash(genOffset: int): bool = drive({ ...blank("lost", st.now), gen: st.gen - genOffset })

  action step =
    nondet ms = oneOf(Set(100, 200, 400, 1000, 2000))
    nondet status = oneOf(Set("ok", "busy", "refused", "failed"))
    nondet target = oneOf(Set(1, 1, 1, 2))
    nondet bump = oneOf(Set(0, 0, 1))
    nondet terminal = oneOf(Set(false, false, true))
    any {
      wait(ms),
      wait(ms),
      answer("ok", 1, if (st.vRev == 0) 5 else st.vRev + bump, if (st.vRev == 0) 5 else st.vRev + bump,
        if (bump == 0) st.vTerm else terminal),
      answer("ok", 1, if (st.vRev == 0) 5 else st.vRev + bump, if (st.vRev == 0) 5 else st.vRev + bump,
        if (bump == 0) st.vTerm else terminal),
      answer(status, target, st.vRev + bump, st.vRev + bump, terminal),
      key("arm"),
      key("arm"),
      key("drawn"),
      key("drawn"),
      key("confirm"),
      key("confirm"),
      key("back"),
      key("refresh"),
      key("disturb"),
      key("hidden"),
      all { st.now > 4000, key("quit") },
      // Counters are unsigned in production, so no input names one below zero.
      all { st.gen > 0, misdirected(1, 0) },
      all { st.req > 0, misdirected(0, 1) },
      crash(0),
      all { st.gen > 0, crash(1) },
    }

  // A cancel leaves only from a drawn prompt on the live, fresh, matching view.
  val fenced = fx.kind == "cancel" implies and {
    inp.op == "confirm",
    prev.phase == "ready",
    prev.link == "live",
    prev.fresh,
    prev.pending == "none",
    not(prev.vTerm),
    fx.target == prev.vTarget,
    fx.rev == prev.vRev,
    fx.chain == prev.vChain,
    not(doubted.contains((fx.target, fx.rev))),
  }

  val staleInert =
    (inp.op == "reply" and (inp.gen != prev.gen or inp.req != prev.req)) implies
      (fx == NOFX and st == { ...prev, now: st.now })

  val quietKeys =
    Set("disturb", "quit", "back", "hidden", "drawn", "arm").contains(inp.op) implies fx == NOFX

  val exhausted =
    (prev.link == "offline" and inp.op != "refresh") implies (fx.kind != "start" and fx.kind != "read")

  val honestRecovery =
    (st.link == "live" and prev.link != "live") implies
      and { inp.op == "reply", inp.status == "ok", prev.pending == "read" }

  val bounded = st.attempts <= ATTEMPTS and st.spent <= CYCLE

  val safe = and { fenced, staleInert, quietKeys, exhausted, honestRecovery, bounded }

  run connect = init.then(wait(100)).then(answer("ok", 1, 5, 5, false))

  run success_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .expect(fx.kind == "cancel" and fx.rev == 5)
    .then(answer("ok", 1, 6, 0, true))
    .expect(and { st.phase == "verifying", fx.kind == "read" })
    .then(answer("ok", 1, 6, 6, true))
    .expect(and { st.notice == "confirmed", st.phase == "idle", st.vRev == 6 })

  run refusal_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(answer("refused", 1, 0, 0, false))
    .expect(and { st.notice == "refused", not(st.fresh), not(st.latched) })
    .then(key("arm"))
    .expect(st.notice == "notEligible")
    .then(wait(100))
    .expect(fx.kind == "read")
    .then(answer("ok", 1, 5, 5, false)).then(key("arm"))
    .expect(st.phase == "armed")

  run busy_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(answer("busy", 1, 0, 0, false))
    .expect(and { st.notice == "busy", st.link == "live" })

  run earlyKey_run = connect
    .then(key("arm")).then(key("confirm"))
    .expect(and { fx == NOFX, st.notice == "disarmed", st.phase == "idle" })

  run disturbed_run = connect
    .then(key("arm")).then(key("drawn")).then(key("disturb")).then(key("confirm"))
    .expect(fx == NOFX)
    .then(key("arm")).then(key("drawn")).then(key("hidden")).then(key("confirm"))
    .expect(fx == NOFX)
    .then(key("arm")).then(key("drawn")).then(key("arm")).then(key("confirm"))
    .expect(fx == NOFX)
    .then(key("arm")).then(key("back"))
    .expect(st.phase == "idle")

  run race_run = connect
    .then(wait(2000))
    .expect(fx.kind == "read")
    .then(key("arm")).then(key("drawn"))
    .expect(st.phase == "armed")
    .then(answer("ok", 1, 6, 6, false))
    .expect(and { st.phase == "idle", st.notice == "disarmed" })

  run lossBefore_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(crash(0))
    .expect(and { st.notice == "unknown", st.latched })
    .then(wait(100))
    .then(answer("ok", 1, 5, 5, false))
    .then(key("arm"))
    .expect(and { st.notice == "notEligible", st.phase == "idle" })

  run lossAfter_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(wait(1000)).then(wait(1000)).then(wait(1000))
    .expect(and { fx.kind == "retire", st.notice == "unknown" })
    .then(wait(100))
    .then(answer("ok", 1, 6, 6, true))
    .expect(and { st.link == "live", st.notice == "unknown", st.vTerm })
    .then(key("arm"))
    .expect(st.phase == "idle")

  run verifyLoss_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(answer("ok", 1, 6, 0, true)).then(answer("ok", 2, 6, 6, true))
    .expect(and { st.latched, st.notice == "mismatch", st.link == "recovering" })

  run unconfirmed_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(answer("ok", 1, 6, 0, true)).then(answer("ok", 1, 7, 7, true))
    .expect(and { st.latched, st.notice == "unknown" })

  run failedCancel_run = connect
    .then(key("arm")).then(key("drawn")).then(key("confirm"))
    .then(answer("failed", 1, 0, 0, false))
    .expect(and { st.latched, st.notice == "unknown", fx.kind == "retire" })

  run replacement_run = connect
    .then(key("refresh"))
    .then(answer("ok", 2, 5, 5, false))
    .expect(and { st.link == "recovering", st.notice == "mismatch", st.vTarget == 1 })

  run rollback_run = connect
    .then(key("refresh"))
    .then(answer("ok", 1, 4, 4, false))
    .expect(st.notice == "mismatch")
    .then(wait(200)).then(wait(100))
    .then(answer("ok", 1, 5, 9, false))
    .expect(st.notice == "mismatch")

  run exhaustion_run = init
    .then(wait(100)).then(wait(1000)).then(wait(200)).then(wait(1000))
    .then(wait(400)).then(wait(1000))
    .expect(and { st.link == "offline", st.attempts == 3, st.spent == 3700 })
    .then(wait(2000)).then(wait(2000))
    .expect(and { fx == NOFX, st.gen == 3 })

  run recovery_run = connect
    .then(crash(0))
    .expect(and { st.link == "recovering", not(st.fresh) })
    .then(wait(100))
    .expect(and { fx.kind == "start", st.gen == 2 })
    .then(answer("ok", 1, 8, 8, true))
    .expect(and { st.link == "live", st.attempts == 0, st.spent == 0, st.notice == "none" })

  run manual_run = init
    .then(wait(100)).then(wait(1000)).then(wait(200)).then(wait(1000))
    .then(wait(400)).then(wait(1000))
    .then(key("refresh"))
    .expect(and { st.link == "recovering", st.attempts == 0 })
    .then(wait(100))
    .then(answer("ok", 1, 5, 5, false))
    .expect(st.link == "live")

  run late_run = init
    .then(wait(100)).then(misdirected(0, 1)).then(misdirected(1, 0))
    .expect(st.pending == "read")
    .then(wait(1000)).then(answer("ok", 1, 5, 5, false))
    .expect(and { st.link == "recovering", not(st.hasView) })
    .then(crash(0))
    .expect(fx == NOFX)

  run startLoss_run = init
    .then(wait(100))
    .expect(and { fx.kind == "start", st.gen == 1 })
    .then(crash(0))
    .expect(and { fx.kind == "retire", st.link == "recovering" })
    .then(wait(200))
    .expect(and { fx.kind == "start", st.gen == 2 })
    .then(answer("ok", 1, 5, 5, false))
    .expect(st.link == "live")

  run quit_run = connect
    .then(key("arm")).then(key("drawn")).then(key("quit")).then(key("confirm"))
    .expect(and { st.closed, fx == NOFX })
}
