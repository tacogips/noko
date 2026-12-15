// Quint model of `noko ai run` (design.md sections 3 to 11).
//
// Written from the design and proofs/Aicli.lean, independently of machine.odin
// and decide.odin. One operation per step; the post-state records the operation
// and every input in `inp`, and every observable the replay compares.
//
// A command line is abstracted as a record of facts (Cmd), each 0/false when
// valid. The replay builds a real argv from the facts out of a static table,
// runs aicli.decide on it and compares the decision. `promptText` never
// influences the decision: it is only the bytes of the literal prompt.
//
// Enumerations are strings spelled like the Odin enum members, so the replay
// compares names. `exitCode` is -1 before Done. History variables (`hist`)
// copy the inputs that were ACCEPTED in the current process, for the invariant.
//
// Out of model scope: argument positions in diagnostics, real byte contents and
// sizes above the small model integers, the signal mechanism, the adapter and
// Miko internals, rendering. Package tests and tests/check.py cover them.
module aicli {
  // ---------------------------------------------------------------------
  // Types
  // ---------------------------------------------------------------------

  // route: "run" | "top". fault: "None" or one syntax fault. The replay puts the
  // fault's tokens first in argv (so it is the first error), except missingValue,
  // which is a trailing --model and needs model == 0 and term == false.
  // exe, wd, home: 0 ok, 1 missing, 2 not absolute.
  // model: 0 absent, 1 ok, 2 empty. deadline: 0 absent, 1 ok, 2 invalid.
  // rest: number of arguments after --. promptText: "plain" | "consent" | "help" | "marker".
  type Cmd = {
    route: str, fault: str, help: bool, version: bool, consent: bool,
    exe: int, wd: int, home: int, model: int, deadline: int,
    stdinFlag: bool, term: bool, rest: int, promptText: str
  }

  type View = {
    reason: str, stop: str, evidence: bool, turn: bool,
    cleanup: bool, unknown: bool, text: int
  }

  type Inp = {
    op: str, cmd: Cmd, status: str, bytes: int, cancelled: bool,
    budget: int, elapsed: int, view: View, late: bool, ok: bool
  }

  type Dec = { kind: str, stop: str, code: str, source: str }

  type Hist = {
    cmd: Cmd, view: View, late: bool, outcome: bool,
    stdinStatus: str, bytes: int, budget: int
  }

  type S = {
    phase: str, stop: str, launches: int, stdinReads: int, stdout: str,
    consent: str, source: str, reason: str, limitMs: int, faults: int,
    dcode: str, reqOk: bool, promptLen: int, deadlineMs: int, hist: Hist
  }

  // ---------------------------------------------------------------------
  // Constants (the model's own tables)
  // ---------------------------------------------------------------------

  val MAXP: int = 1048576
  val DEFAULT_MS: int = 300000

  val CMD_ZERO: Cmd = {
    route: "top", fault: "None", help: false, version: false, consent: false,
    exe: 0, wd: 0, home: 0, model: 0, deadline: 0,
    stdinFlag: false, term: false, rest: 0, promptText: "plain"
  }

  val VIEW_OK: View = {
    reason: "None", stop: "Completed", evidence: true, turn: true,
    cleanup: false, unknown: false, text: 2
  }

  val HIST_ZERO: Hist = {
    cmd: CMD_ZERO, view: VIEW_OK, late: false, outcome: false,
    stdinStatus: "None", bytes: 0, budget: 0
  }

  val FAULT_CODE: str -> str = Map(
    "unknown" -> "Unknown_Option",
    "duplicate" -> "Duplicate_Option",
    "remote" -> "Remote_Unsupported",
    "allRemotes" -> "Remote_Unsupported",
    "missingValue" -> "Missing_Value",
    "flagLike" -> "Flag_Like_Value",
    "flagValue" -> "Unexpected_Value",
    "helpValue" -> "Unexpected_Value",
    "stray" -> "Unexpected_Positional"
  )

  // Length in bytes of the literal prompt of each promptText.
  val PROMPT_LEN: str -> int = Map("plain" -> 5, "consent" -> 18, "help" -> 6, "marker" -> 20)

  // Deadline handed to the request by the deadline fact (invalid never runs).
  val DEADLINE_MS: int -> int = Map(0 -> 300000, 1 -> 1500, 2 -> 0)

