module Interrupt {
  type Input = { op: str, actor: int, mode: str, actionName: str, escalation: bool,
    localBackend: bool, wall: int, tick: int, stored: int, binding: str, cut: str }
  type Pin = { cause: str, ordinal: int, wall: int, idle: int, at: int }
  type Outcome = { status: str, state: str, failure: str, exitCode: int, stops: int }
  type World = { mode: str, actionName: str, escalation: bool, localBackend: bool,
    stage: str, owner: int, attempts: int, entries: int, version: int, fence: int,
    ordinal: int, pending: bool, cancelled: bool, lost: bool, expiry: int, ttl: int,
    wall: int, tick: int, anchorWall: int, anchorTick: int, pollWall: int, pollTick: int, polled: bool,
    wallSound: bool, tickSound: bool, elapsed: int, idle: int, known: bool, rawElapsed: int,
    guardFailure: str, guardStop: str, guardInterrupted: bool, renewedTick: int,
    confirmedElapsed: int, confirmedIdle: int, confirmedKnown: bool,
    warning: bool, pin: Pin, stopped: bool, accepted: int, publications: int,
    ownerLoss: bool, outcome: Outcome, processAbsent: bool }
  type Host = { called: bool, sampled: bool, due: bool, status: str,
    selector: bool, signalStopped: bool, heartbeat: bool, heartbeatRefusal: str,
    ownershipChecked: bool }
  type Writer = { requested: bool, calls: int, disposition: str, refusal: str,
    completed: bool, committedProgress: int, committedPin: bool, committedWarning: bool,
    elapsed: int, idle: int, known: bool, effectiveElapsed: int, effectiveIdle: int,
    effectiveKnown: bool }
  type Scan = { at: int, completed: bool, count: int, exactOwner: bool, unchanged: bool }
  type ApplyResult = { invoked: bool, disposition: str, refusal: str, fenceDelta: int,
    leaseFenced: bool, claimReleased: bool }
  type Reply = { disposition: str, refusal: str, scan: Scan, applyResult: ApplyResult,
    host: Host, writer: Writer, writerRefusal: str }
  type Custody = { phase: str, exact: bool, expired: bool, root: bool, suspended: bool,
    uncertain: bool, outcomePresent: bool, successor: bool, cancellation: bool,
    foreground: bool, process: str, tree: bool, prefix: bool }
  type Before = { expiry: int, ordinal: int, anchorWall: int, anchorTick: int,
    pollWall: int, pollTick: int, polled: bool, wall: int, tick: int, elapsed: int, idle: int,
    wallSound: bool, tickSound: bool, version: int, fence: int, stage: str,
    cancelled: bool, lost: bool, sameImage: bool,
    confirmedElapsed: int, confirmedIdle: int, confirmedKnown: bool }
  var input: Input
  var state: World
  var reply: Reply
  // Retain only the pre-event facts used by transition invariants.
  var before: Before

