// Loopback instance writes, stated independently of the Odin decision.
// Two contexts times two targets. tests/web_actions/replay decodes `input`,
// runs the production transitions and compares `targets`, `seen` and the
// effect counts at init and after every step.
//
// TOP stands for 2^64-1. The replay maps a version v > 500 to
// (2^64-1) - (TOP - v), so exhaustion reaches the production bound.
module actions {
  pure val KEYS = Set("a:x", "a:y", "b:x", "b:y")
  pure val TOP = 1000

  type Receipt = { out: str, gen: int, phase: str, session: int }
  type Latest = { present: bool, kind: str, gen: int, session: int, receipt: Receipt }
  type Target = { phase: str, gen: int, session: int, plan: int, latest: Latest }
  type Command = { kind: str, gen: int, session: int, plan: int, existing: bool }
  type Input = {
    op: str,
    key: str,
    command: Command,
    authority: bool,
    effected: bool,
    uncertain: bool,
  }
  type Seen = { receipt: Receipt, effect: str, replayed: bool }
  type Decision = { after: Target, seen: Seen }

  pure val NONE: Receipt = { out: "created", gen: 0, phase: "absent", session: 0 }
  pure val NOLATEST: Latest = { present: false, kind: "create", gen: 0, session: 0, receipt: NONE }
  pure val ABSENT: Target = { phase: "absent", gen: 0, session: 0, plan: 0, latest: NOLATEST }
  pure val NOCOMMAND: Command = { kind: "create", gen: 0, session: 0, plan: 0, existing: false }

  pure def busy(phase: str): bool = phase == "running" or phase == "cancelling"

  pure def answer(t: Target, out: str): Decision = {
    after: t,
    seen: {
      receipt: { out: out, gen: t.gen, phase: t.phase, session: if (busy(t.phase)) t.session else 0 },
      effect: "none",
      replayed: false,
    },
  }

  pure def bare(t: Target, out: str): Decision = {
    after: t,
    seen: { receipt: { out: out, gen: 0, phase: "absent", session: 0 }, effect: "none", replayed: false },
  }

  pure def accept(changed: Target, c: Command, out: str, effect: str, session: int): Decision = {
    val receipt = { out: out, gen: changed.gen, phase: changed.phase, session: session }
    val bound = if (c.kind == "cancel_session") c.session else 0
    {
      after: { ...changed, latest: { present: true, kind: c.kind, gen: c.gen, session: bound, receipt: receipt } },
      seen: { receipt: receipt, effect: effect, replayed: false },
    }
  }

  pure def advanced(t: Target, changed: Target, c: Command, effect: str, session: int, out: str): Decision =
    if (t.gen + 1 > TOP) answer(t, "exhausted")
    else accept({ ...changed, gen: t.gen + 1 }, c, out, effect, session)

  pure def admit(t: Target, c: Command): Decision =
    if (t.phase == "frozen") answer(t, "frozen")
    else if (t.phase != "absent") answer(t, "unchanged")
    else {
      after: { ...ABSENT, phase: "stopped", gen: 1, plan: c.plan },
      seen: {
        receipt: { out: if (c.existing) "admitted" else "created", gen: 1, phase: "stopped", session: 0 },
        effect: "admit",
        replayed: false,
      },
    }

  pure def cancellation(t: Target, c: Command): Decision =
    if (c.kind == "cancel_session" and c.session != t.session) answer(t, "unknown_execution")
    else if (not(busy(t.phase))) answer(t, "not_running")
    else if (t.phase == "cancelling") answer(t, "unchanged")
    else accept({ ...t, phase: "cancelling" }, c, "accepted", "signal", t.session)

