// Quint model of the Noko adapter's pure machine (design.md sections 5 to 8).
//
// Written from the design, independently of machine.odin. One operation per
// step; the post-state records the operation and all of its inputs (`inp`) and
// every observable the replay compares. `reason` is "Pending" until Done.
//
// Enumerations are strings spelled like the Odin enum members, so the replay
// compares names. `rq` abstracts one admission request: every field is 0 (or
// false) for a valid request and a small code for one violated check of section 5.
//
// Out of model scope: the u32 saturation of counters (Lean satInc and the Odin
// unit tests cover it), allocation, the driver and the clock themselves, the
// Miko core, and the flags that depend on driver error details
// (unknown_outcome, retry_safe). Those are tested in Odin with scripted drivers.
module adapter {
  // ---------------------------------------------------------------------
  // Types
  // ---------------------------------------------------------------------

  // One admission request. route: 0 Unspecified, 1 Claude_Code, 2 out of range.
  // perm/grant: 0 Unspecified, 1 Deny_All, 2 out of range. tools: 0 NoTools.
  // prompt: 0 ok, 1 ASCII blank, 2 Unicode blank, 3 NUL. env: 0 ok,
  // 1 disallowed name, 2 duplicate name, 3 HOME not absolute.
  type Rq = {
    drv: int, id: int, mismatch: int, route: int, perm: int, grant: int,
    tools: int, feat: int, prompt: int, model: int, exe: int, wd: int,
    env: int, lim: int, cancel: bool
  }

  type Core = { err: str, attempts: int, stop: str, bytes: int, cap: int, utf8: bool }

  type Inp = {
    op: str, rq: Rq, authIn: str, maxB: int, maxE: int,
    kind: str, flag: bool, evKind: str, evBytes: int, core: Core
  }

  type S = {
    phase: str, cause: str, auth: str, admission: str,
    admitted: bool, held: bool, everHeld: bool, opened: bool, promptOk: bool,
    closeRan: bool, violation: bool, innerErr: str, closeErr: str,
    coreErr: str, attempts: int, stop: str, resBytes: int, resCap: int, resUtf8: bool,
    reason: str,
    faults: int, opens: int, prompts: int, closes: int, events: int, late: int,
    delivered: int, bytes: int, maxBytes: int, maxEvents: int
  }

  // ---------------------------------------------------------------------
  // Constants
  // ---------------------------------------------------------------------

  val KINDS: Set[str] = Set(
    "None", "UnsupportedProtocolVersion", "EnvNotProvided", "EnvConflict", "InvalidParams",
    "UnsupportedCapability", "InterruptUnsupported", "Cancelled", "CloseTimeout", "Process",
    "Transport", "Codex", "Protocol", "Internal", "OutOfMemory", "EmptyResponse"
  )
  val EV_KINDS: Set[str] = Set(
    "TextDelta", "ThinkingDelta", "ResponseSnapshot", "Warning", "Usage", "PermissionDenied"
  )
  val STOPS: Set[str] = Set("Absent", "Completed", "Truncated", "Refused", "Tool", "Unrecognized")
  val ALL9: Set[str] = Set(
    "Admitted", "Opened", "Prompt_Ok", "Closed_Ok", "Core_Ok", "Stop_Ok", "Result_Ok",
    "No_Violation", "No_Cause"
  )

  val KIND_REASON: str -> str = Map(
    "None" -> "Contract_Violation",
    "UnsupportedProtocolVersion" -> "Driver_Rejected",
    "InvalidParams" -> "Driver_Rejected",
    "EnvNotProvided" -> "Driver_Rejected",
    "EnvConflict" -> "Driver_Rejected",
    "UnsupportedCapability" -> "Capability_Blocked",
    "InterruptUnsupported" -> "Capability_Blocked",
    "Cancelled" -> "Driver_Cancelled",
    "CloseTimeout" -> "Cleanup_Failed",
    "Process" -> "Process_Failed",
    "Transport" -> "Transport_Failed",
    "Codex" -> "Protocol_Failed",
    "Protocol" -> "Protocol_Failed",
    "Internal" -> "Driver_Internal",
    "OutOfMemory" -> "Out_Of_Memory",
    "EmptyResponse" -> "Empty_Response"
  )

  val CAUSE_REASON: str -> str = Map(
    "None" -> "Contract_Violation",
    "Host_Cancel" -> "Cancelled",
    "Sink_Closed" -> "Sink_Closed",
    "Deadline" -> "Timed_Out",
    "Output_Limit" -> "Output_Exceeded",
    "Event_Limit" -> "Output_Exceeded",
    "Permission_Denied" -> "Permission_Denied"
  )

  val STOP_REASON: str -> str = Map(
    "Completed" -> "Contract_Violation",
    "Truncated" -> "Truncated",
    "Refused" -> "Refused",
    "Tool" -> "Tool_Stop",
    "Absent" -> "Unverified",
    "Unrecognized" -> "Unverified"
  )

  val RQ_OK: Rq = {
    drv: 0, id: 0, mismatch: 0, route: 1, perm: 1, grant: 1, tools: 0, feat: 0,
    prompt: 0, model: 0, exe: 0, wd: 0, env: 0, lim: 0, cancel: false
  }