  pure val ns = 1000000
  pure val noPin: Pin = {cause: "", ordinal: 0, wall: 0, idle: 0, at: 0}
  pure val noOutcome: Outcome = {status: "", state: "", failure: "", exitCode: 0, stops: 0}
  pure val initial: World = {
    mode: "", actionName: "", escalation: false, localBackend: false,
    stage: "init", owner: 0, attempts: 0, entries: 0, version: 1, fence: 0,
    ordinal: 0, pending: false, cancelled: false, lost: false, expiry: 0, ttl: 0,
    wall: 0, tick: 0, anchorWall: 0, anchorTick: 0, pollWall: 0, pollTick: 0, polled: false,
    wallSound: true, tickSound: true, elapsed: 0, idle: 0, known: true, rawElapsed: 0,
    guardFailure: "", guardStop: "", guardInterrupted: false, renewedTick: 0,
    confirmedElapsed: 0, confirmedIdle: 0, confirmedKnown: false,
    warning: false, pin: noPin, stopped: false, accepted: 0, publications: 0,
    ownerLoss: false, outcome: noOutcome, processAbsent: false
  }
  pure val noHost: Host = {called: false, sampled: false, due: false, status: "",
    selector: false, signalStopped: false, heartbeat: false, heartbeatRefusal: "", ownershipChecked: false}
  pure val noWriter: Writer = {requested: false, calls: 0, disposition: "", refusal: "",
    completed: false, committedProgress: 0, committedPin: false, committedWarning: false,
    elapsed: 0, idle: 0, known: false, effectiveElapsed: 0, effectiveIdle: 0, effectiveKnown: false}
  pure val noScan: Scan = {at: 0, completed: false, count: 0, exactOwner: false, unchanged: false}
  pure val noApply: ApplyResult = {invoked: false, disposition: "", refusal: "", fenceDelta: 0,
    leaseFenced: false, claimReleased: false}
  pure val none: Reply = {disposition: "", refusal: "", scan: noScan, applyResult: noApply,
    host: noHost, writer: noWriter, writerRefusal: ""}
  pure def snapshot(s: World, postState: World): Before = {
    expiry: s.expiry, ordinal: s.ordinal, anchorWall: s.anchorWall, anchorTick: s.anchorTick,
    pollWall: s.pollWall, pollTick: s.pollTick, polled: s.polled, wall: s.wall, tick: s.tick,
    elapsed: s.rawElapsed, idle: s.idle, wallSound: s.wallSound, tickSound: s.tickSound,
    version: s.version, fence: s.fence,
    stage: s.stage, cancelled: s.cancelled, lost: s.lost, sameImage: s == postState,
    confirmedElapsed: s.confirmedElapsed, confirmedIdle: s.confirmedIdle, confirmedKnown: s.confirmedKnown
  }
  pure val noBefore = snapshot(initial, initial)
  pure val in0: Input = {op: "init", actor: 0, mode: "", actionName: "", escalation: false,
    localBackend: false, wall: 0, tick: 0, stored: 0, binding: "", cut: ""}
  pure def outcome(status: str, dest: str, failure: str, exitCode: int, stops: int): Outcome =
    {status: status, state: dest, failure: failure, exitCode: exitCode, stops: stops}
  pure def refused(reason: str): Reply = { ...none, disposition: "Refused", refusal: reason }
  pure def acknowledged(name: str): Reply = { ...none, disposition: name }
  pure def max2(a: int, b: int): int = if (a > b) a else b
  pure def floorMs(delta: int): int = if (delta < 0) 0 else delta / ns
  pure def ownsAttempt(s: World): bool = Set("queued", "running", "latched", "stopped").contains(s.stage)
  // A running or latched model stage still has delivered registration.
  pure def delivered(s: World): bool = s.stage == "running" or s.stage == "latched"
  pure def leaseStop(s: World, now: int): str =
    if (s.lost or now >= s.expiry) "Lease_Lost" else if (s.cancelled) "Cancellation_Pending" else ""
  pure def duration(mode: str): int = if (mode == "clock") 50 * ns else 100 * ns
  // Relative fixture times are at most 100 ms, with a positive bounded TTL.
  pure def deadlineValid(at: int, ttl: int): bool =
    at >= 0 and at <= 100 * ns and ttl > 0 and at <= 9223372036854775807 - ttl
  pure def hardLimit(s: World): int =
    if (s.mode == "hard" or s.mode == "report") 50 else if (s.mode == "overtaken") 51 else 100
  pure def cause(s: World, elapsed: int, idle: int): str =
    if (elapsed >= hardLimit(s)) "hard"
    else if (s.localBackend and idle >= 50) "idle" else ""
  pure def sample(s: World, wall: int, tick: int): World = {
    val w = s.wallSound and wall >= s.wall and wall >= s.anchorWall
    val t = s.tickSound and tick >= s.tick and tick >= s.anchorTick
    val lower = max2(s.rawElapsed, max2(if (w) floorMs(wall) else 0, if (t) floorMs(tick) else 0))
    val idle = max2(s.idle, max2(if (w) floorMs(wall - s.anchorWall) else 0,
      if (t) floorMs(tick - s.anchorTick) else 0))
    { ...s, wall: wall, tick: tick, wallSound: w, tickSound: t,
      rawElapsed: lower, elapsed: max2(s.elapsed, lower), idle: idle, known: w and t }
  }
  pure def monitorInterval(configured: int, hardEnabled: bool): int = {
    val interval = if (configured == 0) 10 else configured
    if (hardEnabled and interval > 10) 10 else interval
  }
  pure def pollDue(s: World, m: World): bool =
    not(s.polled) or not(m.known) or m.wall < s.pollWall or m.tick < s.pollTick or
      max2(floorMs(m.wall - s.pollWall), floorMs(m.tick - s.pollTick)) >= monitorInterval(10, true)
  pure def writeOutcome(s: World, out: Outcome, accepted: int): World =
    { ...s, stage: "closed", outcome: out, accepted: accepted, publications: 1,
      version: s.version + 1, fence: s.fence + 1, pending: false }
  pure def interruptOutcome(s: World, wall: int): Outcome =
    if (max2(s.pin.wall, floorMs(wall)) >= hardLimit(s))
      outcome("Failed", "failed", "budgetExceeded", 1, 1)
    else if (s.actionName == "fail") outcome("Failed", "failed", "stalled", 1, 1)
    else outcome("Failed", "needsDecision", "stalled", 1, 0)