  pure def operation(t: Target, c: Command): Decision =
    if (c.kind == "start") {
      if (t.phase != "stopped") answer(t, "unchanged")
      else advanced(t, { ...t, phase: "open" }, c, "none", 0, "applied")
    } else if (c.kind == "stop") {
      if (busy(t.phase)) answer(t, "busy")
      else if (t.phase != "open") answer(t, "unchanged")
      else advanced(t, { ...t, phase: "stopped" }, c, "none", 0, "applied")
    } else if (c.kind == "run") {
      if (busy(t.phase)) answer(t, "busy")
      else if (t.phase != "open") answer(t, "closed")
      else if (c.session == 0) answer(t, "unavailable")
      else advanced(t, { ...t, phase: "running", session: c.session }, c, "launch", c.session, "accepted")
    } else if (c.kind == "reload") {
      if (busy(t.phase)) answer(t, "busy")
      else if (c.plan == t.plan) answer(t, "unchanged")
      else advanced(t, { ...t, plan: c.plan }, c, "swap", 0, "applied")
    } else cancellation(t, c)

  pure def repeated(t: Target, c: Command): bool = {
    val bound = if (c.kind == "cancel_session") c.session else 0
    t.latest.present and t.latest.kind == c.kind and t.latest.gen == c.gen and t.latest.session == bound
  }

  pure def decision(t: Target, c: Command, authority: bool): Decision =
    if (not(authority)) bare(t, "forbidden")
    else if (c.kind == "create") admit(t, c)
    else if (t.phase == "absent") bare(t, "unknown")
    else if (repeated(t, c)) { after: t, seen: { receipt: t.latest.receipt, effect: "none", replayed: true } }
    else if (t.phase == "frozen") answer(t, "frozen")
    else if (c.gen != t.gen) answer(t, "stale")
    else operation(t, c)

  // A failed effect publishes nothing.
  pure def committed(t: Target, d: Decision, effected: bool): Decision =
    if (not(effected) and d.seen.effect != "none")
      { after: t, seen: { ...answer(t, "unavailable").seen, effect: d.seen.effect } }
    else d

  var targets: str -> Target
  var prior: str -> Target
  var input: Input
  var seen: Seen
  var launches: str -> int
  var signals: str -> int
  var swaps: str -> int

  pure val QUIET: Seen = { receipt: NONE, effect: "none", replayed: false }
  pure val INITIAL: Input =
    { op: "init", key: "a:x", command: NOCOMMAND, authority: false, effected: false, uncertain: false }

  action init = all {
    targets' = KEYS.mapBy(k => ABSENT),
    prior' = KEYS.mapBy(k => ABSENT),
    input' = INITIAL,
    seen' = QUIET,
    launches' = KEYS.mapBy(k => 0),
    signals' = KEYS.mapBy(k => 0),
    swaps' = KEYS.mapBy(k => 0),
  }

  action request(key: str, c: Command, authority: bool, effected: bool): bool = {
    val t = targets.get(key)
    val d = committed(t, decision(t, c, authority), effected)
    val applied = effected and not(d.seen.replayed)
    all {
      targets' = targets.set(key, d.after),
      prior' = targets,
      input' = { op: "request", key: key, command: c, authority: authority, effected: effected, uncertain: false },
      seen' = d.seen,
      launches' = launches.setBy(key, n => n + (if (applied and d.seen.effect == "launch") 1 else 0)),
      signals' = signals.setBy(key, n => n + (if (applied and d.seen.effect == "signal") 1 else 0)),
      swaps' = swaps.setBy(key, n => n + (if (applied and d.seen.effect == "swap") 1 else 0)),
    }
  }