  // One request per refusal of section 5, plus a valid one.
  val RQS: Set[Rq] = Set(
    RQ_OK,
    { ...RQ_OK, drv: 1 },
    { ...RQ_OK, id: 1 },
    { ...RQ_OK, mismatch: 1 },
    { ...RQ_OK, route: 0 },
    { ...RQ_OK, route: 2 },
    { ...RQ_OK, perm: 0 },
    { ...RQ_OK, grant: 0 },
    { ...RQ_OK, perm: 2, grant: 2 },
    { ...RQ_OK, perm: 1, grant: 1, tools: 1 },
    { ...RQ_OK, feat: 1 },
    { ...RQ_OK, prompt: 2 },
    { ...RQ_OK, model: 1 },
    { ...RQ_OK, exe: 1 },
    { ...RQ_OK, wd: 1 },
    { ...RQ_OK, env: 1 },
    { ...RQ_OK, env: 2 },
    { ...RQ_OK, lim: 1 },
    { ...RQ_OK, cancel: true }
  )

  val CORE_OK: Core = { err: "None", attempts: 1, stop: "Completed", bytes: 5, cap: 100, utf8: true }
  val CORE_ZERO: Core = { err: "None", attempts: 0, stop: "Absent", bytes: 0, cap: 0, utf8: false }

  // ---------------------------------------------------------------------
  // Pure helpers
  // ---------------------------------------------------------------------

  pure def sinc(c: int): int = if (c < 4294967295) c + 1 else c

  // Section 5, checks 3 to 18, first failure decides.
  pure def preflightOf(q: Rq): str =
    if (q.drv != 0) "Invalid_Driver"
    else if (q.id != 0) "Invalid_Identity"
    else if (q.mismatch != 0) "Authorization_Mismatch"
    else if (q.route != 1) "Unsupported_Route"
    else if (q.perm == 0 or q.grant == 0) "Permission_Required"
    else if (q.perm != 1 or q.perm > q.grant) "Permission_Escalation"
    else if (q.tools != 0) "Tools_Unavailable"
    else if (q.feat != 0) "Unsupported_Feature"
    else if (q.prompt != 0) "Invalid_Prompt"
    else if (q.model != 0) "Invalid_Model"
    else if (q.exe != 0) "Invalid_Executable"
    else if (q.wd != 0) "Invalid_Working_Dir"
    else if (q.env == 1) "Environment_Not_Allowed"
    else if (q.env != 0) "Invalid_Environment"
    else if (q.lim != 0) "Invalid_Limits"
    else if (q.cancel) "Cancelled"
    else "None"

  pure def zeroS(a: str, mb: int, me: int): S = {
    phase: "Idle", cause: "None", auth: a, admission: "None",
    admitted: false, held: false, everHeld: false, opened: false, promptOk: false,
    closeRan: false, violation: false, innerErr: "None", closeErr: "None",
    coreErr: "None", attempts: 0, stop: "Absent", resBytes: 0, resCap: 0, resUtf8: false,
    reason: "Pending",
    faults: 0, opens: 0, prompts: 0, closes: 0, events: 0, late: 0,
    delivered: 0, bytes: 0, maxBytes: mb, maxEvents: me
  }

  // An illegal call changes nothing except the fault counter.
  pure def fl(s: S): S = { ...s, faults: s.faults + 1 }

  // First cause wins; no effect in Idle or Done.
  pure def recCause(s: S, c: str): S =
    if (s.cause == "None" and s.phase != "Idle" and s.phase != "Done") { ...s, cause: c } else s

  pure def liveWindow(p: str): bool =
    p == "Admitted" or p == "Opening" or p == "Ready" or p == "Prompting"

  pure def firstErr(old: str, k: str): str = if (old == "None") k else old

  // Section 6, decision list D1 to D10.
  pure def classifyS(s: S): str =
    if (s.admission != "None") s.admission
    else if (s.violation or s.faults > 0) "Contract_Violation"
    else if (s.cause != "None") CAUSE_REASON.get(s.cause)
    else if (s.innerErr == "Cancelled" and s.coreErr == "OutOfMemory") "Out_Of_Memory"
    else if (s.innerErr != "None") KIND_REASON.get(s.innerErr)
    else if (s.coreErr != "None") KIND_REASON.get(s.coreErr)
    else if (s.closeRan and s.closeErr != "None") "Cleanup_Failed"
    else if (s.stop != "Completed") STOP_REASON.get(s.stop)
    else if (s.resBytes > s.resCap) "Output_Exceeded"
    else if (not(s.resUtf8)) "Invalid_Result"
    else if (s.opened and s.promptOk and s.closeRan and s.attempts == 1) "None"
    else "Contract_Violation"