  val EXIT: str -> int = Map(
    "None" -> 1,
    "Help" -> 0, "Version" -> 0, "Completed" -> 0,
    "Syntax" -> 2, "Unknown_Command" -> 2, "Consent_Required" -> 2,
    "Executable_Required" -> 2, "Executable_Not_Absolute" -> 2,
    "Workdir_Required" -> 2, "Workdir_Not_Absolute" -> 2,
    "Home_Required" -> 2, "Home_Not_Absolute" -> 2,
    "Model_Empty" -> 2, "Deadline_Invalid" -> 2,
    "Prompt_Conflict" -> 2, "Prompt_Required" -> 2, "Prompt_Arity" -> 2,
    "Prompt_Too_Large" -> 2, "Stdin_Terminal" -> 2, "Run_Rejected" -> 2,
    "Stdin_Failed" -> 1, "Run_Failed" -> 1, "Unverified" -> 1,
    "Output_Failed" -> 1, "Internal" -> 1,
    "Run_Blocked" -> 3, "Timed_Out" -> 124, "Cancelled" -> 130
  )

  val USAGE_STOPS: Set[str] = Set(
    "Syntax", "Unknown_Command", "Consent_Required", "Executable_Required",
    "Executable_Not_Absolute", "Workdir_Required", "Workdir_Not_Absolute",
    "Home_Required", "Home_Not_Absolute", "Model_Empty", "Deadline_Invalid",
    "Prompt_Conflict", "Prompt_Required", "Prompt_Arity", "Prompt_Too_Large"
  )

  val ZERO_EXIT: Set[str] = Set("Help", "Version", "Completed")

  // The adapter's reason to category table, restricted to the reasons the
  // model uses, then the category to stop table of design section 7.4.
  val REASON_CAT: str -> str = Map(
    "Invalid_Prompt" -> "Invalid_Input", "Invalid_Model" -> "Invalid_Input",
    "Invalid_Executable" -> "Invalid_Input",
    "Duplicate_Dispatch" -> "Policy_Blocked", "Permission_Denied" -> "Policy_Blocked",
    "Capability_Blocked" -> "Policy_Blocked",
    "Cancelled" -> "Cancelled",
    "Timed_Out" -> "Timeout",
    "Process_Failed" -> "Provider_Error", "Cleanup_Failed" -> "Provider_Error",
    "Refused" -> "Provider_Error",
    "Protocol_Failed" -> "Invalid_Output", "Truncated" -> "Invalid_Output",
    "Unverified" -> "Invalid_Output",
    "Out_Of_Memory" -> "Internal", "Contract_Violation" -> "Internal"
  )

  val CAT_STOP: str -> str = Map(
    "Invalid_Input" -> "Run_Rejected", "Policy_Blocked" -> "Run_Blocked",
    "Cancelled" -> "Cancelled", "Timeout" -> "Timed_Out",
    "Provider_Error" -> "Run_Failed", "Invalid_Output" -> "Run_Failed",
    "Internal" -> "Internal"
  )

  // ---------------------------------------------------------------------
  // Pure decision and classification
  // ---------------------------------------------------------------------

  pure def usageDec(s: str, c: str): Dec = { kind: "Usage", stop: s, code: c, source: "None" }
  val HELP_DEC: Dec = { kind: "Help", stop: "Help", code: "None", source: "None" }
  val VERSION_DEC: Dec = { kind: "Version", stop: "Version", code: "None", source: "None" }

  pure def topDecide(c: Cmd): Dec =
    if (c.fault != "None") usageDec("Syntax", FAULT_CODE.get(c.fault))
    else if (c.help) HELP_DEC
    else if (c.version) VERSION_DEC
    else usageDec("Unknown_Command", "None")

