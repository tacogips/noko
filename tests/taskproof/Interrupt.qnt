module Interrupt {
  type Input = { op: str, actor: int, mode: str, actionName: str, escalation: bool,
    localBackend: bool, wall: int, tick: int, stored: int, binding: str, cut: str }
  type Pin = { cause: str, ordinal: int, wall: int, idle: int, at: int }
  type Outcome = { status: str, state: str, failure: str, exitCode: int, stops: int }
  type World = { mode: str, actionName: str, escalation: bool, localBackend: bool,
    stage: str, owner: int, attempts: int, entries: int, version: int, fence: int,
    ordinal: int, pending: bool, cancelled: bool, lost: bool, expiry: int,
    wall: int, tick: int, anchorWall: int, anchorTick: int, pollWall: int, pollTick: int, polled: bool,
    wallSound: bool, tickSound: bool, elapsed: int, idle: int, known: bool,
    warning: bool, pin: Pin, stopped: bool, accepted: int, publications: int,
    ownerLoss: bool, outcome: Outcome }
  type Reply = { disposition: str, refusal: str }
  var input: Input
  var state: World
  var reply: Reply

  pure val ns = 1000000
  pure val noPin: Pin = {cause: "", ordinal: 0, wall: 0, idle: 0, at: 0}
  pure val noOutcome: Outcome = {status: "", state: "", failure: "", exitCode: 0, stops: 0}
  pure val initial: World = {
    mode: "", actionName: "", escalation: false, localBackend: false,
    stage: "init", owner: 0, attempts: 0, entries: 0, version: 1, fence: 0,
    ordinal: 0, pending: false, cancelled: false, lost: false, expiry: 0,
    wall: 0, tick: 0, anchorWall: 0, anchorTick: 0, pollWall: 0, pollTick: 0, polled: false,
    wallSound: true, tickSound: true, elapsed: 0, idle: 0, known: true,
    warning: false, pin: noPin, stopped: false, accepted: 0, publications: 0,
    ownerLoss: false, outcome: noOutcome
  }
  pure val none: Reply = {disposition: "", refusal: ""}
  pure val in0: Input = {op: "init", actor: 0, mode: "", actionName: "", escalation: false,
    localBackend: false, wall: 0, tick: 0, stored: 0, binding: "", cut: ""}
  pure def outcome(status: str, dest: str, failure: str, exitCode: int, stops: int): Outcome =
    {status: status, state: dest, failure: failure, exitCode: exitCode, stops: stops}
  pure def refused(reason: str): Reply = {disposition: "Refused", refusal: reason}
  pure def acknowledged(name: str): Reply = {disposition: name, refusal: ""}
  pure def max2(a: int, b: int): int = if (a > b) a else b
  pure def floorMs(delta: int): int = if (delta < 0) 0 else delta / ns
  pure def ownsAttempt(s: World): bool = Set("queued", "running", "latched", "stopped").contains(s.stage)
  // A running or latched model stage still has delivered registration.
  pure def delivered(s: World): bool = s.stage == "running" or s.stage == "latched"
  pure def leaseStop(s: World, now: int): str =
    if (s.lost or now >= s.expiry) "Lease_Lost" else if (s.cancelled) "Cancellation_Pending" else ""
  pure def hardLimit(s: World): int =
    if (s.mode == "hard" or s.mode == "report") 50 else if (s.mode == "overtaken") 51 else 100
  pure def cause(s: World): str =
    if (s.elapsed >= hardLimit(s)) "hard"
    else if (s.localBackend and s.idle >= 50) "idle" else ""
  pure def sample(s: World, wall: int, tick: int, stored: int): World = {
    val w = s.wallSound and wall >= s.wall and wall >= s.anchorWall
    val t = s.tickSound and tick >= s.tick and tick >= s.anchorTick
    val lower = max2(max2(s.elapsed, stored), max2(if (w) floorMs(wall) else 0, if (t) floorMs(tick) else 0))
    val idle = max2(s.idle, max2(if (w) floorMs(wall - s.anchorWall) else 0,
      if (t) floorMs(tick - s.anchorTick) else 0))
    { ...s, wall: wall, tick: tick, wallSound: w, tickSound: t, elapsed: lower, idle: idle, known: w and t }
  }
  pure def decideSample(s: World, wall: int, tick: int, stored: int, polling: bool): World = {
    val m = sample(s, wall, tick, stored)
    val eligible = not(polling) or not(m.known) or not(s.polled) or
      max2(floorMs(wall - s.pollWall), floorMs(tick - s.pollTick)) >= 10
    val why = cause(m)
    if (not(eligible)) m
    else if (why == "idle" and s.actionName == "warn")
      { ...m, warning: true, pollWall: wall, pollTick: tick, polled: true }
    else if (why != "")
      { ...m, stage: "latched", pollWall: wall, pollTick: tick, polled: true,
        pin: {cause: why, ordinal: m.ordinal, wall: m.elapsed, idle: m.idle, at: wall} }
    else { ...m, pollWall: wall, pollTick: tick, polled: true }
  }
  pure def writeOutcome(s: World, out: Outcome, accepted: int): World =
    { ...s, stage: "closed", outcome: out, accepted: accepted, publications: 1,
      version: s.version + 1, fence: s.fence + 1, pending: false }
  pure def interruptOutcome(s: World, wall: int): Outcome =
    if (max2(s.pin.wall, floorMs(wall)) >= hardLimit(s))
      outcome("Failed", "failed", "budgetExceeded", 1, 1)
    else if (s.actionName == "fail") outcome("Failed", "failed", "stalled", 1, 1)
    else outcome("Failed", "needsDecision", "stalled", 1, 0)

  action init = all { input' = in0, state' = initial, reply' = none }
  action apply(i: Input, s: World, r: Reply): bool = all { input' = i, state' = s, reply' = r }
  action configure(mode: str, act: str, escalation: bool, localBackend: bool): bool =
    all {state.stage == "init", apply({ ...in0, op: "configure", mode: mode, actionName: act,
      escalation: escalation, localBackend: localBackend }, { ...initial, stage: "ready",
      mode: mode, actionName: act, escalation: escalation, localBackend: localBackend }, none)}
  action admit(actor: int): bool = all {state.stage == "ready" or state.stage == "queued",
    apply({ ...in0, op: "admit", actor: actor },
      if (state.attempts == 0) { ...state, stage: "queued", owner: actor, attempts: 1,
        version: 2, fence: 1, expiry: if (state.mode == "clock") 50 * ns else 100 * ns } else state,
      if (state.attempts == 0) acknowledged("Admitted") else refused("Attempt_Busy"))}
  action deliver(actor: int): bool = {
    val refusal = if (state.owner != actor) "Registration_Unverified" else leaseStop(state, state.wall)
    // The overtaken fixture samples at the pre-entry boundary after delivery.
    val enters = state.mode != "overtaken"
    all {state.stage == "queued", apply({ ...in0, op: "deliver", actor: actor, wall: state.wall },
      if (refusal == "") { ...state, stage: "running", entries: if (enters) 1 else 0, pending: enters } else state,
      if (refusal == "") acknowledged("Delivered") else refused(refusal))}
  }
  action renew(at: int): bool = {
    val refusal = leaseStop(state, at)
    all {ownsAttempt(state), apply({ ...in0, op: "renew", wall: at },
      if (refusal == "") { ...state, expiry: at + 51 * ns } else state,
      if (refusal == "") acknowledged("Renewed") else refused(refusal))}
  }
  action checkpoint(op: str, wall: int, tick: int, stored: int): bool = {
    val lease = leaseStop(state, wall)
    val refusal = if (lease != "") lease else if (not(delivered(state))) "Registration_Unverified" else ""
    val writing = op == "progress" or op == "nested"
    val nextValue = decideSample(state, wall, tick, stored, op == "sample")
    all {Set("queued", "running").contains(state.stage),
      if (writing) state.ordinal == 0 and (state.stage == "queued" or state.entries == 1) else true,
      apply({ ...in0, op: op, wall: wall, tick: tick, stored: stored },
        if (refusal != "") state
        else if (writing and nextValue.pin == noPin and wall >= state.anchorWall)
          { ...nextValue, ordinal: 1, anchorWall: wall, anchorTick: tick, idle: 0 }
        else nextValue,
        if (refusal != "") refused(refusal) else if (nextValue.pin != noPin) acknowledged("Interrupted")
          else if (writing and wall < state.anchorWall) refused("Progress_Changed")
          else acknowledged("Checked"))}
  }
  action late: bool = all {state.pin != noPin and (state.stage == "latched" or state.stage == "stopped"),
    apply({ ...in0, op: "late", wall: 51 * ns },
      state, refused(if (leaseStop(state, 51 * ns) != "") leaseStop(state, 51 * ns) else "Interrupted"))}
  action markStoppedAt(wall: int): bool = {
    val refusal = if (not(delivered(state))) "Lease_Lost" else leaseStop(state, wall)
    val completed = state.stage == "running" and state.pending and (state.mode == "report" or state.warning)
    all {state.stage == "queued" or state.stage == "latched" or completed,
      apply({ ...in0, op: "stop", wall: wall },
      if (refusal == "") { ...state, stage: "stopped", stopped: true, pending: false } else state,
      if (refusal == "") acknowledged("Stopped") else refused(refusal))}
  }
  action markStopped: bool = markStoppedAt(state.wall)
  action cancelPending: bool = all {ownsAttempt(state) and not(state.cancelled) and not(state.lost),
    apply({ ...in0, op: "cancel_pending" }, { ...state, cancelled: true }, acknowledged("Pending"))}
  action lose: bool = all {ownsAttempt(state) and not(state.lost),
    apply({ ...in0, op: "lose" }, { ...state, lost: true }, acknowledged("Lost"))}
  action cancel: bool = {
    val owned = not(state.lost) and state.wall < state.expiry
    all {ownsAttempt(state) and state.cancelled,
      apply({ ...in0, op: "cancel", wall: state.wall },
        if (owned) writeOutcome(state, outcome("Cancelled", "cancelled", "", 1, 0), 0) else state,
        if (owned) acknowledged("Committed") else refused("Lease_Lost"))}
  }
  action reconcile: bool = all {ownsAttempt(state) and state.lost,
    apply({ ...in0, op: "reconcile" }, { ...state, stage: "orphaned", ownerLoss: true,
      pending: false, version: state.version + 1, fence: state.fence + 1 }, acknowledged("Fenced"))}
  action settle(binding: str, wall: int, cut: str): bool = {
    val lease = leaseStop(state, wall)
    // The no-result probe calls run_settle without a guard or final record.
    val live = binding != "none" and state.pin != noPin
    val report = binding != "none" and not(live) and (state.mode == "report" or
      (state.warning and cut == "report"))
    val refusal = if (state.stage == "queued") "Lease_Lost"
      else if (lease != "") lease
      else if ((live or report) and state.stage != "stopped") "Registration_Unverified"
      else if (not(live or report)) "Not_Terminal"
      else if (binding != "current" or (live and (wall < state.pin.at or state.ordinal != state.pin.ordinal)))
        "Guard_Evidence_Unavailable" else ""
    val out = if (live) interruptOutcome(state, wall)
      else if (state.mode == "report" and max2(state.elapsed, floorMs(wall)) >= hardLimit(state))
        outcome("Completed", "failed", "", 0, 1)
      else outcome("Completed", "needsDecision", "", 0, 0)
    all {ownsAttempt(state),
      apply({ ...in0, op: "settle", binding: binding, wall: wall, cut: cut },
        if (refusal == "" and cut != "rollback") writeOutcome(state, out, if (report) 1 else 0) else state,
        if (refusal != "") refused(refusal) else if (cut == "rollback") acknowledged("Rolled_Back")
          else if (cut == "lost_reply") acknowledged("Unknown") else acknowledged("Committed"))}
  }
  action reopen: bool = all {state.stage == "closed" or state.stage == "orphaned" or state.stage == "stopped",
    apply({ ...in0, op: "reopen" }, state, acknowledged("Observed"))}

  pure val substitutions = Set("ordinal", "session", "attempt", "fence", "pin", "prefix")
  action boot = {
    nondet mode = Set("clock", "hard", "idle", "overtaken", "report", "nested", "race").oneOf()
    nondet act = Set("fail", "warn", "askDirector").oneOf()
    nondet flag = Set(false, true).oneOf()
    nondet local = Set(false, true).oneOf()
    all {
      (mode == "idle" or mode == "hard" or (act == "fail" and not(flag))) and (local or mode == "clock"),
      configure(mode, act, flag, local)
    }
  }
  action chooseOwner = { nondet actor = Set(1, 2).oneOf() any {admit(actor), deliver(actor)} }
  action timed = {
    nondet p = Set("sample", "progress", "nested").oneOf()
    nondet ms = Set(49, 50, 51).oneOf()
    all {
      state.stage == "running" and state.wall <= ms * ns,
      (p == "sample" and (state.mode == "clock" or state.mode == "nested" or ms == 50)) or
        (p == "progress" and ((state.mode == "clock" and ms == 49) or
          (state.mode == "idle" and state.warning and ms == 51) or
          (state.mode == "race" and ms == 49))) or
        (p == "nested" and state.mode == "nested" and ms == 49),
      checkpoint(p, ms * ns, ms * ns, 0)
    }
  }
  action regress = {
    nondet wallRegresses = Set(false, true).oneOf()
    all {state.mode == "clock", state.wall == 49 * ns, state.tick == 49 * ns,
      checkpoint("sample", if (wallRegresses) 48 * ns else 49 * ns + 999999,
        if (wallRegresses) 49 * ns + 999999 else 48 * ns, 50)}
  }
  action settleCut = {
    nondet cut = Set("rollback", "commit", "lost_reply").oneOf()
    nondet ms = Set(50, 51).oneOf()
    all {state.stage == "latched" or state.stage == "stopped" or state.mode == "report" or state.lost or state.cancelled,
      settle("current", ms * ns, cut)}
  }
  action mismatch = {
    nondet binding = substitutions.oneOf()
    all {state.stage == "stopped" and state.pin != noPin, settle(binding, 50 * ns, "commit")}
  }
  action step = any {boot, chooseOwner, timed, regress,
    all {state.mode == "clock" and state.expiry == 50 * ns, renew(49 * ns)},
    all {state.mode == "clock" and state.expiry == 50 * ns, renew(50 * ns)},
    late, all {delivered(state), markStopped}, settleCut, mismatch, reopen,
    all {state.mode == "race", any {cancelPending, lose, cancel, reconcile}},
    all {state.stage == "stopped" and state.pin != noPin, settle("current", 49 * ns, "commit")},
    all {state.warning and (state.stage == "running" or state.stage == "stopped"),
      settle("current", 51 * ns, "report")}
  }

  val safe = and {
    state.attempts <= 1, state.entries <= state.attempts, state.owner != 0 iff state.attempts == 1,
    state.ordinal <= state.entries, state.accepted <= state.entries, state.publications <= 1,
    state.version == 1 + state.attempts + state.publications + (if (state.ownerLoss) 1 else 0),
    state.fence == state.version - 1, state.known iff (state.wallSound and state.tickSound),
    state.wallSound implies state.elapsed >= floorMs(state.wall),
    state.tickSound implies state.elapsed >= floorMs(state.tick),
    state.pin != noPin implies state.pin.ordinal == state.ordinal,
    state.outcome.failure == "stalled" implies state.stopped and state.pin.cause == "idle",
    state.outcome.failure == "stalled" and state.actionName == "askDirector" implies
      state.outcome == outcome("Failed", "needsDecision", "stalled", 1, 0),
    state.outcome.failure == "stalled" and state.actionName == "fail" implies
      state.outcome == outcome("Failed", "failed", "stalled", 1, 1),
    state.outcome.failure == "budgetExceeded" and state.outcome.status == "Failed" implies
      state.stopped and state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1),
    state.ownerLoss implies state.publications == 0 and state.outcome == noOutcome,
    reply.disposition == "Rolled_Back" implies state.publications == 0,
    input.op == "late" implies state.accepted == 0 and reply.disposition == "Refused",
    state.warning and state.mode != "hard" implies state.outcome.state != "succeeded",
    state.stage == "queued" implies state.entries == 0 and state.pin == noPin and not(state.stopped),
    state.outcome.status == "Completed" implies state.stopped and state.accepted == 1 and state.pin == noPin,
    (state.outcome.status == "Completed" and state.outcome.state == "failed") implies
      state.outcome == outcome("Completed", "failed", "", 0, 1),
  }
  val noLast = not(input.op == "admit" and input.actor != state.owner and state.attempts == 1)
  val noIdle = not(state.mode == "clock" and state.pin.cause == "idle" and state.pin.at == 50 * ns)
  val noLate = not(input.op == "late" and state.pin != noPin and reply.refusal == "Interrupted")
  val noAction = not(state.outcome == outcome("Failed", "needsDecision", "stalled", 1, 0))
  val noCut = not(input.cut == "lost_reply" and reply.disposition == "Unknown" and state.publications == 1)

  run last_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(admit(2))
    .expect(not(noLast) and safe).then(deliver(1)).expect(state.entries == 1 and safe)
  run last_reverse_run = init.then(configure("clock", "fail", false, true)).then(admit(2)).then(admit(1))
    .expect(not(noLast) and safe).then(deliver(2)).expect(state.entries == 1 and safe)
  run idle_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 50 * ns, 50 * ns, 0)).expect(not(noIdle) and safe)
  run lease_equality_run = init.then(configure("clock", "fail", false, true)).then(admit(1))
    .then(renew(50 * ns)).expect(reply.refusal == "Lease_Lost" and safe)
  run progress_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(state.pin == noPin and state.ordinal == 1 and state.elapsed == 50 and state.idle == 1 and safe)
  run wall_regresses_run = init.then(configure("clock", "fail", false, false)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 48 * ns, 49 * ns + 999999, 50))
    .expect(not(state.known) and state.elapsed == 50 and state.idle == 49 and safe)
  run tick_regresses_run = init.then(configure("clock", "fail", false, false)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 49 * ns + 999999, 48 * ns, 50))
    .expect(not(state.known) and state.elapsed == 50 and state.idle == 49 and safe)
  run nested_run = init.then(configure("nested", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("nested", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 51 * ns, 51 * ns, 0)).expect(state.ordinal == 1 and state.idle == 2 and safe)
  run late_run = init.then(configure("idle", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(late).expect(not(noLate))
    .then(settle("none", 50 * ns, "commit")).expect(reply.refusal == "Not_Terminal")
    .then(settle("current", 50 * ns, "commit"))
    .expect(reply == refused("Registration_Unverified") and state.publications == 0 and not(state.stopped) and safe)
    .then(markStopped).then(reopen)
    .then(settle("ordinal", 50 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("session", 50 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("attempt", 50 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("fence", 50 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("pin", 50 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("prefix", 50 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("current", 49 * ns, "commit")).expect(reply.refusal == "Guard_Evidence_Unavailable")
    .then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "stalled", 1, 1) and safe)
  run overtaken_run = init.then(configure("overtaken", "fail", false, true)).then(admit(1)).then(deliver(1))
    .expect(reply == acknowledged("Delivered") and state.entries == 0 and safe)
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(reply == acknowledged("Interrupted") and state.pin.cause == "idle" and state.pin.ordinal == 0 and safe)
    .then(markStopped)
    .then(settle("current", 51 * ns, "commit"))
    .expect(state.entries == 0 and state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run action_run = init.then(configure("idle", "askDirector", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped)
    .then(settle("current", 50 * ns, "commit")).expect(not(noAction) and safe)
  run warn_run = init.then(configure("idle", "warn", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(settle("current", 50 * ns, "commit"))
    .expect(reply.refusal == "Not_Terminal" and state.warning and safe)
    .then(checkpoint("progress", 51 * ns, 51 * ns, 0))
    .then(settle("current", 51 * ns, "report"))
    .expect(reply == refused("Registration_Unverified") and state.publications == 0 and state.warning and safe)
    .then(markStopped)
    .then(settle("current", 51 * ns, "report"))
    .expect(state.ordinal == 1 and state.warning and state.accepted == 1 and state.publications == 1 and
      state.outcome == outcome("Completed", "needsDecision", "", 0, 0) and safe)
  run idle_fail_false_run = init.then(configure("idle", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "stalled", 1, 1) and safe)
  run idle_fail_true_run = init.then(configure("idle", "fail", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "stalled", 1, 1) and safe)
  run idle_warn_false_run = init.then(configure("idle", "warn", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .then(settle("current", 50 * ns, "commit")).expect(state.warning and reply.refusal == "Not_Terminal" and safe)
  run idle_warn_true_run = init.then(configure("idle", "warn", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .then(settle("current", 50 * ns, "commit")).expect(state.warning and reply.refusal == "Not_Terminal" and safe)
  run idle_askdirector_false_run = init.then(configure("idle", "askDirector", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "needsDecision", "stalled", 1, 0) and safe)
  run idle_askdirector_true_run = init.then(configure("idle", "askDirector", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "needsDecision", "stalled", 1, 0) and safe)
  run hard_fail_false_run = init.then(configure("hard", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run hard_fail_true_run = init.then(configure("hard", "fail", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run hard_warn_false_run = init.then(configure("hard", "warn", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run hard_warn_true_run = init.then(configure("hard", "warn", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run hard_askdirector_false_run = init.then(configure("hard", "askDirector", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run hard_askdirector_true_run = init.then(configure("hard", "askDirector", true, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run report_run = init.then(configure("report", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 49 * ns, 49 * ns, 0)).then(markStoppedAt(50 * ns))
    .then(settle("current", 50 * ns, "commit"))
    .expect(state.accepted == 1 and state.publications == 1 and
      state.outcome == outcome("Completed", "failed", "", 0, 1) and safe)
  run checkpoint_before_delivery_run = init.then(configure("hard", "fail", false, true)).then(admit(1))
    .then(deliver(2))
    .expect(reply == refused("Registration_Unverified") and state.stage == "queued" and state.owner == 1 and safe)
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(reply == refused("Registration_Unverified") and state.stage == "queued" and
      state.elapsed == 0 and not(state.polled) and safe)
    .then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .expect(reply == refused("Registration_Unverified") and state.ordinal == 0 and state.anchorWall == 0 and safe)
    .then(deliver(1)).then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(reply == acknowledged("Interrupted") and state.pin.cause == "hard" and safe)
  run stop_before_delivery_run = init.then(configure("report", "fail", false, true)).then(admit(1))
    .then(markStopped)
    .expect(reply == refused("Lease_Lost") and state.stage == "queued" and not(state.stopped) and safe)
    .then(deliver(1)).then(markStopped)
    .expect(reply == acknowledged("Stopped") and state.stage == "stopped" and state.publications == 0 and safe)
  run report_before_stop_run = init.then(configure("report", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(settle("current", 50 * ns, "commit"))
    .expect(reply == refused("Registration_Unverified") and state.stage == "running" and state.pending and
      state.accepted == 0 and state.publications == 0 and state.outcome == noOutcome and safe)
    .then(markStoppedAt(50 * ns)).then(settle("current", 50 * ns, "commit"))
    .expect(reply == acknowledged("Committed") and state.accepted == 1 and state.publications == 1 and
      state.outcome == outcome("Completed", "failed", "", 0, 1) and safe)
  run cut_run = init.then(configure("hard", "warn", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped)
    .then(settle("current", 50 * ns, "rollback")).expect(state.publications == 0 and state.stopped and safe)
    .then(settle("current", 50 * ns, "lost_reply")).expect(not(noCut) and safe)
    .then(reopen).then(reopen).expect(state.publications == 1 and safe)
  run cancel_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(cancelPending)
    .then(settle("current", 50 * ns, "commit")).expect(reply.refusal == "Cancellation_Pending")
    .then(cancel).expect(state.outcome.state == "cancelled" and safe)
  run cancel_before_stop_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(cancelPending)
    .then(markStopped).expect(reply.refusal == "Cancellation_Pending" and not(state.stopped))
    .then(cancel).expect(state.outcome.state == "cancelled" and safe)
  run loss_before_progress_run = init.then(configure("race", "fail", false, true)).then(admit(1))
    .then(deliver(1)).then(lose).then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .expect(reply.refusal == "Lease_Lost" and state.ordinal == 0).then(reconcile)
    .expect(state.ownerLoss and state.publications == 0 and safe)
  run warn_progress_run = init.then(configure("idle", "warn", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(checkpoint("progress", 51 * ns, 51 * ns, 0))
    .expect(state.warning and state.ordinal == 1 and state.idle == 0 and safe)
  run owner_loss_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(cancelPending).then(lose)
    .then(settle("current", 50 * ns, "commit")).expect(reply.refusal == "Lease_Lost")
    .then(reconcile).then(reopen).expect(state.ownerLoss and state.publications == 0 and safe)
}