  action init = all { input' = in0, state' = initial, reply' = none, before' = noBefore }
  action apply(i: Input, s: World, r: Reply): bool = all {
    input' = i, state' = s, reply' = r,
    before' = if (Set("deliver", "renew", "sample", "progress", "nested", "force", "selector",
      "writer", "late", "reconcile", "reopen").contains(i.op)) snapshot(state, s) else noBefore
  }
  action configure(mode: str, act: str, escalation: bool, localBackend: bool): bool =
    all {state.stage == "init", apply({ ...in0, op: "configure", mode: mode, actionName: act,
      escalation: escalation, localBackend: localBackend }, { ...initial, stage: "ready",
      mode: mode, actionName: act, escalation: escalation, localBackend: localBackend }, none)}
  action admit(actor: int): bool = all {state.stage == "ready" or state.stage == "queued",
    apply({ ...in0, op: "admit", actor: actor },
      if (state.attempts == 0) { ...state, stage: "queued", owner: actor, attempts: 1,
        version: 2, fence: 1, ttl: duration(state.mode), expiry: duration(state.mode) } else state,
      if (state.attempts == 0) acknowledged("Admitted") else refused("Attempt_Busy"))}
  action deliverAt(actor: int, at: int): bool = {
    val lease = leaseStop(state, at)
    val refusal = if (state.owner != actor or state.lost) "Registration_Unverified"
      else if (lease != "") lease else if (not(deadlineValid(at, state.ttl))) "invalid task lease policy" else ""
    // The overtaken fixture samples at the pre-entry boundary after delivery.
    val enters = state.mode != "overtaken"
    all {state.stage == "queued",
      apply({ ...in0, op: "deliver", actor: actor, wall: at },
      if (refusal == "") { ...state, stage: "running", expiry: at + state.ttl, renewedTick: at,
        entries: if (enters) 1 else 0, pending: enters } else state,
      if (refusal == "") acknowledged("Delivered") else refused(refusal))}
  }
  action deliver(actor: int): bool = deliverAt(actor, state.wall)
  action renewAt(at: int, wrongTtl: bool): bool = {
    val refusal = if (wrongTtl or not(deadlineValid(at, state.ttl))) "invalid task lease policy"
      else if (state.stage == "stopped") "Lease_Lost" else leaseStop(state, at)
    all {ownsAttempt(state), apply({ ...in0, op: "renew", wall: at, binding: if (wrongTtl) "ttl51" else "" },
      if (refusal == "") { ...state, expiry: at + state.ttl, renewedTick: at } else state,
      if (refusal == "") acknowledged("Renewed") else refused(refusal))}
  }
  action renew(at: int): bool = renewAt(at, false)
  action checkBoundary(op: str, wall: int, tick: int, stored: int, path: str): bool = {
    val selector = op == "selector"
    val writing = op == "progress" or op == "nested"
    // Queued fixtures and adverse writes with withdrawn credentials call the
    // writer explicitly. They do not start or resume the host sampler.
    val hostCall = op != "writer" and state.stage != "queued" and not(state.lost and writing)
    val signal = selector and path == "signal"
    val sinceRenewal = tick - state.renewedTick
    val selectorExpired = selector and (sinceRenewal < 0 or sinceRenewal >= state.ttl)
    val heartbeat = selector and not(signal or selectorExpired) and state.guardStop == "" and sinceRenewal >= 10 * ns
    val lease = leaseStop(state, wall)
    val heartbeatRefusal = if (heartbeat) lease else ""
    val base = if (heartbeat and heartbeatRefusal == "")
      { ...state, expiry: wall + state.ttl, renewedTick: tick } else state
    val stop = if (state.guardStop != "") state.guardStop
      else if (signal) "Interrupted" else if (selectorExpired) "Lease_Lost" else heartbeatRefusal
    val sampled = hostCall and stop == "" and state.guardFailure == ""
    val m = if (sampled or not(hostCall)) sample(base, wall, tick) else base
    val due = sampled and (not(op == "sample" or selector) or pollDue(base, m))
    val called = not(hostCall) or due
    val writerLease = leaseStop(base, wall)
    val refusal = if (not(called)) "" else if (writerLease != "") writerLease
      else if (not(delivered(base))) "Registration_Unverified"
      else if (writing and wall < base.anchorWall) "Progress_Changed" else ""
    val completed = called and refusal == ""
    // Stored elapsed is an abstract independent bound. Its composition
    // with real persisted anchors is an open replay obligation.
    val elapsed = max2(max2(m.rawElapsed, stored), floorMs(wall))
    val idle = max2(m.idle, floorMs(wall - base.anchorWall))
    val known = m.known and wall >= base.anchorWall
    val why = if (completed) cause(base, elapsed, idle) else ""
    val warned = why == "idle" and base.actionName == "warn"
    val pinned = why != "" and not(warned)
    val advanced = completed and writing and not(pinned)
    val measured = if (sampled) m else base
    val confirmed = if (completed and hostCall)
      { ...measured, elapsed: max2(measured.elapsed, elapsed),
        pollWall: wall, pollTick: tick, polled: true, confirmedElapsed: m.rawElapsed,
        confirmedIdle: m.idle, confirmedKnown: m.known }
      else if (hostCall and refusal != "")
        { ...measured, guardFailure: "task guard checkpoint could not be confirmed",
          guardStop: if (Set("Lease_Lost", "Cancellation_Pending").contains(refusal)) refusal else "" }
      else if (selector and stop != "") { ...measured, guardStop: stop }
      else measured
    val nextValue = if (pinned)
      { ...confirmed, stage: "latched", guardInterrupted: hostCall or base.guardInterrupted,
        pin: {cause: why, ordinal: base.ordinal, wall: m.rawElapsed, idle: m.idle, at: wall} }
      else if (advanced)
        { ...confirmed, ordinal: base.ordinal + 1, anchorWall: wall, anchorTick: tick, idle: 0,
          warning: base.warning or warned }
      else if (warned) { ...confirmed, warning: true } else confirmed
    val result = if (refusal != "") refused(refusal)
      else if (stop != "") refused(stop)
      else if (hostCall and not(sampled)) refused("Guard_Evidence_Unavailable")
      else if (pinned) acknowledged("Interrupted") else acknowledged("Checked")
    val host = if (hostCall) {called: true, sampled: sampled, due: due, status: result.disposition,
      selector: selector, signalStopped: signal and state.guardStop == "",
      heartbeat: heartbeat, heartbeatRefusal: heartbeatRefusal, ownershipChecked: heartbeat or due} else noHost
    val writer = {
      requested: true, calls: if (called) 1 else 0,
      disposition: if (called) result.disposition else "", refusal: refusal, completed: completed,
      committedProgress: if (advanced) 1 else 0, committedPin: pinned,
      committedWarning: warned and not(base.warning), elapsed: if (completed) m.rawElapsed else 0,
      idle: if (completed) m.idle else 0, known: completed and m.known,
      effectiveElapsed: if (completed) elapsed else 0, effectiveIdle: if (completed) idle else 0,
      effectiveKnown: completed and known
    }
    all {Set("queued", "running").contains(state.stage),
      if (writing) state.ordinal == 0 and (state.stage == "queued" or state.entries == 1) else true,
      apply({ ...in0, op: op, wall: wall, tick: tick, stored: stored, binding: path },
        nextValue, { ...result, host: host, writer: writer, writerRefusal: refusal })}
  }
  action checkpoint(op: str, wall: int, tick: int, stored: int): bool =
    checkBoundary(op, wall, tick, stored, "")
  action late: bool = {
    val lease = leaseStop(state, 51 * ns)
    val direct = if (state.stage == "stopped") "Lease_Lost"
      else if (lease != "") lease else "Guard_Evidence_Unavailable"
    val legacy = if (lease != "") lease else "Interrupted"
    val writer = refused(direct)
    all {state.pin != noPin and (state.stage == "latched" or state.stage == "stopped"),
      apply({ ...in0, op: "late", wall: 51 * ns }, state,
        { ...writer, refusal: if (state.stage == "stopped") direct else legacy,
          host: { ...noHost, called: true, status: "Interrupted" },
          writer: { ...noWriter, requested: true, calls: 1, disposition: writer.disposition, refusal: writer.refusal },
          writerRefusal: direct })}
  }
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
  pure def recoveryFacts(s: World, now: int): Custody = {
    phase: if (delivered(s)) "delivered" else s.stage,
    exact: s.owner != 0 and s.version == 2 and s.fence == 1,
    expired: now > s.expiry, root: s.entries == 1 or s.pin != noPin, suspended: false,
    uncertain: false, outcomePresent: s.outcome != noOutcome, successor: false, cancellation: s.cancelled,
    foreground: true, process: if (s.processAbsent) "absent" else "present",
    tree: true, prefix: s.ordinal == 1
  }
  pure def canFence(f: Custody): bool =
    f.exact and f.expired and f.root and not(f.suspended or f.uncertain or f.outcomePresent or f.successor or f.cancellation) and
      (f.phase == "stopped" or
        (f.phase == "delivered" and f.foreground and f.process == "absent" and f.tree and f.prefix))
  pure def rejectsMissingRecoveryFacts(f: Custody): bool = and {
    not(canFence({ ...f, exact: false })), not(canFence({ ...f, expired: false })),
    not(canFence({ ...f, root: false })), not(canFence({ ...f, suspended: true })),
    not(canFence({ ...f, uncertain: true })), not(canFence({ ...f, outcomePresent: true })),
    not(canFence({ ...f, successor: true })), not(canFence({ ...f, cancellation: true })),
    not(canFence({ ...f, phase: "queued" })),
    f.phase == "delivered" implies and {
      not(canFence({ ...f, foreground: false })), not(canFence({ ...f, process: "present" })),
      not(canFence({ ...f, process: "unknown" })), not(canFence({ ...f, tree: false })),
      not(canFence({ ...f, prefix: false })),
    },
  }
  action processAbsent: bool = all {
    state.mode == "race" and state.stage == "running" and state.lost and not(state.processAbsent),
    apply({ ...in0, op: "process_absent" }, { ...state, processAbsent: true }, acknowledged("Observed"))
  }
  action reconcile: bool = {
    val at = state.expiry + 2 * ns
    val found = ownsAttempt(state) and state.expiry < at
    val scan = {at: at, completed: true, count: if (found) 1 else 0,
      exactOwner: found and state.owner != 0, unchanged: true}
    val facts = recoveryFacts(state, at)
    val refusal = if (facts.cancellation) "Cancellation_Pending"
      else if (not(canFence(facts))) "Registration_Unverified" else ""
    val result = if (refusal == "") acknowledged("Fenced") else refused(refusal)
    val nextValue = if (scan.exactOwner and refusal == "") { ...state, stage: "orphaned", ownerLoss: true,
      pending: false, version: state.version + 1, fence: state.fence + 1 } else state
    all {ownsAttempt(state) and state.lost,
      apply({ ...in0, op: "reconcile" }, nextValue,
        { ...result, scan: scan,
          applyResult: {invoked: scan.exactOwner, disposition: result.disposition, refusal: result.refusal,
            fenceDelta: nextValue.fence - state.fence,
            leaseFenced: nextValue.ownerLoss, claimReleased: nextValue.ownerLoss} })}
  }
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
  action pollBoundary = {
    nondet at = Set(58999999, 59000000).oneOf()
    nondet wallAdvances = Set(false, true).oneOf()
    all {state.mode == "clock" and state.ordinal == 1 and state.expiry == 99 * ns,
      state.pollWall == 49 * ns and state.pollTick == 49 * ns,
      state.wall == 49 * ns and state.tick == 49 * ns,
      checkpoint("sample", if (wallAdvances) at else 49 * ns, if (wallAdvances) 49 * ns else at, 0)}
  }
  action unrenewedBoundary = all {
    state.mode == "clock" and state.stage == "running" and state.expiry == 50 * ns and state.pollWall == 49 * ns,
    any {
      checkpoint("writer", 50 * ns, 50 * ns, 0),
      checkBoundary("force", 50 * ns, 50 * ns, 0, "entry"),
      checkpoint("selector", 50 * ns, 50 * ns, 0),
    }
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
  action step = any {boot, chooseOwner, timed, regress, pollBoundary, unrenewedBoundary,
    all {state.mode == "clock" and state.expiry == 50 * ns, renew(49 * ns)},
    all {state.mode == "clock" and state.expiry == 50 * ns, renew(50 * ns)},
    all {state.mode == "clock" and state.expiry == 99 * ns, renew(99 * ns)},
    all {state.mode == "clock" and state.stage == "queued" and state.expiry == 99 * ns,
      deliverAt(state.owner, 49 * ns)},
    all {state.mode == "clock" and state.stage == "queued" and state.expiry == 50 * ns, renewAt(49 * ns, true)},
    late, all {delivered(state), markStopped}, settleCut, mismatch, reopen,
    all {state.mode == "race", any {cancelPending, lose, cancel, processAbsent, reconcile}},
    all {state.stage == "stopped" and state.pin != noPin, settle("current", 49 * ns, "commit")},
    all {state.warning and (state.stage == "running" or state.stage == "stopped"),
      settle("current", 51 * ns, "report")}
  }

  val refresh = input.op == "renew" or input.op == "deliver"
  val boundary = Set("sample", "progress", "nested", "force", "selector", "writer").contains(input.op)
  val pollUnchanged = state.pollWall == before.pollWall and state.pollTick == before.pollTick and
    state.polled == before.polled and state.confirmedElapsed == before.confirmedElapsed and
    state.confirmedIdle == before.confirmedIdle and state.confirmedKnown == before.confirmedKnown
  val prefixUnchanged = state.ordinal == before.ordinal and state.anchorWall == before.anchorWall and
    state.anchorTick == before.anchorTick
  val cadenceDue = not(before.polled) or not(state.wallSound and state.tickSound) or
    input.wall < before.pollWall or input.tick < before.pollTick or
    input.wall - before.pollWall >= 10000000 or input.tick - before.pollTick >= 10000000
  val safeRefresh = and {
    state.attempts == 0 implies state.ttl == 0,
    state.attempts == 1 implies state.ttl == (if (state.mode == "clock") 50000000 else 100000000),
    refresh implies (prefixUnchanged and pollUnchanged),
    (refresh and reply.disposition == "Refused") implies before.sameImage,
    (refresh and reply.disposition != "Refused") implies state.expiry - input.wall == state.ttl,
  }
  val safeBoundary = and {
    (boundary and not(reply.host.sampled and reply.writer.completed)) implies pollUnchanged,
    (boundary and reply.host.sampled and reply.writer.completed) implies
      (state.polled and state.pollWall == input.wall and state.pollTick == input.tick and
        state.confirmedElapsed == reply.writer.elapsed and state.confirmedIdle == reply.writer.idle and
        state.confirmedKnown == reply.writer.known),
    (boundary and reply.host.called) implies (reply.writer.calls == (if (reply.host.due) 1 else 0)),
    (boundary and reply.host.called) implies (reply.host.ownershipChecked == (reply.host.heartbeat or reply.writer.calls == 1)),
    (reply.host.sampled and (input.op == "sample" or input.op == "selector")) implies
      reply.host.due == cadenceDue,
    (reply.host.sampled and input.op != "sample" and input.op != "selector") implies reply.host.due,
    reply.host.sampled implies and {
      state.wall == input.wall, state.tick == input.tick,
      state.wallSound == (before.wallSound and input.wall >= before.wall and input.wall >= before.anchorWall),
      state.tickSound == (before.tickSound and input.tick >= before.tick and input.tick >= before.anchorTick),
      state.rawElapsed >= before.elapsed,
      reply.writer.committedProgress == 0 implies state.idle >= before.idle,
    },
    (boundary and reply.writer.committedProgress == 0) implies prefixUnchanged,
    (boundary and reply.writer.committedProgress == 1) implies
      (reply.writer.completed and state.ordinal == before.ordinal + 1 and state.idle == 0 and
        state.anchorWall == input.wall and state.anchorTick == input.tick),
    (boundary and reply.writer.refusal != "") implies
      (not(reply.writer.completed) and not(reply.writer.committedPin) and not(reply.writer.committedWarning)),
    (boundary and reply.writer.completed) implies and {
      reply.writer.effectiveElapsed >= reply.writer.elapsed,
      reply.writer.effectiveElapsed >= input.stored, reply.writer.effectiveIdle >= reply.writer.idle,
      reply.writer.effectiveKnown implies reply.writer.known,
      (reply.host.sampled and input.stored == 0 and state.wallSound) implies
        reply.writer.effectiveElapsed == reply.writer.elapsed,
      (reply.writer.effectiveElapsed >= hardLimit(state)) implies
        (reply.writer.committedPin and state.pin.cause == "hard"),
    },
    state.wallSound implies state.rawElapsed >= floorMs(state.wall),
    state.tickSound implies state.rawElapsed >= floorMs(state.tick),
  }
  val safeLate = (input.op == "late") implies and {
    before.sameImage, reply.host.status == "Interrupted",
    reply.writer.calls == 1, reply.writer.disposition == reply.disposition, reply.writer.refusal == reply.writerRefusal,
    (before.stage == "stopped" or before.lost or input.wall >= before.expiry) implies reply.writerRefusal == "Lease_Lost",
    (before.stage == "latched" and not(before.lost) and input.wall < before.expiry) implies
      (if (before.cancelled) reply.writerRefusal == "Cancellation_Pending"
        else reply.refusal == "Interrupted" and reply.writerRefusal == "Guard_Evidence_Unavailable"),
  }
  val safeRecovery = and {
    (input.op != "reconcile") implies (reply.scan == noScan and reply.applyResult == noApply),
    (input.op == "reopen") implies before.sameImage,
    (input.op == "reconcile") implies and {
      reply.scan.at - before.expiry == 2000000, reply.scan.completed, reply.scan.count == 1,
      reply.scan.exactOwner, reply.scan.unchanged, reply.applyResult.invoked,
      reply.applyResult.disposition == reply.disposition and reply.applyResult.refusal == reply.refusal,
      reply.applyResult.fenceDelta == state.fence - before.fence,
      before.cancelled implies reply.refusal == "Cancellation_Pending",
      (not(before.cancelled) and (before.stage == "queued" or
        (before.stage != "stopped" and (not(state.processAbsent) or before.ordinal == 0)))) implies
          reply.refusal == "Registration_Unverified",
      (reply.disposition == "Refused") implies
        (before.sameImage and not(reply.applyResult.leaseFenced or reply.applyResult.claimReleased)),
      (reply.disposition == "Fenced") implies and {
        before.lost, not(before.cancelled), before.stage == "stopped" or (state.processAbsent and before.ordinal == 1),
        state.stage == "orphaned", state.ownerLoss, state.publications == 0, state.outcome == noOutcome,
        state.version == before.version + 1, state.fence == before.fence + 1, not(state.pending),
        reply.applyResult.leaseFenced, reply.applyResult.claimReleased,
      },
    },
  }

  val safe = and {
    safeRefresh, safeBoundary, safeLate, safeRecovery,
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
  val noFixedRenewal = not(input.op == "renew" and reply.disposition == "Renewed" and state.mode == "clock" and
    input.wall == 49 * ns and state.expiry == 99 * ns)
  val noDeliveryRefresh = not(input.op == "deliver" and reply.disposition == "Delivered" and
    before.expiry == 99 * ns and input.wall == 0 and state.expiry == 50 * ns)
  val noSkippedPoll = not(input.op == "sample" and input.wall == 50 * ns and reply.host.sampled and
    not(reply.host.due) and reply.writer.calls == 0 and state.pollWall == 49 * ns)
  val noDuePoll = not(input.op == "sample" and (input.wall == 59 * ns or input.tick == 59 * ns) and
    reply.host.sampled and reply.host.due and reply.writer.calls == 1 and reply.writer.completed)
  val noStoredDominance = not(input.op == "sample" and input.stored == 50 and reply.writer.completed and
    reply.writer.elapsed == 49 and reply.writer.idle == 49 and reply.writer.effectiveElapsed == 50 and
    reply.writer.effectiveIdle == 49 and not(reply.writer.effectiveKnown))
  val noLiveLateRefusal = not(input.op == "late" and before.stage == "latched" and
    reply.host.status == "Interrupted" and reply.writerRefusal == "Guard_Evidence_Unavailable")
  val noStoppedLateRefusal = not(input.op == "late" and before.stage == "stopped" and reply.writerRefusal == "Lease_Lost")
  val noUnverifiedRefusal = not(input.op == "reconcile" and before.stage == "running" and
    reply.applyResult.refusal == "Registration_Unverified")
  val noCancelledRefusal = not(input.op == "reconcile" and before.stage == "stopped" and
    reply.applyResult.refusal == "Cancellation_Pending")
  val noStoppedFence = not(input.op == "reconcile" and before.stage == "stopped" and reply.applyResult.disposition == "Fenced")
  val noAbsentFence = not(input.op == "reconcile" and before.stage == "running" and state.processAbsent and
    reply.applyResult.disposition == "Fenced")

  run last_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(admit(2))
    .expect(not(noLast) and safe).then(deliver(1)).expect(state.entries == 1 and safe)
  run last_reverse_run = init.then(configure("clock", "fail", false, true)).then(admit(2)).then(admit(1))
    .expect(not(noLast) and safe).then(deliver(2)).expect(state.entries == 1 and safe)
  run idle_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).expect(not(noFixedRenewal) and safe)
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).expect(not(noIdle) and safe)
  run lease_equality_run = init.then(configure("clock", "fail", false, true)).then(admit(1))
    .then(renew(50 * ns)).expect(reply.refusal == "Lease_Lost" and safe)
  run progress_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(state.pin == noPin and state.ordinal == 1 and state.elapsed == 50 and state.idle == 1 and
      state.pollWall == 49 * ns and state.pollTick == 49 * ns and not(noSkippedPoll) and safe)
  run wall_regresses_run = init.then(configure("clock", "fail", false, false)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 48 * ns, 49 * ns + 999999, 50))
    .expect(not(state.wallSound) and state.tickSound and not(state.known) and state.elapsed == 50 and
      state.idle == 49 and not(noStoredDominance) and safe)
  run tick_regresses_run = init.then(configure("clock", "fail", false, false)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 49 * ns + 999999, 48 * ns, 50))
    .expect(state.wallSound and not(state.tickSound) and not(state.known) and state.elapsed == 50 and
      state.idle == 49 and not(noStoredDominance) and safe)
  run nested_run = init.then(configure("nested", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("nested", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 51 * ns, 51 * ns, 0))
    .expect(state.ordinal == 1 and state.idle == 2 and state.pollWall == 49 * ns and state.pollTick == 49 * ns and safe)
  run late_run = init.then(configure("idle", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(late).expect(not(noLate) and not(noLiveLateRefusal) and safe)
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
    .expect(reply.disposition == "Interrupted" and reply.writer.completed and
      state.pin.cause == "idle" and state.pin.ordinal == 0 and safe)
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
    .expect(reply.refusal == "Registration_Unverified" and reply.writer.calls == 1 and
      reply.writer.refusal == "Registration_Unverified" and state.stage == "queued" and
      state.elapsed == 0 and not(state.polled) and safe)
    .then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .expect(reply.refusal == "Registration_Unverified" and reply.writer.calls == 1 and
      reply.writer.refusal == "Registration_Unverified" and state.ordinal == 0 and state.anchorWall == 0 and safe)
    .then(deliver(1)).then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(reply.disposition == "Interrupted" and reply.writer.completed and state.pin.cause == "hard" and safe)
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
    .expect(not(noUnverifiedRefusal) and before.sameImage and state.pending and state.stage == "running" and
      not(state.ownerLoss) and state.publications == 0 and safe)
  run warn_progress_run = init.then(configure("idle", "warn", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(checkpoint("progress", 51 * ns, 51 * ns, 0))
    .expect(state.warning and state.ordinal == 1 and state.idle == 0 and safe)
  run owner_loss_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(cancelPending).then(lose)
    .then(settle("current", 50 * ns, "commit")).expect(reply.refusal == "Lease_Lost")
    .then(reconcile).expect(not(noCancelledRefusal) and before.sameImage and safe)
    .then(reopen).expect(before.sameImage and state.stopped and state.cancelled and state.pin != noPin and
      not(state.ownerLoss) and state.publications == 0 and safe)

  // Append after every original witness. The producer's sequence is part of the replay inventory.
  run queued_refresh_run = init.then(configure("clock", "fail", false, true)).then(admit(1))
    .then(deliverAt(1, 50 * ns)).expect(reply.refusal == "Lease_Lost" and safe)
    .then(renewAt(49 * ns, true)).expect(reply.refusal == "invalid task lease policy" and safe)
    .then(renew(49 * ns)).expect(not(noFixedRenewal) and state.stage == "queued" and safe)
    .then(deliver(1)).expect(not(noDeliveryRefresh) and safe)
    .then(renew(50 * ns)).expect(reply.refusal == "Lease_Lost" and safe)
  run renewed_equal_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).expect(not(noFixedRenewal) and safe)
    .then(renew(99 * ns)).expect(reply.refusal == "Lease_Lost" and state.expiry == 99 * ns and safe)
  run delivery_refresh_run = init.then(configure("clock", "fail", false, true)).then(admit(1))
    .then(renew(49 * ns)).then(deliverAt(1, 49 * ns)).expect(state.expiry == 99 * ns and safe)
    .then(renew(99 * ns)).expect(reply.refusal == "Lease_Lost" and safe)
  run poll_skip_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(not(noSkippedPoll) and state.pin == noPin and state.rawElapsed == 50 and state.idle == 50 and safe)
    .then(checkBoundary("force", 50 * ns, 50 * ns, 0, "return"))
    .expect(reply.writer.calls == 1 and reply.writer.completed and not(noIdle) and safe)
  run poll_due_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .expect(monitorInterval(0, true) == 10 and monitorInterval(11, true) == 10 and monitorInterval(11, false) == 11)
    .then(renew(49 * ns)).then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 58999999, 49 * ns, 0))
    .expect(reply.writer.calls == 0 and state.rawElapsed == 58 and state.idle == 9 and safe)
    .then(checkpoint("sample", 59000000, 49 * ns, 0))
    .expect(not(noDuePoll) and state.pollWall == 59000000 and state.pollTick == 49 * ns and safe)
  run tick_poll_due_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("progress", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 49 * ns, 58999999, 0))
    .expect(reply.writer.calls == 0 and state.rawElapsed == 58 and state.idle == 9 and safe)
    .then(checkpoint("sample", 49 * ns, 59000000, 0))
    .expect(not(noDuePoll) and state.pollWall == 49 * ns and state.pollTick == 59000000 and safe)
  run poll_expired_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 49 * ns, 49 * ns, 0)).then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(not(noSkippedPoll) and state.pin == noPin and safe)
    .then(checkpoint("selector", 50 * ns, 50 * ns, 0))
    .expect(reply.host.selector and not(reply.host.sampled or reply.host.heartbeat) and
      state.guardStop == "Lease_Lost" and reply.writer.calls == 0 and safe)
    .then(checkpoint("writer", 50 * ns, 50 * ns, 0))
    .expect(not(reply.host.called) and reply.writer.calls == 1 and reply.writer.refusal == "Lease_Lost" and before.sameImage and safe)
  run forced_expired_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkBoundary("force", 50 * ns, 50 * ns, 0, "entry"))
    .expect(reply.host.sampled and reply.writer.refusal == "Lease_Lost" and state.rawElapsed == 50 and
      state.confirmedElapsed == 49 and state.pollWall == 49 * ns and state.guardFailure != "" and safe)
    .then(checkpoint("sample", 51 * ns, 51 * ns, 0))
    .expect(not(reply.host.sampled) and reply.writer.calls == 0 and state.wall == 50 * ns and before.sameImage and safe)
  run selector_signal_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkBoundary("selector", 49 * ns, 49 * ns, 0, "signal"))
    .expect(reply.host.signalStopped and not(reply.host.sampled or reply.host.heartbeat) and
      state.guardStop == "Interrupted" and reply.writer.calls == 0 and safe)
  run selector_heartbeat_run = init.then(configure("clock", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("selector", 49 * ns, 49 * ns, 0))
    .expect(reply.host.heartbeat and reply.host.heartbeatRefusal == "" and state.expiry == 99 * ns and
      reply.writer.completed and state.ordinal == 0 and state.anchorWall == 0 and safe)
    .then(checkpoint("selector", 50 * ns, 50 * ns, 0))
    .expect(not(reply.host.heartbeat) and reply.host.sampled and reply.writer.calls == 0 and safe)
  run smaller_stored_run = init.then(configure("clock", "fail", false, false)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 49 * ns, 49 * ns, 0))
    .then(checkpoint("sample", 48 * ns, 49999999, 48))
    .expect(reply.writer.effectiveElapsed == 49 and reply.writer.effectiveIdle == 49 and not(state.known) and safe)
    .then(checkpoint("sample", 51 * ns, 51 * ns, 50))
    .expect(reply.writer.elapsed == 51 and reply.writer.effectiveElapsed == 51 and
      not(state.wallSound) and state.tickSound and not(state.known) and reply.writer.completed and safe)
  run hard_unknown_run = init.then(configure("hard", "warn", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 49 * ns, 49 * ns, 0)).then(checkpoint("sample", 48 * ns, 50 * ns, 0))
    .expect(state.rawElapsed == 50 and not(state.known) and state.pin.cause == "hard" and safe)
    .then(markStopped).then(settle("current", 50 * ns, "commit"))
    .expect(state.outcome == outcome("Failed", "failed", "budgetExceeded", 1, 1) and safe)
  run unmonitored_idle_run = init.then(configure("clock", "fail", false, false)).then(admit(1)).then(deliver(1))
    .then(renew(49 * ns)).then(checkpoint("sample", 50 * ns, 50 * ns, 0))
    .expect(state.idle == 50 and state.pin == noPin and reply.writer.completed and safe)
  run stopped_late_run = init.then(configure("idle", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(late)
    .expect(not(noStoppedLateRefusal) and state.accepted == 0 and safe)
  run late_precedence_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(cancelPending).then(late)
    .expect(reply.writerRefusal == "Cancellation_Pending" and safe)
    .then(lose).then(late).expect(reply.writerRefusal == "Lease_Lost" and safe)
  run queued_recovery_run = init.then(configure("race", "fail", false, true)).then(admit(1))
    .then(lose).then(reconcile).expect(reply.refusal == "Registration_Unverified" and state.stage == "queued" and safe)
  run latched_recovery_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(lose).then(reconcile)
    .expect(reply.refusal == "Registration_Unverified" and state.stage == "latched" and state.pin != noPin and safe)
  run present_prefix_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("progress", 49 * ns, 49 * ns, 0)).then(lose).then(reconcile)
    .expect(not(noUnverifiedRefusal) and state.ordinal == 1 and state.stage == "running" and safe)
  run stopped_fence_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("sample", 50 * ns, 50 * ns, 0)).then(markStopped).then(lose)
    .expect(not(canFence(recoveryFacts(state, state.expiry))) and
      rejectsMissingRecoveryFacts(recoveryFacts(state, state.expiry + 2 * ns)))
    .then(reconcile).expect(not(noStoppedFence) and state.ownerLoss and state.publications == 0 and safe)
    .then(reopen).then(reopen).expect(state.ownerLoss and state.outcome.stops == 0 and safe)
  run absent_fence_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(checkpoint("progress", 49 * ns, 49 * ns, 0)).then(lose).then(processAbsent)
    .expect(not(canFence(recoveryFacts(state, state.expiry))) and
      rejectsMissingRecoveryFacts(recoveryFacts(state, state.expiry + 2 * ns)))
    .then(reconcile).expect(not(noAbsentFence) and state.ownerLoss and state.publications == 0 and safe)
    .then(reopen).expect(state.ownerLoss and state.outcome.stops == 0 and safe)
  run absent_empty_recovery_run = init.then(configure("race", "fail", false, true)).then(admit(1)).then(deliver(1))
    .then(lose).then(processAbsent).then(reconcile)
    .expect(not(noUnverifiedRefusal) and state.processAbsent and state.ordinal == 0 and state.pending and safe)
}