  // Section 6, terminal evidence bits.
  pure def holds(s: S, e: str): bool =
    if (e == "Admitted") s.admitted
    else if (e == "Opened") s.opened
    else if (e == "Prompt_Ok") s.promptOk and s.innerErr == "None"
    else if (e == "Closed_Ok") s.closeRan and s.closeErr == "None"
    else if (e == "Core_Ok") s.coreErr == "None" and s.attempts == 1
    else if (e == "Stop_Ok") s.stop == "Completed"
    else if (e == "Result_Ok") s.resUtf8 and s.resBytes <= s.resCap
    else if (e == "No_Violation") s.faults == 0 and not(s.violation)
    else s.cause == "None"

  pure def evOf(s: S): Set[str] = ALL9.filter(e => holds(s, e))

  // ---------------------------------------------------------------------
  // Transition
  // ---------------------------------------------------------------------

  pure def tr(s: S, i: Inp): S = {
    val op = i.op
    if (op == "admit") {
      if (s.phase != "Idle") fl(s)
      else if (s.auth != "Fresh") {
        val d = { ...s, admission: "Duplicate_Dispatch", phase: "Done" }
        { ...d, reason: classifyS(d) }
      } else {
        val p = preflightOf(i.rq)
        if (p != "None") { ...s, auth: "In_Flight", admission: p, phase: "Closed" }
        else { ...s, auth: "In_Flight", admitted: true, phase: "Admitted" }
      }
    }
    else if (op == "hostCancel") recCause(s, "Host_Cancel")
    else if (op == "delivered") {
      val n = { ...s, delivered: sinc(s.delivered) }
      if (i.flag) n else recCause(n, "Sink_Closed")
    }
    else if (op == "clock") {
      if (i.flag and liveWindow(s.phase)) recCause(s, "Deadline") else s
    }
    else if (op == "openStart") {
      if (s.phase != "Admitted" or s.opens != 0) fl(s)
      else if (s.cause != "None") { ...s, phase: "Closed" }
      else { ...s, opens: 1, phase: "Opening" }
    }
    else if (op == "openDone") {
      if (s.phase != "Opening") fl(s)
      else if (i.kind == "None") {
        { ...s, phase: "Ready", held: true, everHeld: true, opened: true }
      } else {
        { ...s, innerErr: firstErr(s.innerErr, i.kind), phase: "Closed" }
      }
    }
    else if (op == "promptStart") {
      if (s.phase != "Ready" or not(s.held) or s.prompts != 0) fl(s)
      else if (s.cause != "None") { ...s, phase: "Prompted" }
      else { ...s, prompts: 1, phase: "Prompting" }
    }
    else if (op == "event") {
      if (s.phase != "Prompting") { ...s, violation: true, late: sinc(s.late) }
      else if (s.cause != "None") { ...s, late: sinc(s.late) }
      else if (i.evKind == "PermissionDenied") { ...s, cause: "Permission_Denied" }
      else if (s.events >= s.maxEvents) { ...s, cause: "Event_Limit" }
      else if (s.bytes + i.evBytes > s.maxBytes) { ...s, cause: "Output_Limit" }
      else { ...s, events: s.events + 1, bytes: s.bytes + i.evBytes }
    }
    else if (op == "promptDone") {
      if (s.phase != "Prompting") fl(s)
      else if (i.kind == "None") { ...s, promptOk: true, phase: "Prompted" }
      else {
        { ...s, innerErr: firstErr(s.innerErr, i.kind),
          cause: if (i.flag and s.cause == "None") "Deadline" else s.cause,
          phase: "Prompted" }
      }
    }
    else if (op == "leak") { ...s, violation: true }
    else if (op == "closeStart") {
      if (not(s.held) or s.closes != 0 or (s.phase != "Ready" and s.phase != "Prompted")) fl(s)
      else { ...s, phase: "Closing" }
    }
    else if (op == "closeDone") {
      if (s.phase != "Closing") fl(s)
      else {
        { ...s, held: false, closes: s.closes + 1, closeRan: true, closeErr: i.kind, phase: "Closed" }
      }
    }
    else if (op == "finish") {
      if (s.held or (s.phase != "Admitted" and s.phase != "Closed")) fl(s)
      else {
        val f = { ...s, coreErr: i.core.err, attempts: i.core.attempts, stop: i.core.stop,
                  resBytes: i.core.bytes, resCap: i.core.cap, resUtf8: i.core.utf8,
                  phase: "Done", auth: "Spent" }
        { ...f, reason: classifyS(f) }
      }
    }
    else s
  }

  // S10 as a property of one transition. A deadline is latched (cause goes from
  // "None" to "Deadline") only by a clock tick inside the live window before any
  // successful prompt, or by the return of a FAILED prompt. A deadline latched
  // earlier may coexist with a later successful return: the first cause stays and
  // the result is withheld. A state predicate cannot tell the two apart, so the
  // model carries the ghost variable deadlineLegal, the conjunction of this
  // property over every transition since init.
  pure def latchLegal(p: S, n: S, i: Inp): bool =
    if (p.cause == "None" and n.cause == "Deadline")
      (i.op == "clock" and liveWindow(p.phase) and not(p.promptOk)) or
      (i.op == "promptDone" and p.phase == "Prompting" and i.kind != "None")
    else true

  // ---------------------------------------------------------------------
  // State variables
  // ---------------------------------------------------------------------

