// Quint model of adapter entry authority and client deadline outcomes.
//
// Written from docs/migration/noko-agent-route-types.md, independently of
// plan.odin and machine.odin. One operation per step. `inp` records the
// operation and its inputs and `st` every observable that entry_test.odin
// compares with the production admission, expiry rule, machine and classifier.
// Enumerations are strings spelled like the Odin enum members.
//
// The request faults f1 and f2 name one violated rule each. The event budget is
// one event, so the second accepted delta exceeds it.
module entry {
  type Inp = { op: str, entry: str, route: str, f1: str, f2: str, kind: str, code: int, flag: bool }

  type S = {
    phase: str, cause: str, admission: str, innerErr: str, reason: str,
    events: int, late: int, prompts: int, closes: int, promptOk: bool, violation: bool
  }

  pure val ZERO: S = {
    phase: "Idle", cause: "None", admission: "None", innerErr: "None", reason: "Pending",
    events: 0, late: 0, prompts: 0, closes: 0, promptOk: false, violation: false
  }

  pure val PROTOCOL: Set[str] = Set("Pi_Rpc", "Cursor_Acp", "Kiro_Acp", "OpenCode_Acp", "Muse_Acp")
  pure val HTTP_ROUTES: Set[str] = Set("Cursor_Api", "OpenAi", "Anthropic", "Gemini", "OpenRouter")

  // The routes whose client deadline report belongs to the adapter.
  pure def ownsClock(e: str, r: str): bool =
    (e == "Antigravity" and r == "Antigravity") or
    (e == "Protocol" and PROTOCOL.contains(r)) or
    (e == "Cursor" and r == "Cursor")

  pure def eligible(e: str, r: str): bool =
    r == "Claude_Code" or r == "Codex" or ownsClock(e, r) or (e == "HTTP" and HTTP_ROUTES.contains(r))

  pure def refusal(i: Inp): str = {
    val f = Set(i.f1, i.f2)
    if (not(eligible(i.entry, i.route))) "Unsupported_Route"
    else if (f.contains("foreign")) "Authorization_Mismatch"
    else if (f.contains("noPerm")) "Permission_Required"
    else if (f.contains("escalate")) "Permission_Escalation"
    else if (f.contains("tools")) "Tools_Unavailable"
    else if (f.contains("feature")) "Unsupported_Feature"
    else if (HTTP_ROUTES.contains(i.route) and f.contains("env")) "Environment_Not_Allowed"
    else if (f.contains("badPrompt")) "Invalid_Prompt"
    else if (f.contains("badModel")) "Invalid_Model"
    else if (i.route != "Claude_Code" and f.contains("unequal")) "Authorization_Mismatch"
    else if (f.contains("env")) "Environment_Not_Allowed"
    else if (f.contains("badLimits")) "Invalid_Limits"
    else if (f.contains("cancel")) "Cancelled"
    else "None"
  }

  pure val CAUSE_REASON: str -> str = Map(
    "Host_Cancel" -> "Cancelled",
    "Sink_Closed" -> "Sink_Closed",
    "Deadline" -> "Timed_Out",
    "Event_Limit" -> "Output_Exceeded",
    "Permission_Denied" -> "Permission_Denied"
  )

  pure val KIND_REASON: str -> str = Map(
    "Cancelled" -> "Driver_Cancelled",
    "Transport" -> "Transport_Failed",
    "Protocol" -> "Protocol_Failed"
  )

  pure def classify(s: S): str =
    if (s.admission != "None") s.admission
    else if (s.violation) "Contract_Violation"
    else if (s.cause != "None") CAUSE_REASON.get(s.cause)
    else if (s.innerErr != "None") KIND_REASON.get(s.innerErr)
    else "None"

  pure def latch(s: S, c: str): S =
    if (s.cause == "None" and s.phase != "Idle" and s.phase != "Done") { ...s, cause: c } else s

  pure def live(p: str): bool = Set("Admitted", "Opening", "Ready", "Prompting").contains(p)

  pure def onEvent(s: S, denied: bool): S =
    if (s.phase != "Prompting") { ...s, violation: true, late: s.late + 1 }
    else if (s.cause != "None") { ...s, late: s.late + 1 }
    else if (denied) { ...s, cause: "Permission_Denied" }
    else if (s.events >= 1) { ...s, cause: "Event_Limit" }
    else { ...s, events: s.events + 1 }

  pure def onPromptDone(s: S, i: Inp): S =
    if (i.kind == "None") { ...s, promptOk: true, phase: "Prompted" }
    else {
      val local = ownsClock(i.entry, i.route) and i.kind == "Transport" and i.code == -1001
      val cause = if ((i.flag or local) and s.cause == "None") "Deadline" else s.cause
      { ...s, innerErr: i.kind, cause: cause, phase: "Prompted" }
    }