  // Section 5, rows 1 to 15 (row 16 needs a prompt above the cap; package tests).
  pure def runDecide(c: Cmd): Dec =
    if (c.fault != "None") usageDec("Syntax", FAULT_CODE.get(c.fault))
    else if (c.help) HELP_DEC
    else if (not(c.consent)) usageDec("Consent_Required", "None")
    else if (c.exe == 1) usageDec("Executable_Required", "None")
    else if (c.exe == 2) usageDec("Executable_Not_Absolute", "None")
    else if (c.wd == 1) usageDec("Workdir_Required", "None")
    else if (c.wd == 2) usageDec("Workdir_Not_Absolute", "None")
    else if (c.home == 1) usageDec("Home_Required", "None")
    else if (c.home == 2) usageDec("Home_Not_Absolute", "None")
    else if (c.model == 2) usageDec("Model_Empty", "None")
    else if (c.deadline == 2) usageDec("Deadline_Invalid", "None")
    else if (c.stdinFlag and c.term) usageDec("Prompt_Conflict", "None")
    else if (not(c.stdinFlag) and not(c.term)) usageDec("Prompt_Required", "None")
    else if (c.term and c.rest != 1) usageDec("Prompt_Arity", "None")
    else { kind: "Run", stop: "None", code: "None", source: if (c.stdinFlag) "Stdin" else "Literal" }

  pure def decideCmd(c: Cmd): Dec = if (c.route == "run") runDecide(c) else topDecide(c)

  pure def classifyM(v: View): str =
    if (v.reason == "None")
      (if (v.evidence and v.stop == "Completed" and v.turn and not(v.cleanup) and not(v.unknown) and v.text > 0)
         "Completed"
       else "Unverified")
    else CAT_STOP.get(REASON_CAT.get(v.reason))

  pure def settleM(late: bool, s: str): str =
    if (late and s == "Completed") "Cancelled" else s

  // A complete command line that passes every check (the facts of a valid run).
  pure def validRun(c: Cmd): bool = and {
    c.route == "run", c.fault == "None", not(c.help), c.consent,
    c.exe == 0, c.wd == 0, c.home == 0, c.model != 2, c.deadline != 2,
    c.stdinFlag != c.term,
    not(c.term) or c.rest == 1,
  }

  // ---------------------------------------------------------------------
  // Machine transitions (section 9)
  // ---------------------------------------------------------------------

  pure def refuse(s: S): S =
    { ...s, faults: if (s.faults < 255) s.faults + 1 else s.faults }

  pure def toReport(s: S, stop: str): S = { ...s, phase: "Report", stop: stop }

  pure def decideOp(s: S, c: Cmd): S =
    if (s.phase != "Start") refuse(s)
    else {
      val d = decideCmd(c)
      val h = { ...s.hist, cmd: c }
      if (d.kind == "Help") { ...s, phase: "Report", stop: "Help", stdout: "Help", hist: h }
      else if (d.kind == "Version") { ...s, phase: "Report", stop: "Version", stdout: "Version", hist: h }
      else if (d.kind == "Usage") { ...s, phase: "Report", stop: d.stop, dcode: d.code, hist: h }
      else {
        ...s,
        phase: if (d.source == "Stdin") "Need_Stdin" else "Ready",
        consent: "Granted",
        source: d.source,
        reqOk: true,
        promptLen: if (d.source == "Literal") PROMPT_LEN.get(c.promptText) else 0,
        deadlineMs: DEADLINE_MS.get(c.deadline),
        hist: h
      }
    }

  pure def stdinOp(s: S, st: str, n: int): S =
    if (s.phase != "Need_Stdin") refuse(s)
    else if (st == "Terminal")
      { ...toReport(s, "Stdin_Terminal"), hist: { ...s.hist, stdinStatus: st, bytes: n } }
    else {
      val t = { ...s, stdinReads: s.stdinReads + 1, hist: { ...s.hist, stdinStatus: st, bytes: n } }
      if (st == "Ok") (if (n <= MAXP) { ...t, phase: "Ready" } else toReport(t, "Prompt_Too_Large"))
      else if (st == "Too_Large") toReport(t, "Prompt_Too_Large")
      else if (st == "Failed") toReport(t, "Stdin_Failed")
      else if (st == "Cancelled") toReport(t, "Cancelled")
      else toReport(t, "Timed_Out")
    }

  pure def failOp(s: S): S =
    if (s.phase == "Need_Stdin" or s.phase == "Ready") toReport(s, "Internal") else refuse(s)

  pure def dispatchOp(s: S, cancelled: bool, b: int, e: int): S =
    if (s.phase != "Ready") refuse(s)
    else if (cancelled) toReport(s, "Cancelled")
    else if (e < b)
      { ...s, phase: "Running", launches: s.launches + 1, limitMs: b - e, hist: { ...s.hist, budget: b } }
    else toReport(s, "Timed_Out")