  var deadlineLegal: bool
  var inp: Inp
  var phase: str
  var cause: str
  var auth: str
  var admission: str
  var admitted: bool
  var held: bool
  var everHeld: bool
  var opened: bool
  var promptOk: bool
  var closeRan: bool
  var violation: bool
  var innerErr: str
  var closeErr: str
  var coreErr: str
  var attempts: int
  var stop: str
  var resBytes: int
  var resCap: int
  var resUtf8: bool
  var reason: str
  var faults: int
  var opens: int
  var prompts: int
  var closes: int
  var events: int
  var late: int
  var delivered: int
  var bytes: int
  var maxBytes: int
  var maxEvents: int
  var evidence: Set[str]
  var turnCompleted: bool
  var cleanupFailed: bool
  var planTools: str
  var planPerm: str

  val cur: S = {
    phase: phase, cause: cause, auth: auth, admission: admission,
    admitted: admitted, held: held, everHeld: everHeld, opened: opened, promptOk: promptOk,
    closeRan: closeRan, violation: violation, innerErr: innerErr, closeErr: closeErr,
    coreErr: coreErr, attempts: attempts, stop: stop, resBytes: resBytes, resCap: resCap,
    resUtf8: resUtf8, reason: reason,
    faults: faults, opens: opens, prompts: prompts, closes: closes, events: events, late: late,
    delivered: delivered, bytes: bytes, maxBytes: maxBytes, maxEvents: maxEvents
  }

  action commit(n: S, i: Inp, dl: bool): bool = all {
    deadlineLegal' = dl,
    inp' = i,
    phase' = n.phase,
    cause' = n.cause,
    auth' = n.auth,
    admission' = n.admission,
    admitted' = n.admitted,
    held' = n.held,
    everHeld' = n.everHeld,
    opened' = n.opened,
    promptOk' = n.promptOk,
    closeRan' = n.closeRan,
    violation' = n.violation,
    innerErr' = n.innerErr,
    closeErr' = n.closeErr,
    coreErr' = n.coreErr,
    attempts' = n.attempts,
    stop' = n.stop,
    resBytes' = n.resBytes,
    resCap' = n.resCap,
    resUtf8' = n.resUtf8,
    reason' = n.reason,
    faults' = n.faults,
    opens' = n.opens,
    prompts' = n.prompts,
    closes' = n.closes,
    events' = n.events,
    late' = n.late,
    delivered' = n.delivered,
    bytes' = n.bytes,
    maxBytes' = n.maxBytes,
    maxEvents' = n.maxEvents,
    evidence' = evOf(n),
    turnCompleted' = n.promptOk,
    cleanupFailed' = n.closeErr != "None",
    planTools' = "NoTools",
    planPerm' = "None",
  }

  // ---------------------------------------------------------------------
  // Input constructors
  // ---------------------------------------------------------------------

  pure def mk(o: str): Inp = {
    op: o, rq: RQ_OK, authIn: "Fresh", maxB: 100, maxE: 5,
    kind: "None", flag: false, evKind: "TextDelta", evBytes: 0, core: CORE_ZERO
  }

  pure def withRq(i: Inp, q: Rq): Inp = { ...i, rq: q }
  pure def withKind(i: Inp, k: str): Inp = { ...i, kind: k }
  pure def withFlag(i: Inp, f: bool): Inp = { ...i, flag: f }
  pure def withEv(i: Inp, k: str, n: int): Inp = { ...i, evKind: k, evBytes: n }
  pure def withCore(i: Inp, c: Core): Inp = { ...i, core: c }

  action doOp(i: Inp): bool = commit(tr(cur, i), i, deadlineLegal and latchLegal(cur, tr(cur, i), i))

  action initWith(a: str, mb: int, me: int): bool =
    commit(zeroS(a, mb, me), { ...mk("init"), authIn: a, maxB: mb, maxE: me }, true)

  // A new run on a fresh machine (the shell's next step). Replay re-initializes.
  action restartWith(a: str, mb: int, me: int): bool =
    commit(zeroS(a, mb, me), { ...mk("restart"), authIn: a, maxB: mb, maxE: me }, true)

  // A named case asserts a condition and records a state that changes nothing.
  action check(c: bool): bool = all {
    assert(c),
    commit(cur, { ...inp, op: "check" }, deadlineLegal),
  }

  // ---------------------------------------------------------------------
  // Simulation: legal shell behaviour only (S9 holds), plus leak.
  // ---------------------------------------------------------------------

  action init = {
    nondet w = 0.to(5).oneOf()
    nondet mb = Set(8, 64).oneOf()
    nondet me = Set(2, 6).oneOf()
    initWith(if (w == 0) "Spent" else if (w == 1) "In_Flight" else "Fresh", mb, me)
  }