  action complete(key: str, session: int, uncertain: bool): bool = {
    val t = targets.get(key)
    val matching = busy(t.phase) and session == t.session
    val settled = if (matching) { ...t, phase: if (uncertain) "frozen" else "open" } else t
    all {
      targets' = targets.set(key, settled),
      prior' = targets,
      input' = { op: "settle", key: key, command: { ...NOCOMMAND, session: session },
                 authority: false, effected: false, uncertain: uncertain },
      seen' = QUIET,
      launches' = launches,
      signals' = signals,
      swaps' = swaps,
    }
  }

  // Test input only: move an admitted target to the version bound.
  action seedTop(key: str): bool = all {
    targets.get(key).phase != "absent",
    targets' = targets.set(key, { ...targets.get(key), gen: TOP }),
    prior' = targets,
    input' = { ...INITIAL, op: "seed", key: key },
    seen' = QUIET,
    launches' = launches,
    signals' = signals,
    swaps' = swaps,
  }

  action step = {
    nondet key = KEYS.oneOf()
    nondet kind = Set("create", "start", "stop", "run", "cancel", "cancel_session", "reload").oneOf()
    nondet drift = Set(-1, 0, 1).oneOf()
    nondet session = Set(0, 7, 8, 9, targets.get(key).session).oneOf()
    nondet plan = Set(1, 2, targets.get(key).plan).oneOf()
    nondet existing = Set(false, true).oneOf()
    nondet authority = Set(true, false).oneOf()
    nondet effected = Set(true, false).oneOf()
    nondet uncertain = Set(false, true).oneOf()
    val t = targets.get(key)
    val drifted = t.gen + drift
    val gen = if (drifted < 0 or drifted > TOP) t.gen else drifted
    val command = { kind: kind, gen: gen, session: session, plan: plan, existing: existing }
    any {
      request(key, command, true, true),
      request(key, command, authority, effected),
      complete(key, session, uncertain),
    }
  }

  val refusals = Set("forbidden", "unknown", "unknown_execution", "stale", "closed", "busy",
                     "not_running", "exhausted", "unavailable", "frozen")

  val isolated = KEYS.forall(k => k == input.key or targets.get(k) == prior.get(k))
  val monotone = KEYS.forall(k => targets.get(k).gen >= prior.get(k).gen)
  val refusedUnchanged =
    (input.op == "request" and refusals.contains(seen.receipt.out) and not(seen.replayed))
      implies targets == prior
  val atomicPlan = KEYS.forall(k =>
    targets.get(k).plan != prior.get(k).plan implies
      (targets.get(k).gen == prior.get(k).gen + 1 and Set("swap", "admit").contains(seen.effect)))
  val singleFlight = KEYS.forall(k =>
    busy(targets.get(k).phase) implies
      (targets.get(k).session != 0 and (busy(prior.get(k).phase) implies
        targets.get(k).session == prior.get(k).session)))
  val safe = isolated and monotone and refusedUnchanged and atomicPlan and singleFlight

  pure def cmd(kind: str, gen: int): Command = { ...NOCOMMAND, kind: kind, gen: gen }
  pure def createCmd(plan: int): Command = { ...NOCOMMAND, plan: plan }
  pure def runCmd(gen: int, session: int): Command = { ...cmd("run", gen), session: session }
  pure def sessionCmd(gen: int, session: int): Command = { ...cmd("cancel_session", gen), session: session }
  pure def reloadCmd(gen: int, plan: int): Command = { ...cmd("reload", gen), plan: plan }

  action send(key: str, c: Command): bool = request(key, c, true, true)

  run create_run = init
    .then(send("a:x", createCmd(1))).expect(seen.receipt.out == "created" and safe)
    .then(send("a:x", createCmd(1))).expect(seen.receipt.out == "unchanged")
    .then(send("a:y", { ...createCmd(1), existing: true })).expect(seen.receipt.out == "admitted" and safe)

  run action_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1))).expect(targets.get("a:x").phase == "open")
    .then(send("a:x", cmd("start", 1))).expect(seen.replayed)
    .then(send("a:x", cmd("start", 2))).expect(seen.receipt.out == "unchanged")
    .then(send("a:x", cmd("stop", 2))).expect(targets.get("a:x").phase == "stopped")
    .then(send("a:x", cmd("stop", 3))).expect(seen.receipt.out == "unchanged" and safe)
    .then(send("a:x", runCmd(3, 7))).expect(seen.receipt.out == "closed")

  run launch_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1)))
    .then(send("a:x", runCmd(2, 7))).expect(seen.receipt.out == "accepted" and launches.get("a:x") == 1)
    .then(send("a:x", runCmd(2, 8))).expect(seen.replayed and launches.get("a:x") == 1)
    .then(send("a:x", runCmd(1, 8))).expect(seen.receipt.out == "stale")
    .then(send("a:x", runCmd(3, 8))).expect(seen.receipt.out == "busy")
    .then(send("a:x", cmd("stop", 3))).expect(seen.receipt.out == "busy")
    .then(complete("a:x", 7, false)).expect(targets.get("a:x").phase == "open")
    .then(send("a:x", runCmd(3, 8))).expect(launches.get("a:x") == 2 and safe)

  run cancel_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1)))
    .then(send("a:x", runCmd(2, 7)))
    .then(send("a:x", cmd("cancel", 3))).expect(seen.receipt.out == "accepted" and signals.get("a:x") == 1)
    .then(send("a:x", cmd("cancel", 3))).expect(seen.replayed and signals.get("a:x") == 1)
    .then(send("a:x", sessionCmd(3, 7))).expect(seen.receipt.out == "unchanged")
    .then(complete("a:x", 7, false)).expect(targets.get("a:x").gen == 3 and safe)

  run cancelSession_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1)))
    .then(send("a:x", runCmd(2, 7)))
    .then(send("a:x", sessionCmd(3, 9))).expect(seen.receipt.out == "unknown_execution")
    .then(send("a:x", sessionCmd(3, 7))).expect(seen.receipt.out == "accepted")
    .then(complete("a:x", 7, false))
    .then(send("a:x", sessionCmd(3, 7))).expect(seen.replayed)
    .then(send("a:x", cmd("cancel", 3))).expect(seen.receipt.out == "not_running" and safe)

  run reload_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", reloadCmd(1, 1))).expect(seen.receipt.out == "unchanged" and swaps.get("a:x") == 0)
    .then(send("a:x", reloadCmd(1, 2))).expect(targets.get("a:x").plan == 2 and swaps.get("a:x") == 1)
    .then(send("a:x", reloadCmd(1, 1))).expect(seen.replayed)
    .then(send("a:x", cmd("start", 2)))
    .then(send("a:x", runCmd(3, 7)))
    .then(send("a:x", reloadCmd(4, 1))).expect(seen.receipt.out == "busy" and safe)

  run cancelFirst_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1)))
    .then(send("a:x", cmd("cancel", 2))).expect(seen.receipt.out == "not_running")
    .then(send("a:x", runCmd(2, 7))).expect(targets.get("a:x").phase == "running" and safe)

  run staleCompletion_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1)))
    .then(send("a:x", runCmd(2, 7)))
    .then(complete("a:x", 9, false)).expect(targets.get("a:x").phase == "running")
    .then(complete("a:x", 7, false))
    .then(send("a:x", runCmd(3, 8)))
    .then(complete("a:x", 7, false)).expect(targets.get("a:x").phase == "running" and safe)

  run uncertain_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("a:x", cmd("start", 1)))
    .then(send("a:x", runCmd(2, 7)))
    .then(complete("a:x", 7, true)).expect(targets.get("a:x").phase == "frozen")
    .then(send("a:x", runCmd(3, 8))).expect(seen.receipt.out == "frozen")
    .then(send("a:x", createCmd(1))).expect(seen.receipt.out == "frozen" and safe)

  run exhausted_run = init
    .then(send("a:x", createCmd(1)))
    .then(seedTop("a:x"))
    .then(send("a:x", cmd("start", TOP))).expect(seen.receipt.out == "exhausted")
    .then(send("a:x", reloadCmd(TOP, 2))).expect(seen.receipt.out == "exhausted" and targets.get("a:x").plan == 1)

  run failedSwap_run = init
    .then(send("a:x", createCmd(1)))
    .then(request("a:x", reloadCmd(1, 2), true, false))
    .expect(seen.receipt.out == "unavailable" and targets.get("a:x").plan == 1 and safe)
    .then(send("a:x", cmd("start", 1)))
    .then(request("a:x", runCmd(2, 7), true, false))
    .expect(launches.get("a:x") == 0 and targets.get("a:x").phase == "open" and safe)

  run isolation_run = init
    .then(send("a:x", createCmd(1)))
    .then(send("b:x", createCmd(2))).expect(isolated)
    .then(send("b:y", cmd("start", 1))).expect(seen.receipt.out == "unknown")
    .then(request("a:x", cmd("start", 1), false, true))
    .expect(seen.receipt.out == "forbidden" and targets.get("a:x").phase == "stopped" and safe)
}