  pure def outcomeOp(s: S, v: View, late: bool): S =
    if (s.phase != "Running") refuse(s)
    else {
      val st = settleM(late, classifyM(v))
      { ...s, phase: "Report", reason: v.reason, stop: st,
        stdout: if (st == "Completed") "Result" else "None",
        hist: { ...s.hist, view: v, late: late, outcome: true } }
    }

  pure def writtenOp(s: S, ok: bool): S =
    if (s.phase != "Report") refuse(s)
    else if (s.stdout != "None" and not(ok)) { ...s, phase: "Done", stop: "Output_Failed" }
    else { ...s, phase: "Done" }

  val ZERO: S = {
    phase: "Start", stop: "None", launches: 0, stdinReads: 0, stdout: "None",
    consent: "Absent", source: "None", reason: "None", limitMs: 0, faults: 0,
    dcode: "None", reqOk: false, promptLen: 0, deadlineMs: 0, hist: HIST_ZERO
  }

  pure def tr(s: S, i: Inp): S =
    if (i.op == "decide") decideOp(s, i.cmd)
    else if (i.op == "stdin") stdinOp(s, i.status, i.bytes)
    else if (i.op == "fail") failOp(s)
    else if (i.op == "dispatch") dispatchOp(s, i.cancelled, i.budget, i.elapsed)
    else if (i.op == "outcome") outcomeOp(s, i.view, i.late)
    else if (i.op == "written") writtenOp(s, i.ok)
    else s

  // ---------------------------------------------------------------------
  // State variables
  // ---------------------------------------------------------------------

  var inp: Inp
  var phase: str
  var stop: str
  var exitCode: int
  var launches: int
  var stdinReads: int
  var stdout: str
  var consent: str
  var source: str
  var reason: str
  var limitMs: int
  var faults: int
  var code: str
  var dcode: str
  var reqOk: bool
  var promptLen: int
  var deadlineMs: int
  var hist: Hist

  val cur: S = {
    phase: phase, stop: stop, launches: launches, stdinReads: stdinReads, stdout: stdout,
    consent: consent, source: source, reason: reason, limitMs: limitMs, faults: faults,
    dcode: dcode, reqOk: reqOk, promptLen: promptLen, deadlineMs: deadlineMs, hist: hist
  }

  action commit(n: S, i: Inp): bool = all {
    inp' = i,
    phase' = n.phase,
    stop' = n.stop,
    exitCode' = if (n.phase == "Done") EXIT.get(n.stop) else -1,
    launches' = n.launches,
    stdinReads' = n.stdinReads,
    stdout' = n.stdout,
    consent' = n.consent,
    source' = n.source,
    reason' = n.reason,
    limitMs' = n.limitMs,
    faults' = n.faults,
    code' = if (n.stop == "Syntax") n.dcode else "None",
    dcode' = n.dcode,
    reqOk' = n.reqOk,
    promptLen' = n.promptLen,
    deadlineMs' = n.deadlineMs,
    hist' = n.hist,
  }

  // ---------------------------------------------------------------------
  // Input constructors
  // ---------------------------------------------------------------------

  pure def mk(o: str): Inp = {
    op: o, cmd: CMD_ZERO, status: "Ok", bytes: 0, cancelled: false,
    budget: 5, elapsed: 0, view: VIEW_OK, late: false, ok: true
  }

  pure def decideI(c: Cmd): Inp = { ...mk("decide"), cmd: c }
  pure def stdinI(st: str, n: int): Inp = { ...mk("stdin"), status: st, bytes: n }
  pure def dispatchI(c: bool, b: int, e: int): Inp = { ...mk("dispatch"), cancelled: c, budget: b, elapsed: e }
  pure def outcomeI(v: View, l: bool): Inp = { ...mk("outcome"), view: v, late: l }
  pure def writtenI(ok: bool): Inp = { ...mk("written"), ok: ok }

  action doOp(i: Inp): bool = commit(tr(cur, i), i)

  action initOp: bool = commit(ZERO, mk("init"))

  // A new process: fresh machine. The replay re-initializes.
  action resetOp: bool = commit(ZERO, mk("reset"))

  // A named case asserts a condition and records a state that changes nothing.
  action check(c: bool): bool = all {
    assert(c),
    commit(cur, { ...inp, op: "check" }),
  }

