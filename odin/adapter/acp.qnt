// Quint model of the Antigravity (ACP) worker turn of the Noko adapter.
//
// Written from the design (impl-plans/noko-acp/design.md), independently of
// machine.odin and plan.odin. One operation per step. The post-state records the
// operation and all of its inputs (`inp`) and every observable the replay
// compares against the production procedures: admission_reason with the ACP
// entry enabled, machine_admit, the open/prompt/close transitions, machine_finish
// and acp_flags.
//
// Miko's exposure evidence is an INPUT: `flag` of promptDone is Miko's
// unknown_outcome (its first positive prompt write latched exposure and no
// verified terminal followed). The model never derives it.
//
// Enumerations are strings spelled like the Odin enum members. `rq` abstracts one
// ACP admission request: 0 is valid, every other code violates one rule.
module acp {
  type Inp = { op: str, rq: int, kind: str, flag: bool, stop: str, authIn: str }

  type S = {
    phase: str, auth: str, admission: str, cause: str, held: bool, promptOk: bool,
    innerErr: str, promptKind: str, promptUnknown: bool, closeErr: str, closeRan: bool,
    stop: str, reason: str, opens: int, prompts: int, closes: int,
    unknown: bool, retrySafe: bool, published: bool
  }

  val KIND_REASON: str -> str = Map(
    "None" -> "Contract_Violation",
    "UnsupportedCapability" -> "Capability_Blocked",
    "Cancelled" -> "Driver_Cancelled",
    "CloseTimeout" -> "Cleanup_Failed",
    "Process" -> "Process_Failed",
    "Transport" -> "Transport_Failed",
    "Protocol" -> "Protocol_Failed"
  )

  val STOP_REASON: str -> str = Map(
    "Completed" -> "Contract_Violation",
    "Truncated" -> "Truncated",
    "Refused" -> "Refused",
    "Absent" -> "Unverified",
    "Unrecognized" -> "Unverified"
  )

  val KINDS: Set[str] = Set("None", "UnsupportedCapability", "Cancelled", "CloseTimeout", "Process", "Transport", "Protocol")
  val STOPS: Set[str] = Set("Completed", "Truncated", "Refused", "Absent", "Unrecognized")

  // 0 valid, 1 empty grant and model, 2 grant differs from the model, 3 explicit
  // Medium effort, 4 system prompt, 5 nonempty environment, 6 relative scratch
  // root, 7 scratch root overlapping the workdir, 8 executable not named agy,
  // 9 generic (non-ACP) dispatch, 10 grant on the Claude route, 11 cancelled
  // before admission, 12 tools requested.
  pure def admitReason(q: int): str =
    if (q == 0) "None"
    else if (q == 1) "Invalid_Model"
    else if (q == 2) "Authorization_Mismatch"
    else if (q == 3) "Unsupported_Feature"
    else if (q == 4) "Unsupported_Feature"
    else if (q == 5) "Environment_Not_Allowed"
    else if (q == 6) "Invalid_Working_Dir"
    else if (q == 7) "Invalid_Working_Dir"
    else if (q == 8) "Invalid_Executable"
    else if (q == 9) "Unsupported_Route"
    else if (q == 10) "Authorization_Mismatch"
    else if (q == 11) "Cancelled"
    else "Tools_Unavailable"

  pure def zeroS(a: str): S = {
    phase: "Idle", auth: a, admission: "None", cause: "None", held: false, promptOk: false,
    innerErr: "None", promptKind: "None", promptUnknown: false, closeErr: "None",
    closeRan: false, stop: "Absent", reason: "Pending", opens: 0, prompts: 0, closes: 0,
    unknown: false, retrySafe: false, published: false
  }

  pure def firstErr(old: str, k: str): str = if (old == "None") k else old

  // The decision list restricted to what an ACP turn can reach.
  pure def classify(f: S): str =
    if (f.admission != "None") f.admission
    else if (f.cause != "None") "Cancelled"
    else if (f.innerErr != "None") KIND_REASON.get(f.innerErr)
    else if (f.closeRan and f.closeErr != "None") "Cleanup_Failed"
    else if (f.stop != "Completed") STOP_REASON.get(f.stop)
    else if (f.promptOk and f.closeRan) "None"
    else "Contract_Violation"