  action step = {
    nondet w = 0.to(3).oneOf()
    nondet k0 = KINDS.oneOf()
    nondet fl0 = Set(true, false).oneOf()
    nondet n = Set(0, 1, 3, 8, 40).oneOf()
    nondet ek = EV_KINDS.oneOf()
    nondet q = RQS.oneOf()
    nondet ce = KINDS.oneOf()
    nondet at = 0.to(2).oneOf()
    nondet st = STOPS.oneOf()
    nondet cb = Set(0, 5, 40).oneOf()
    nondet u8 = Set(true, false).oneOf()
    nondet ra = 0.to(4).oneOf()
    nondet mb = Set(8, 64).oneOf()
    nondet me = Set(2, 6).oneOf()
    // Most draws succeed so that deep paths are reached.
    val k = if (w < 3) "None" else k0
    val c: Core = { err: if (w < 3) "None" else ce, attempts: at, stop: if (w < 3) "Completed" else st,
                    bytes: cb, cap: 20, utf8: u8 or w < 3 }
    val idle = cur.phase == "Idle"
    val live = cur.phase != "Idle" and cur.phase != "Done"
    val rest = if (ra == 0) "Spent" else if (ra == 1) "In_Flight" else "Fresh"
    any {
      all { idle, doOp(withRq(mk("admit"), q)) },
      all { live, doOp(mk("hostCancel")) },
      all { cur.phase == "Prompting" or cur.phase == "Prompted" or cur.phase == "Closed",
            doOp(withFlag(mk("delivered"), fl0)) },
      all { live, doOp(withFlag(mk("clock"), fl0)) },
      all { cur.phase == "Admitted" and cur.opens == 0, doOp(mk("openStart")) },
      all { cur.phase == "Opening", doOp(withKind(mk("openDone"), k)) },
      all { cur.phase == "Ready", doOp(mk("promptStart")) },
      all { cur.phase == "Prompting", doOp(withEv(mk("event"), ek, n)) },
      all { cur.phase == "Prompting", doOp(withFlag(withKind(mk("promptDone"), k), fl0)) },
      all { cur.held and (cur.phase == "Ready" or cur.phase == "Prompted"), doOp(mk("leak")) },
      all { cur.held and cur.closes == 0 and (cur.phase == "Ready" or cur.phase == "Prompted"),
            doOp(mk("closeStart")) },
      all { cur.phase == "Closing", doOp(withKind(mk("closeDone"), k)) },
      all { not(cur.held) and (cur.phase == "Admitted" or cur.phase == "Closed"),
            doOp(withCore(mk("finish"), c)) },
      all { cur.phase == "Done", restartWith(rest, mb, me) },
    }
  }

  // ---------------------------------------------------------------------
  // Invariant (sections 8, S1 to S10), written from the statements
  // ---------------------------------------------------------------------

  val safe = and {
    // S1
    opens <= 1,
    prompts <= 1,
    closes <= opens,
    prompts <= opens,
    // S2 no inner call without admission
    opens == 0 or admitted,
    // S3 join: Done holds no handle and closed exactly what it opened
    phase != "Done" or (not(held) and closes == (if (everHeld) 1 else 0)),
    // S4 success needs every evidence bit, and every bit means success
    reason != "None" or evidence == ALL9,
    phase != "Done" or ((reason == "None") == (evidence == ALL9)),
    // S5 events only while prompting, within budgets
    events == 0 or prompts == 1,
    events <= maxEvents,
    bytes <= maxBytes,
    // S6 a cause makes a finished run unsuccessful
    not(phase == "Done" and cause != "None") or reason != "None",
    // S7 a duplicate makes no inner call; any finished run spent a fresh value
    admission != "Duplicate_Dispatch" or (opens == 0 and prompts == 0 and closes == 0),
    phase != "Done" or auth != "Fresh",
    // S8 the plan never widens authority
    planTools == "NoTools",
    planPerm == "None",
    // S9 legal shell behaviour makes no illegal call
    faults == 0,
    // S10 no deadline is ever NEWLY latched after a successful prompt or outside
    // the live window (transition property, see latchLegal). A deadline latched
    // before the driver reported success may coexist with promptOk: first cause
    // wins, the run is Timed_Out and the result is withheld (S6, S4).
    deadlineLegal,
    not(cause == "Deadline" and promptOk) or (prompts == 1 and turnCompleted),
    // Close obligation (design section 7)
    not(held) or (everHeld and closes == 0),
    not(held) or phase == "Ready" or phase == "Prompting" or phase == "Prompted" or phase == "Closing",
    phase != "Opening" or (opens == 1 and not(everHeld) and closes == 0 and not(held) and prompts == 0),
    phase != "Closing" or (held and everHeld and opens == 1 and closes == 0),
    phase != "Prompting" or prompts == 1,
    phase != "Idle" or (opens == 0 and not(admitted) and not(held)),
    phase != "Admitted" or (admitted and not(everHeld) and opens == 0),
    everHeld == (opened),
    turnCompleted == promptOk,
    cleanupFailed == (closeErr != "None"),
  }

  // ---------------------------------------------------------------------
  // Named cases
  // ---------------------------------------------------------------------