  // ---------------------------------------------------------------------
  // Commands
  // ---------------------------------------------------------------------

  val RUN_LIT: Cmd = {
    route: "run", fault: "None", help: false, version: false, consent: true,
    exe: 0, wd: 0, home: 0, model: 1, deadline: 1,
    stdinFlag: false, term: true, rest: 1, promptText: "plain"
  }
  val RUN_STDIN: Cmd = { ...RUN_LIT, stdinFlag: true, term: false, rest: 0 }
  val TOP_HELP: Cmd = { ...CMD_ZERO, help: true }
  val TOP_VERSION: Cmd = { ...CMD_ZERO, version: true }

  val CMDS: Set[Cmd] = Set(
    RUN_LIT,
    RUN_STDIN,
    { ...RUN_LIT, model: 0, deadline: 0 },
    { ...RUN_LIT, promptText: "consent" },
    { ...RUN_LIT, promptText: "help" },
    { ...RUN_LIT, promptText: "marker" },
    { ...RUN_LIT, help: true },
    { ...RUN_LIT, consent: false, promptText: "consent" },
    { ...RUN_LIT, exe: 1 },
    { ...RUN_LIT, exe: 2 },
    { ...RUN_LIT, wd: 1 },
    { ...RUN_LIT, wd: 2 },
    { ...RUN_LIT, home: 1 },
    { ...RUN_LIT, home: 2 },
    { ...RUN_LIT, model: 2 },
    { ...RUN_LIT, deadline: 2 },
    { ...RUN_LIT, stdinFlag: true },
    { ...RUN_LIT, term: false, rest: 0 },
    { ...RUN_LIT, rest: 2 },
    { ...RUN_LIT, fault: "unknown" },
    { ...RUN_LIT, fault: "duplicate" },
    { ...RUN_LIT, fault: "remote" },
    { ...RUN_LIT, fault: "allRemotes" },
    { ...RUN_LIT, fault: "flagLike" },
    { ...RUN_LIT, fault: "flagValue" },
    { ...RUN_LIT, fault: "helpValue" },
    { ...RUN_LIT, fault: "stray" },
    { ...RUN_STDIN, model: 0, fault: "missingValue" },
    TOP_HELP,
    TOP_VERSION,
    { ...CMD_ZERO, fault: "unknown" },
    { ...CMD_ZERO, fault: "duplicate" },
    { ...CMD_ZERO, fault: "remote" },
    { ...CMD_ZERO, fault: "stray" },
    CMD_ZERO
  )

  val VIEWS: Set[View] = Set(
    VIEW_OK,
    { ...VIEW_OK, reason: "Timed_Out", stop: "Absent", evidence: false, turn: false, text: 0 },
    { ...VIEW_OK, reason: "Cancelled", stop: "Absent", evidence: false, turn: false, text: 0 },
    { ...VIEW_OK, reason: "Invalid_Model", stop: "Absent", evidence: false, turn: false, text: 0 },
    { ...VIEW_OK, reason: "Permission_Denied", stop: "Absent", evidence: false, turn: false, text: 0 },
    { ...VIEW_OK, reason: "Process_Failed", stop: "Absent", evidence: false, turn: false, text: 0 },
    { ...VIEW_OK, reason: "Truncated", stop: "Truncated", evidence: false, text: 0 },
    { ...VIEW_OK, reason: "Out_Of_Memory", stop: "Absent", evidence: false, turn: false, text: 0 },
    { ...VIEW_OK, stop: "Absent" },
    { ...VIEW_OK, stop: "Truncated" },
    { ...VIEW_OK, evidence: false },
    { ...VIEW_OK, turn: false },
    { ...VIEW_OK, cleanup: true },
    { ...VIEW_OK, unknown: true },
    { ...VIEW_OK, text: 0 }
  )

  val STDIN_STATUSES: Set[str] = Set("Ok", "Terminal", "Too_Large", "Failed", "Cancelled", "Timed_Out")

  // ---------------------------------------------------------------------
  // Simulation: every operation is enabled in every phase (refusals included)
  // ---------------------------------------------------------------------

  action init = initOp