  // Uncertain exactly when the prompt callback ran and Miko reported exposure
  // without terminal evidence, or the stop is unverified, or a shutdown failure
  // replaced the turn. Never retry safe.
  pure def unknownOf(f: S): bool =
    f.reason != "None" and f.prompts == 1 and
      (f.reason == "Unverified" or f.reason == "Contract_Violation" or
       (if (f.promptKind != "None") f.promptUnknown else false) or f.promptKind == "CloseTimeout")

  pure def tr(s: S, i: Inp): S = {
    val op = i.op
    if (op == "admit") {
      if (s.auth != "Fresh") { ...s, admission: "Duplicate_Dispatch", phase: "Done", reason: "Duplicate_Dispatch" }
      else {
        val p = admitReason(i.rq)
        if (p != "None") { ...s, auth: "In_Flight", admission: p, phase: "Closed" }
        else { ...s, auth: "In_Flight", phase: "Admitted" }
      }
    }
    else if (op == "hostCancel") {
      if (s.cause == "None" and s.phase != "Idle" and s.phase != "Done") { ...s, cause: "Host_Cancel" } else s
    }
    else if (op == "openStart") {
      if (s.cause != "None") { ...s, phase: "Closed" } else { ...s, opens: 1, phase: "Opening" }
    }
    else if (op == "openDone") {
      if (i.kind == "None") { ...s, phase: "Ready", held: true }
      else { ...s, innerErr: firstErr(s.innerErr, i.kind), phase: "Closed" }
    }
    else if (op == "promptStart") {
      if (s.cause != "None") { ...s, phase: "Prompted" } else { ...s, prompts: 1, phase: "Prompting" }
    }
    else if (op == "promptDone") {
      if (i.kind == "None") { ...s, promptOk: true, promptKind: "None", promptUnknown: i.flag, phase: "Prompted" }
      else {
        { ...s, innerErr: firstErr(s.innerErr, i.kind), promptKind: i.kind,
          promptUnknown: i.flag, phase: "Prompted" }
      }
    }
    else if (op == "closeStart") { ...s, phase: "Closing" }
    else if (op == "closeDone") {
      { ...s, held: false, closes: s.closes + 1, closeRan: true, closeErr: i.kind, phase: "Closed" }
    }
    else if (op == "finish") {
      val f = { ...s, stop: i.stop, phase: "Done", auth: "Spent" }
      val r = { ...f, reason: classify(f) }
      { ...r, unknown: unknownOf(r), retrySafe: false, published: r.reason == "None" }
    }
    else s
  }

  var inp: Inp
  var phase: str
  var auth: str
  var admission: str
  var cause: str
  var held: bool
  var promptOk: bool
  var innerErr: str
  var promptKind: str
  var promptUnknown: bool
  var closeErr: str
  var closeRan: bool
  var stop: str
  var reason: str
  var opens: int
  var prompts: int
  var closes: int
  var unknown: bool
  var retrySafe: bool
  var published: bool

  val cur: S = {
    phase: phase, auth: auth, admission: admission, cause: cause, held: held,
    promptOk: promptOk, innerErr: innerErr, promptKind: promptKind,
    promptUnknown: promptUnknown, closeErr: closeErr, closeRan: closeRan, stop: stop,
    reason: reason, opens: opens, prompts: prompts, closes: closes,
    unknown: unknown, retrySafe: retrySafe, published: published
  }

  action commit(n: S, i: Inp): bool = all {
    inp' = i,
    phase' = n.phase,
    auth' = n.auth,
    admission' = n.admission,
    cause' = n.cause,
    held' = n.held,
    promptOk' = n.promptOk,
    innerErr' = n.innerErr,
    promptKind' = n.promptKind,
    promptUnknown' = n.promptUnknown,
    closeErr' = n.closeErr,
    closeRan' = n.closeRan,
    stop' = n.stop,
    reason' = n.reason,
    opens' = n.opens,
    prompts' = n.prompts,
    closes' = n.closes,
    unknown' = n.unknown,
    retrySafe' = n.retrySafe,
    published' = n.published,
  }