  // The ordinary path up to and including a successful prompt.
  action toPrompted(mb: int, me: int): bool =
    initWith("Fresh", mb, me)
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(mk("openDone")))
      .then(doOp(mk("promptStart")))

  run success_run =
    toPrompted(100, 5)
      .then(doOp(withEv(mk("event"), "TextDelta", 5)))
      .then(doOp(withEv(mk("event"), "ResponseSnapshot", 5)))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(phase == "Done" and reason == "None" and evidence == ALL9 and
        opens == 1 and prompts == 1 and closes == 1 and events == 2 and bytes == 10 and
        auth == "Spent" and turnCompleted and not(cleanupFailed) and faults == 0 and
        planTools == "NoTools" and planPerm == "None"))

  run duplicate_run =
    initWith("Spent", 100, 5)
      .then(doOp(mk("admit")))
      .then(check(phase == "Done" and reason == "Duplicate_Dispatch" and auth == "Spent" and
        opens == 0 and prompts == 0 and closes == 0 and not(admitted)))
      .then(restartWith("In_Flight", 100, 5))
      .then(doOp(mk("admit")))
      .then(check(phase == "Done" and reason == "Duplicate_Dispatch" and auth == "In_Flight" and
        opens == 0))

  run reject_route_run =
    initWith("Fresh", 100, 5)
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, route: 0 })))
      .then(check(phase == "Closed" and admission == "Unsupported_Route" and auth == "In_Flight"))
      .then(doOp(withCore(mk("finish"), CORE_ZERO)))
      .then(check(phase == "Done" and reason == "Unsupported_Route" and auth == "Spent" and opens == 0))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, route: 2 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Unsupported_Route" and auth == "Spent"))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, mismatch: 1, route: 0 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Authorization_Mismatch"))

  run reject_permission_run =
    initWith("Fresh", 100, 5)
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, perm: 0 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Permission_Required" and auth == "Spent" and opens == 0))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, grant: 0 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Permission_Required"))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, perm: 2, grant: 2 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Permission_Escalation" and planTools == "NoTools" and planPerm == "None"))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, tools: 1 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Tools_Unavailable"))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, feat: 1 })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Unsupported_Feature"))

  run precancel_run =
    initWith("Fresh", 100, 5)
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, cancel: true })))
      .then(doOp(mk("finish")))
      .then(check(reason == "Cancelled" and opens == 0 and cause == "None"))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(mk("admit")))
      .then(doOp(mk("hostCancel")))
      .then(doOp(mk("openStart")))
      .then(check(phase == "Closed" and opens == 0 and faults == 0))
      .then(doOp(mk("finish")))
      .then(check(reason == "Cancelled" and cause == "Host_Cancel" and closes == 0 and not(turnCompleted)))

  run open_failure_run =
    initWith("Fresh", 100, 5)
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(withKind(mk("openDone"), "Process")))
      .then(doOp(mk("finish")))
      .then(check(reason == "Process_Failed" and opens == 1 and prompts == 0 and closes == 0 and
        not(opened) and faults == 0 and not(violation)))

  run prompt_failure_run =
    toPrompted(100, 5)
      .then(doOp(withKind(mk("promptDone"), "Transport")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Transport" })))
      .then(check(reason == "Transport_Failed" and opens == 1 and prompts == 1 and closes == 1 and
        not(turnCompleted)))

  run cancel_mid_run =
    toPrompted(100, 5)
      .then(doOp(withEv(mk("event"), "TextDelta", 5)))
      .then(doOp(mk("hostCancel")))
      .then(doOp(withEv(mk("event"), "TextDelta", 5)))
      .then(check(events == 1 and bytes == 5 and late == 1 and cause == "Host_Cancel"))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Cancelled" })))
      .then(check(reason == "Cancelled" and closes == 1 and cause == "Host_Cancel"))

  run cancel_after_completion_run =
    toPrompted(100, 5)
      .then(doOp(withEv(mk("event"), "TextDelta", 5)))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(mk("hostCancel")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(reason == "Cancelled" and turnCompleted and closes == 1 and
        evidence == ALL9.exclude(Set("No_Cause"))))

  run deadline_run =
    toPrompted(100, 5)
      .then(doOp(withFlag(mk("clock"), true)))
      .then(check(cause == "Deadline"))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Cancelled" })))
      .then(check(reason == "Timed_Out" and closes == 1))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(mk("openDone")))
      .then(doOp(mk("promptStart")))
      .then(doOp(withFlag(withKind(mk("promptDone"), "Process"), true)))
      .then(check(cause == "Deadline"))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Process" })))
      .then(check(reason == "Timed_Out"))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(withFlag(mk("clock"), true)))
      .then(check(cause == "None"))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(reason == "None" and evidence == ALL9))

  // Positive case of S10. The deadline is observed BEFORE the driver reports
  // success. The late success must neither erase the first cause nor expose a
  // successful result: Timed_Out, turn_completed true, only No_Cause missing.
  run deadline_late_success_run =
    toPrompted(100, 5)
      .then(doOp(withFlag(mk("clock"), true)))
      .then(check(cause == "Deadline" and not(promptOk) and deadlineLegal))
      .then(doOp(withEv(mk("event"), "TextDelta", 1)))
      .then(check(cause == "Deadline" and events == 0 and late == 1))
      .then(doOp(mk("promptDone")))
      .then(check(cause == "Deadline" and promptOk and turnCompleted and phase == "Prompted" and
        deadlineLegal))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(phase == "Done" and reason == "Timed_Out" and turnCompleted and
        not(cleanupFailed) and closes == 1 and auth == "Spent" and deadlineLegal and
        evidence == ALL9.exclude(Set("No_Cause"))))

  // The inverse. A deadline reached only after the driver reported success is
  // never recorded, and a failed prompt is the only other place one is latched.
  run deadline_after_success_run =
    toPrompted(100, 5)
      .then(doOp(withFlag(mk("promptDone"), true)))
      .then(check(cause == "None" and promptOk and deadlineLegal))
      .then(doOp(withFlag(mk("clock"), true)))
      .then(check(cause == "None" and deadlineLegal))
      .then(doOp(mk("closeStart")))
      .then(doOp(withFlag(mk("clock"), true)))
      .then(doOp(mk("closeDone")))
      .then(doOp(withFlag(mk("clock"), true)))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(phase == "Done" and reason == "None" and cause == "None" and
        evidence == ALL9 and deadlineLegal))
      // latchLegal itself rejects a deadline that appears after a success, and
      // one from a clock tick outside the live window.
      .then(check(
        not(latchLegal({ ...zeroS("Fresh", 100, 5), phase: "Prompted", promptOk: true },
                       { ...zeroS("Fresh", 100, 5), phase: "Prompted", promptOk: true, cause: "Deadline" },
                       withFlag(mk("clock"), true))) and
        not(latchLegal({ ...zeroS("Fresh", 100, 5), phase: "Prompted" },
                       { ...zeroS("Fresh", 100, 5), phase: "Prompted", cause: "Deadline" },
                       withFlag(withKind(mk("promptDone"), "None"), true))) and
        latchLegal({ ...zeroS("Fresh", 100, 5), phase: "Prompting" },
                   { ...zeroS("Fresh", 100, 5), phase: "Prompted", cause: "Deadline" },
                   withFlag(withKind(mk("promptDone"), "Process"), true))))

  run output_limit_run =
    toPrompted(10, 5)
      .then(doOp(withEv(mk("event"), "TextDelta", 8)))
      .then(doOp(withEv(mk("event"), "TextDelta", 8)))
      .then(check(cause == "Output_Limit" and events == 1 and bytes == 8 and bytes <= maxBytes))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Cancelled" })))
      .then(check(reason == "Output_Exceeded" and closes == 1))
      // exactly the cap is accepted
      .then(toPrompted(10, 5))
      .then(doOp(withEv(mk("event"), "TextDelta", 10)))
      .then(check(cause == "None" and bytes == 10 and events == 1))

  run event_limit_run =
    toPrompted(100, 2)
      .then(doOp(withEv(mk("event"), "TextDelta", 1)))
      .then(doOp(withEv(mk("event"), "Usage", 0)))
      .then(check(events == 2 and cause == "None"))
      .then(doOp(withEv(mk("event"), "TextDelta", 1)))
      .then(check(cause == "Event_Limit" and events == 2 and bytes == 1))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Cancelled" })))
      .then(check(reason == "Output_Exceeded"))

  run denial_run =
    toPrompted(100, 5)
      .then(doOp(withEv(mk("event"), "PermissionDenied", 3)))
      .then(check(cause == "Permission_Denied" and events == 0 and bytes == 0))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(reason == "Permission_Denied" and not(evidence.contains("No_Cause"))))

  run sink_closed_run =
    toPrompted(100, 5)
      .then(doOp(withEv(mk("event"), "TextDelta", 2)))
      .then(doOp(withFlag(mk("delivered"), true)))
      .then(check(delivered == 1 and cause == "None"))
      .then(doOp(withFlag(mk("delivered"), false)))
      .then(check(delivered == 2 and cause == "Sink_Closed"))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Cancelled" })))
      .then(check(reason == "Sink_Closed" and closes == 1))

  run retry_refused_run =
    toPrompted(100, 5)
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("promptStart")))
      .then(check(faults == 1 and prompts == 1 and phase == "Prompted"))
      .then(doOp(mk("openStart")))
      .then(check(faults == 2 and opens == 1))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(mk("closeStart")))
      .then(check(faults == 3 and closes == 1 and phase == "Closed"))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, attempts: 2 })))
      .then(check(reason == "Contract_Violation" and closes == 1 and
        not(evidence.contains("No_Violation"))))

  run core_leak_run =
    initWith("Fresh", 100, 5)
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(mk("openDone")))
      .then(doOp(mk("leak")))
      .then(check(violation and held and phase == "Ready"))
      .then(doOp(mk("closeStart")))
      .then(check(phase == "Closing" and held and closes == 0))
      .then(doOp(mk("closeDone")))
      .then(check(not(held) and closes == 1))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(reason == "Contract_Violation" and closes == 1 and violation and faults == 0))

  run close_failure_run =
    toPrompted(100, 5)
      .then(doOp(withEv(mk("event"), "TextDelta", 5)))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(withKind(mk("closeDone"), "CloseTimeout")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(reason == "Cleanup_Failed" and cleanupFailed and closes == 1 and turnCompleted and
        not(evidence.contains("Closed_Ok"))))

  run unverified_stop_run =
    toPrompted(100, 5)
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, stop: "Absent" })))
      .then(check(reason == "Unverified" and not(evidence.contains("Stop_Ok")) and turnCompleted))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, stop: "Unrecognized" })))
      .then(check(reason == "Unverified"))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, stop: "Truncated" })))
      .then(check(reason == "Truncated"))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, stop: "Refused" })))
      .then(check(reason == "Refused"))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, stop: "Tool" })))
      .then(check(reason == "Tool_Stop"))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, bytes: 101 })))
      .then(check(reason == "Output_Exceeded" and not(evidence.contains("Result_Ok"))))
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, utf8: false })))
      .then(check(reason == "Invalid_Result"))

  run late_event_run =
    toPrompted(100, 5)
      .then(doOp(mk("hostCancel")))
      .then(doOp(withEv(mk("event"), "TextDelta", 1)))
      .then(doOp(withEv(mk("event"), "TextDelta", 1)))
      .then(doOp(withEv(mk("event"), "PermissionDenied", 1)))
      .then(check(late == 3 and events == 0 and bytes == 0 and cause == "Host_Cancel" and not(violation)))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "Cancelled" })))
      .then(check(reason == "Cancelled"))
      // an event outside Prompting is a violation
      .then(toPrompted(100, 5))
      .then(doOp(mk("promptDone")))
      .then(doOp(withEv(mk("event"), "TextDelta", 1)))
      .then(check(violation and late == 1 and events == 0 and faults == 0))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), CORE_OK)))
      .then(check(reason == "Contract_Violation"))

  // Review round 3, F6 (decision D4a). Miko's core cannot buffer an event, reports
  // OutOfMemory and records no cause; the driver sees a refused sink and returns
  // Cancelled. A local allocation failure must not be blamed on the provider.
  action oomFinish(k: str, ce: str): bool =
    toPrompted(100, 5)
      .then(doOp(withKind(mk("promptDone"), k)))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: ce })))

  run core_oom_run =
    oomFinish("Cancelled", "OutOfMemory")
      .then(check(reason == "Out_Of_Memory" and closes == 1 and cause == "None" and
        innerErr == "Cancelled" and coreErr == "OutOfMemory" and not(turnCompleted) and
        not(evidence.contains("Core_Ok")) and not(evidence.contains("Prompt_Ok")) and
        not(cleanupFailed) and faults == 0))
      // an open failure that the driver reports as Cancelled gets the same rule
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(withKind(mk("openDone"), "Cancelled")))
      .then(doOp(withCore(mk("finish"), { ...CORE_ZERO, err: "OutOfMemory" })))
      .then(check(reason == "Out_Of_Memory" and opens == 1 and closes == 0 and not(opened)))
      // a driver that returned success over a core out-of-memory already reached D5
      .then(oomFinish("None", "OutOfMemory"))
      .then(check(reason == "Out_Of_Memory" and turnCompleted))

  // Genuine driver cancellation: a cause-less driver Cancelled over any other
  // core error stays Driver_Cancelled.
  run genuine_driver_cancel_run =
    oomFinish("Cancelled", "Cancelled")
      .then(check(reason == "Driver_Cancelled" and closes == 1 and cause == "None"))
      .then(oomFinish("Cancelled", "None"))
      .then(check(reason == "Driver_Cancelled"))
      .then(oomFinish("Cancelled", "Internal"))
      .then(check(reason == "Driver_Cancelled"))

  // Unrelated driver faults keep their own mapping over a core out-of-memory.
  run core_oom_unrelated_fault_run =
    oomFinish("Process", "OutOfMemory")
      .then(check(reason == "Process_Failed"))
      .then(oomFinish("Transport", "OutOfMemory"))
      .then(check(reason == "Transport_Failed"))
      .then(oomFinish("Protocol", "OutOfMemory"))
      .then(check(reason == "Protocol_Failed"))

  // A recorded cause (D3), a violation (D2) and an admission refusal (D1) still
  // win over D4a.
  run core_oom_cause_first_run =
    toPrompted(100, 5)
      .then(doOp(mk("hostCancel")))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "OutOfMemory" })))
      .then(check(reason == "Cancelled" and closes == 1))
      .then(toPrompted(100, 5))
      .then(doOp(withFlag(mk("clock"), true)))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "OutOfMemory" })))
      .then(check(reason == "Timed_Out"))
      .then(toPrompted(100, 5))
      .then(doOp(withKind(mk("promptDone"), "Cancelled")))
      .then(doOp(mk("leak")))
      .then(doOp(mk("closeStart")))
      .then(doOp(mk("closeDone")))
      .then(doOp(withCore(mk("finish"), { ...CORE_OK, err: "OutOfMemory" })))
      .then(check(reason == "Contract_Violation"))
      .then(restartWith("Fresh", 100, 5))
      .then(doOp(withRq(mk("admit"), { ...RQ_OK, route: 0 })))
      .then(doOp(withCore(mk("finish"), { ...CORE_ZERO, err: "OutOfMemory" })))
      .then(check(reason == "Unsupported_Route"))
}