  action step = {
    nondet c = CMDS.oneOf()
    nondet st = STDIN_STATUSES.oneOf()
    nondet n = Set(0, 5, MAXP, MAXP + 1).oneOf()
    nondet cancelled = Set(false, true).oneOf()
    nondet b = Set(1, 5, 300000).oneOf()
    nondet e = Set(0, 1, 5, 300000).oneOf()
    nondet v = VIEWS.oneOf()
    nondet late = Set(false, true).oneOf()
    nondet ok = Set(false, true).oneOf()
    any {
      doOp(decideI(c)),
      doOp(stdinI(st, n)),
      doOp(mk("fail")),
      doOp(dispatchI(cancelled, b, e)),
      doOp(outcomeI(v, late)),
      doOp(writtenI(ok)),
      resetOp,
    }
  }

  // ---------------------------------------------------------------------
  // Invariant (section 11), written from the statements
  // ---------------------------------------------------------------------

  val safe = and {
    // S1 single use
    launches <= 1,
    stdinReads <= 1,
    // S2 no effect without a valid run command
    launches + stdinReads == 0 or validRun(hist.cmd),
    // S3 consent comes from the options only
    launches == 0 or hist.cmd.consent,
    // S4 stdin only when requested and not a terminal
    stdinReads == 0 or (hist.cmd.stdinFlag and not(hist.cmd.term) and hist.stdinStatus != "Terminal"),
    // S5 a launch has exactly one prompt
    launches == 0 or
      (hist.cmd.term and hist.cmd.rest == 1 and stdinReads == 0) or
      (hist.cmd.stdinFlag and stdinReads == 1 and hist.stdinStatus == "Ok" and hist.bytes <= MAXP),
    // S6 a result needs a verified, non-late outcome
    stdout != "Result" or (and {
      launches == 1, reason == "None", hist.outcome, not(hist.late),
      hist.view.reason == "None", hist.view.evidence, hist.view.stop == "Completed",
      hist.view.turn, not(hist.view.cleanup), not(hist.view.unknown), hist.view.text > 0,
    }),
    // S6b a late cancel withholds a completion
    not(hist.outcome and hist.late and classifyM(hist.view) == "Completed") or
      (stop == "Cancelled" and stdout == "None"),
    // S7 stdout kinds
    stdout == "None" or Set("Help", "Version", "Completed", "Output_Failed").contains(stop),
    // S8 exit zero exactly for help, version and completion
    phase != "Done" or ((exitCode == 0) == ZERO_EXIT.contains(stop)),
    stop != "Completed" or stdout == "Result",
    // S9 exit table, and -1 before Done
    phase != "Done" or exitCode == EXIT.get(stop),
    phase == "Done" or exitCode == -1,
    // S10 argv stops never launch
    not(USAGE_STOPS.contains(stop) or stop == "Stdin_Terminal" or stop == "Stdin_Failed") or launches == 0,
    // S11 the deadline handed down is the remainder within 1 ..= budget
    launches == 0 or (limitMs >= 1 and limitMs <= hist.budget),
    launches == 1 or limitMs == 0,
    // S12 a reason exists only after a launch
    reason == "None" or launches == 1,
  }

  // ---------------------------------------------------------------------
  // Named cases
  // ---------------------------------------------------------------------