  pure def mk(o: str): Inp = { op: o, rq: 0, kind: "None", flag: false, stop: "Completed", authIn: "Fresh" }
  pure def withRq(i: Inp, q: int): Inp = { ...i, rq: q }
  pure def withKind(i: Inp, k: str): Inp = { ...i, kind: k }
  pure def withFlag(i: Inp, f: bool): Inp = { ...i, flag: f }
  pure def withStop(i: Inp, st: str): Inp = { ...i, stop: st }

  action doOp(i: Inp): bool = commit(tr(cur, i), i)
  action initWith(a: str): bool = commit(zeroS(a), { ...mk("init"), authIn: a })
  action restartWith(a: str): bool = commit(zeroS(a), { ...mk("restart"), authIn: a })

  action check(c: bool): bool = all {
    assert(c),
    commit(cur, { ...inp, op: "check" }),
  }

  // The ordinary path up to the prompt callback.
  action toPrompting(a: str): bool =
    initWith(a)
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(mk("openDone")))
      .then(doOp(mk("promptStart")))

  action closeAndFinish(st: str): bool =
    doOp(mk("closeStart"))
      .then(doOp(mk("closeDone")))
      .then(doOp(withStop(mk("finish"), st)))

  // ---------------------------------------------------------------------
  // Named traces, replayed against production by the acpreplay runner
  // ---------------------------------------------------------------------

  run completion_run =
    toPrompting("Fresh")
      .then(doOp(mk("promptDone")))
      .then(closeAndFinish("Completed"))
      .then(check(phase == "Done" and reason == "None" and published and not(unknown) and
        not(retrySafe) and auth == "Spent" and opens == 1 and prompts == 1 and closes == 1))

  run admission_run =
    initWith("Fresh")
      .then(doOp(withRq(mk("admit"), 1)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Invalid_Model" and auth == "Spent" and opens == 0 and not(published)))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 2)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Authorization_Mismatch" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 3)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Unsupported_Feature" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 5)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Environment_Not_Allowed" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 6)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Invalid_Working_Dir" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 7)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Invalid_Working_Dir" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 8)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Invalid_Executable" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 9)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Unsupported_Route" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 10)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Authorization_Mismatch" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 11)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Cancelled" and opens == 0))
      .then(restartWith("Fresh"))
      .then(doOp(withRq(mk("admit"), 12)))
      .then(doOp(mk("finish")))
      .then(check(reason == "Tools_Unavailable" and opens == 0 and prompts == 0))

  run reuse_run =
    initWith("Spent")
      .then(doOp(mk("admit")))
      .then(check(phase == "Done" and reason == "Duplicate_Dispatch" and auth == "Spent" and
        opens == 0 and prompts == 0 and closes == 0 and not(published)))
      .then(restartWith("In_Flight"))
      .then(doOp(mk("admit")))
      .then(check(phase == "Done" and reason == "Duplicate_Dispatch" and auth == "In_Flight" and opens == 0))

  // Refusal before exposure: negotiation counts as the prompt callback, Miko's
  // evidence says nothing was exposed, so the outcome is known and never retry safe.
  run refusal_run =
    toPrompting("Fresh")
      .then(doOp(withFlag(withKind(mk("promptDone"), "Protocol"), false)))
      .then(closeAndFinish("Absent"))
      .then(check(reason == "Protocol_Failed" and prompts == 1 and not(unknown) and
        not(retrySafe) and not(published) and auth == "Spent"))
      .then(restartWith("Fresh"))
      .then(doOp(mk("admit")))
      .then(doOp(mk("openStart")))
      .then(doOp(withKind(mk("openDone"), "Process")))
      .then(doOp(mk("finish")))
      .then(check(reason == "Process_Failed" and prompts == 0 and opens == 1 and closes == 0 and
        not(unknown) and not(retrySafe)))

  // Interruption after exposure: uncertain, nothing published, no retry.
  run interrupt_run =
    toPrompting("Fresh")
      .then(doOp(withFlag(withKind(mk("promptDone"), "Protocol"), true)))
      .then(closeAndFinish("Absent"))
      .then(check(reason == "Protocol_Failed" and unknown and not(retrySafe) and not(published) and
        closes == 1 and auth == "Spent"))
      .then(toPrompting("Fresh"))
      .then(doOp(mk("hostCancel")))
      .then(doOp(withFlag(withKind(mk("promptDone"), "Cancelled"), true)))
      .then(closeAndFinish("Absent"))
      .then(check(reason == "Cancelled" and unknown and not(retrySafe) and not(published)))
      .then(toPrompting("Fresh"))
      .then(doOp(withKind(mk("promptDone"), "CloseTimeout")))
      .then(closeAndFinish("Absent"))
      .then(check(reason == "Cleanup_Failed" and unknown and not(retrySafe) and not(published)))

  run stop_run =
    toPrompting("Fresh")
      .then(doOp(mk("promptDone")))
      .then(closeAndFinish("Truncated"))
      .then(check(reason == "Truncated" and not(unknown) and not(published) and not(retrySafe)))
      .then(toPrompting("Fresh"))
      .then(doOp(mk("promptDone")))
      .then(closeAndFinish("Refused"))
      .then(check(reason == "Refused" and not(published)))
      .then(toPrompting("Fresh"))
      .then(doOp(mk("promptDone")))
      .then(closeAndFinish("Unrecognized"))
      .then(check(reason == "Unverified" and unknown and not(published) and not(retrySafe)))

  run cleanup_run =
    toPrompting("Fresh")
      .then(doOp(mk("promptDone")))
      .then(doOp(mk("closeStart")))
      .then(doOp(withKind(mk("closeDone"), "CloseTimeout")))
      .then(doOp(withStop(mk("finish"), "Completed")))
      .then(check(reason == "Cleanup_Failed" and not(published) and closes == 1 and not(retrySafe)))

  // ---------------------------------------------------------------------
  // Simulation and invariant
  // ---------------------------------------------------------------------

  action init = {
    nondet w = 0.to(2).oneOf()
    initWith(if (w == 0) "Spent" else if (w == 1) "In_Flight" else "Fresh")
  }

  action step = {
    nondet w = 0.to(3).oneOf()
    nondet k0 = KINDS.oneOf()
    nondet fl0 = Set(true, false).oneOf()
    nondet q = 0.to(12).oneOf()
    nondet st = STOPS.oneOf()
    nondet ra = 0.to(2).oneOf()
    val k = if (w < 3) "None" else k0
    val rest = if (ra == 0) "Spent" else if (ra == 1) "In_Flight" else "Fresh"
    any {
      all { cur.phase == "Idle", doOp(withRq(mk("admit"), q)) },
      all { cur.phase != "Idle" and cur.phase != "Done", doOp(mk("hostCancel")) },
      all { cur.phase == "Admitted" and cur.opens == 0, doOp(mk("openStart")) },
      all { cur.phase == "Opening", doOp(withKind(mk("openDone"), k)) },
      all { cur.phase == "Ready", doOp(mk("promptStart")) },
      all { cur.phase == "Prompting", doOp(withFlag(withKind(mk("promptDone"), k), fl0)) },
      all { cur.held and cur.closes == 0 and (cur.phase == "Ready" or cur.phase == "Prompted"),
            doOp(mk("closeStart")) },
      all { cur.phase == "Closing", doOp(withKind(mk("closeDone"), k)) },
      all { not(cur.held) and cur.phase == "Closed", doOp(withStop(mk("finish"), st)) },
      all { cur.phase == "Done", restartWith(rest) },
    }
  }

  val safe = and {
    opens <= 1,
    prompts <= opens,
    closes <= opens,
    // Retry is never advertised, and uncertainty excludes publication.
    not(retrySafe),
    not(unknown and published),
    not(unknown) or reason != "None",
    // A finished run spent its authorization and published only on success.
    phase != "Done" or auth != "Fresh",
    phase != "Done" or (published == (reason == "None")),
    phase != "Done" or not(held),
    // Success needs a prompt, a close and no cause.
    reason != "None" or (promptOk and closeRan and cause == "None"),
    // A duplicate makes no call.
    admission != "Duplicate_Dispatch" or (opens == 0 and prompts == 0 and closes == 0),
    // A refused admission never reaches the driver.
    (admission == "None" or admission == "Duplicate_Dispatch") or (opens == 0 and prompts == 0),
  }
}