  pure def tr(s: S, i: Inp): S =
    if (i.op == "admit") {
      val p = refusal(i)
      if (p == "None") { ...s, phase: "Admitted" } else { ...s, admission: p, phase: "Closed" }
    }
    else if (i.op == "openStart") {
      if (s.cause != "None") { ...s, phase: "Closed" } else { ...s, phase: "Opening" }
    }
    else if (i.op == "openDone") { ...s, phase: "Ready" }
    else if (i.op == "promptStart") {
      if (s.cause != "None") { ...s, phase: "Prompted" } else { ...s, phase: "Prompting", prompts: 1 }
    }
    else if (i.op == "delta") onEvent(s, false)
    else if (i.op == "deny") onEvent(s, true)
    else if (i.op == "clock") { if (i.flag and live(s.phase)) latch(s, "Deadline") else s }
    else if (i.op == "hostCancel") latch(s, "Host_Cancel")
    else if (i.op == "sinkRefuse") latch(s, "Sink_Closed")
    else if (i.op == "promptDone") onPromptDone(s, i)
    else if (i.op == "closeStart") { ...s, phase: "Closing" }
    else if (i.op == "closeDone") { ...s, phase: "Closed", closes: s.closes + 1 }
    else if (i.op == "finish") { ...s, phase: "Done", reason: classify(s) }
    else s

  var inp: Inp
  var st: S

  pure val BLANK: Inp = {
    op: "init", entry: "Plain", route: "Claude_Code", f1: "none", f2: "none", kind: "None", code: 0, flag: false
  }

  action init = all { inp' = BLANK, st' = ZERO }

  action perform(i: Inp): bool = all { inp' = i, st' = tr(st, i) }

  // Later operations keep the entry and route of the admitted request.
  action doAdmit(e: str, r: str, f1: str, f2: str): bool =
    perform({ ...BLANK, op: "admit", entry: e, route: r, f1: f1, f2: f2 })
  action doOp(name: str): bool = perform({ ...BLANK, op: name, entry: inp.entry, route: inp.route })
  action doClock: bool = perform({ ...BLANK, op: "clock", entry: inp.entry, route: inp.route, flag: true })
  action doPromptDone(k: str, c: int, sampled: bool): bool =
    perform({ ...BLANK, op: "promptDone", entry: inp.entry, route: inp.route, kind: k, code: c, flag: sampled })

  run prompting(e, r) =
    init
      .then(doAdmit(e, r, "none", "none"))
      .then(doOp("openStart"))
      .then(doOp("openDone"))
      .then(doOp("promptStart"))

  action doCloseStart: bool = doOp("closeStart")
  action doCloseDone: bool = doOp("closeDone")
  action doFinish: bool = doOp("finish")

  run mismatch_run =
    init.then(doAdmit("Cursor", "Antigravity", "none", "none")).then(doFinish)
      .expect(st.reason == "Unsupported_Route")

  run competing_run =
    init.then(doAdmit("Plain", "Claude_Code", "noPerm", "badLimits")).then(doFinish)
      .expect(st.reason == "Permission_Required")

  run http_order_run =
    init.then(doAdmit("HTTP", "OpenAi", "env", "badPrompt")).then(doFinish)
      .expect(st.reason == "Environment_Not_Allowed")

  run antigravity_local_run =
    prompting("Antigravity", "Antigravity")
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Timed_Out")

  run protocol_local_run =
    prompting("Protocol", "Pi_Rpc")
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Timed_Out")

  run cursor_local_run =
    prompting("Cursor", "Cursor")
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Timed_Out")

  run peer_run =
    prompting("Protocol", "Muse_Acp")
      .then(doPromptDone("Protocol", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Protocol_Failed")

  run adjacent_run =
    prompting("Protocol", "Pi_Rpc")
      .then(doPromptDone("Transport", -1000, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Transport_Failed")

  run plain_run =
    prompting("Plain", "Claude_Code")
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Transport_Failed")

  run http_code_run =
    prompting("HTTP", "OpenAi")
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Transport_Failed")

  run denial_then_expiry_run =
    prompting("Protocol", "Pi_Rpc")
      .then(doOp("deny"))
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Permission_Denied")

  run expiry_then_denial_run =
    prompting("Protocol", "Muse_Acp")
      .then(doClock)
      .then(doOp("deny"))
      .then(doPromptDone("Cancelled", 0, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Timed_Out" and st.late == 1)

  run outside_denial_run =
    init
      .then(doAdmit("Protocol", "Pi_Rpc", "none", "none"))
      .then(doOp("openStart"))
      .then(doOp("openDone"))
      .then(doOp("deny"))
      .then(doOp("promptStart"))
      .then(doPromptDone("None", 0, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Contract_Violation")

  run cancel_run =
    prompting("Antigravity", "Antigravity")
      .then(doOp("hostCancel"))
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Cancelled")

  run success_stale_run =
    prompting("Protocol", "Pi_Rpc")
      .then(doPromptDone("None", 0, true))
      .then(doClock)
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "None")

  run sink_run =
    prompting("Protocol", "Pi_Rpc")
      .then(doOp("delta"))
      .then(doOp("sinkRefuse"))
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Sink_Closed")

  run limit_run =
    prompting("Protocol", "Muse_Acp")
      .then(doOp("delta"))
      .then(doOp("delta"))
      .then(doPromptDone("Transport", -1001, false))
      .then(doCloseStart).then(doCloseDone).then(doFinish)
      .expect(st.reason == "Output_Exceeded")
}