  // The deterministic positive run: one literal prompt, one verified turn.
  run success_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI(VIEW_OK, false)))
      .then(doOp(writtenI(true)))
      .then(check(phase == "Done" and exitCode == 0 and stdout == "Result" and launches == 1
                  and reqOk and promptLen == 5 and deadlineMs == 1500))

  run stdin_success_run =
    initOp
      .then(doOp(decideI(RUN_STDIN)))
      .then(doOp(stdinI("Ok", 12)))
      .then(doOp(dispatchI(false, 300000, 20)))
      .then(doOp(outcomeI(VIEW_OK, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Result" and launches == 1 and stdinReads == 1
                  and limitMs == 299980))

  run help_run =
    initOp
      .then(doOp(decideI(TOP_HELP)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Help" and launches == 0 and stdinReads == 0))

  // Help wins over every other check of a run command.
  run help_in_run_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, help: true, consent: false, exe: 2 })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Help" and launches == 0))

  // A prompt that spells --help or --authorize-launch is data.
  run help_in_prompt_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, promptText: "help" })))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI(VIEW_OK, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Result" and promptLen == 6 and launches == 1))

  run version_run =
    initOp
      .then(doOp(decideI(TOP_VERSION)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Version" and launches == 0))

  run unknown_option_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, fault: "unknown" })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Syntax" and code == "Unknown_Option" and launches == 0))

  run duplicate_option_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, fault: "duplicate" })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Duplicate_Option" and launches == 0))

  run remote_rejected_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, fault: "remote" })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Remote_Unsupported" and launches == 0))
      .then(initOp)
      .then(doOp(decideI({ ...RUN_LIT, fault: "allRemotes" })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Remote_Unsupported" and launches == 0))

  // The only option-like text that could grant consent is in the prompt.
  run no_consent_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, consent: false })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Consent_Required" and launches == 0 and consent == "Absent"))

  run prompt_consent_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, consent: false, promptText: "consent" })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Consent_Required" and launches == 0 and consent == "Absent"))

  run relative_executable_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, exe: 2 })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Executable_Not_Absolute" and launches == 0))

  run bad_deadline_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, deadline: 2 })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Deadline_Invalid" and launches == 0))

  run prompt_conflict_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, stdinFlag: true })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Prompt_Conflict" and launches == 0 and stdinReads == 0))

  run prompt_arity_run =
    initOp
      .then(doOp(decideI({ ...RUN_LIT, rest: 2 })))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Prompt_Arity" and launches == 0))

  run stdin_terminal_run =
    initOp
      .then(doOp(decideI(RUN_STDIN)))
      .then(doOp(stdinI("Terminal", 0)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Stdin_Terminal" and launches == 0 and stdinReads == 0))

  run stdin_too_large_run =
    initOp
      .then(doOp(decideI(RUN_STDIN)))
      .then(doOp(stdinI("Ok", MAXP + 1)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Prompt_Too_Large" and launches == 0 and stdinReads == 1))

  run stdin_cancel_run =
    initOp
      .then(doOp(decideI(RUN_STDIN)))
      .then(doOp(stdinI("Cancelled", 3)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 130 and stdout == "None" and launches == 0))

  run dispatch_cancel_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(true, 300000, 0)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 130 and launches == 0))

  run dispatch_timeout_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 5, 5)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 124 and launches == 0))

  run timeout_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI({ ...VIEW_OK, reason: "Timed_Out", stop: "Absent", evidence: false, turn: false, text: 0 }, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 124 and stdout == "None" and launches == 1 and reason == "Timed_Out"))

  run cancel_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI({ ...VIEW_OK, reason: "Cancelled", stop: "Absent", evidence: false, turn: false, text: 0 }, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 130 and stdout == "None" and launches == 1))

  // A signal after the adapter's last poll withholds a verified answer.
  run late_cancel_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI(VIEW_OK, true)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 130 and stdout == "None" and stop == "Cancelled"))

  // A deadline stays a deadline even when a signal also arrived late.
  run late_timeout_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI({ ...VIEW_OK, reason: "Timed_Out", stop: "Absent", evidence: false, turn: false, text: 0 }, true)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 124 and stdout == "None"))

  run unverified_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI({ ...VIEW_OK, stop: "Absent" }, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 1 and stop == "Unverified" and stdout == "None"))

  run truncated_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI({ ...VIEW_OK, reason: "Truncated", stop: "Truncated", evidence: false, text: 0 }, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 1 and stop == "Run_Failed" and stdout == "None"))

  run blocked_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI({ ...VIEW_OK, reason: "Permission_Denied", stop: "Absent", evidence: false, turn: false, text: 0 }, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 3 and stdout == "None"))

  run output_failed_run =
    initOp
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(dispatchI(false, 300000, 0)))
      .then(doOp(outcomeI(VIEW_OK, false)))
      .then(doOp(writtenI(false)))
      .then(check(exitCode == 1 and stop == "Output_Failed" and stdout == "Result"))

  // Out-of-order calls change nothing but the fault counter.
  run out_of_order_run =
    initOp
      .then(doOp(dispatchI(false, 5, 0)))
      .then(doOp(stdinI("Ok", 1)))
      .then(doOp(outcomeI(VIEW_OK, false)))
      .then(doOp(writtenI(true)))
      .then(check(phase == "Start" and faults == 4 and launches == 0 and exitCode == -1))
      .then(doOp(decideI(RUN_LIT)))
      .then(doOp(decideI(RUN_LIT)))
      .then(check(phase == "Ready" and faults == 5 and launches == 0))
}
