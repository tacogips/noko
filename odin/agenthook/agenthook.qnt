// Quint model of one local hook receipt at a time against one journal
// (docs/migration/noko-agent-hook-events.md).
//
// Each action records its name and inputs, then every observable.
// odin/agenthook/replay applies each step to the public production procedures
// from the decoded inputs alone and compares every field. `safe` is written from
// the design text and does not call the transition functions.
module agenthook {
  type St = {
    phase: str, kind: str, status: str, failureName: str,
    vendorOut: str, eventOut: str, sessionOut: str, preview: bool, required: bool,
    journalSize: int, prior: int, attempts: int, committed: int, acked: int,
    owned: bool, sinkResult: str
  }

  type In = {
    vendor: str, source: str, read: str, json: str, shape: str, event: str,
    recording: str, strict: bool, context: str, line: int, fill: int,
    locked: bool, written: bool, synced: bool, restored: bool
  }

  var op: str
  var inVendor: str
  var inSource: str
  var inRead: str
  var inJson: str
  var inShape: str
  var inEvent: str
  var inRecording: str
  var inStrict: bool
  var inContext: str
  var inLine: int
  var inFill: int
  var inLocked: bool
  var inWritten: bool
  var inSynced: bool
  var inRestored: bool

  var phase: str
  var kind: str
  var status: str
  var failureName: str
  var vendorOut: str
  var eventOut: str
  var sessionOut: str
  var preview: bool
  var required: bool
  var journalSize: int
  var prior: int
  var attempts: int
  var committed: int
  var acked: int
  var owned: bool
  var sinkResult: str

  pure val CAPACITY = 16777216
  pure val LINE_CAP = 4096

  pure val NONE_IN: In = {
    vendor: "", source: "", read: "", json: "", shape: "", event: "",
    recording: "", strict: false, context: "", line: 0, fill: 0,
    locked: false, written: false, synced: false, restored: false
  }

  pure val START: St = {
    phase: "idle", kind: "", status: "", failureName: "None",
    vendorOut: "", eventOut: "", sessionOut: "", preview: false, required: false,
    journalSize: 0, prior: 0, attempts: 0, committed: 0, acked: 0,
    owned: false, sinkResult: ""
  }

  pure def canonical(name: str): str =
    if (name == "SessionStart") "SessionStart"
    else if (name == "pre-tool-use") "PreToolUse"
    else if (name == "before_tool") "BeforeTool"
    else "[REDACTED]"

  pure def hardFailure(x: In): str =
    if (x.source != "dry" and x.read == "failed") "Input"
    else if (x.source != "dry" and x.read == "large") "TooLarge"
    else if (x.source != "dry" and x.json == "invalid") "InvalidJson"
    else if (x.recording == "bogus") "InvalidControls"
    else "None"

  pure def softFailure(x: In): str =
    if (x.source != "dry" and x.shape != "good") "InvalidPayload"
    else if (x.context == "missing") "MissingContext"
    else "None"

  // A new request clears the previous answer and keeps the journal facts.
  pure def blank(s: St): St = {
    ...s, phase: "done", kind: "", status: "", failureName: "None",
    vendorOut: "", eventOut: "", sessionOut: "", preview: false, required: false,
    prior: s.journalSize, sinkResult: ""
  }

  pure def requestOp(s: St, x: In): St =
    val b = blank(s)
    val hard = hardFailure(x)
    val soft = softFailure(x)
    val must = x.strict or x.recording == "required"
    if (hard != "None") { ...b, kind: "Fail", status: "Failed", failureName: hard }
    else if (x.recording == "off") { ...b, kind: "Skip", status: "Skipped" }
    else if (soft != "None")
      (if (must) { ...b, kind: "Fail", status: "Failed", failureName: soft, required: true }
       else { ...b, kind: "Skip", status: "Skipped" })
    else if (x.source == "dry")
      { ...b, kind: "Preview", status: "Ok", preview: true, required: must,
        vendorOut: x.vendor, eventOut: "SessionStart", sessionOut: "dry-run" }
    else
      // The receipt fields wait in the state until the sink answers.
      { ...b, phase: "pending", kind: "Append", required: must, attempts: s.attempts + 1,
        vendorOut: x.vendor, eventOut: canonical(x.event) }

  pure def settleOp(s: St): St =
    val done = { ...s, phase: "done", owned: false }
    if (s.sinkResult == "Confirmed")
      { ...done, status: "Ok", sessionOut: "[REDACTED]", acked: s.acked + 1 }
    else if (s.sinkResult == "Refused" and not(s.required))
      { ...done, status: "Skipped", vendorOut: "", eventOut: "" }
    else
      { ...done, status: "Failed", failureName: "Sink", vendorOut: "", eventOut: "" }

  pure def lockOp(s: St, locked: bool): St =
    if (locked) { ...s, phase: "locked", owned: true }
    else settleOp({ ...s, sinkResult: "Refused" })

  pure def admitOp(s: St, line: int): St =
    if (line > 0 and line <= LINE_CAP and s.journalSize + line <= CAPACITY) { ...s, phase: "admitted" }
    else { ...s, phase: "releasing", sinkResult: "Refused" }

  pure def commitOp(s: St, line: int, written: bool, synced: bool, restored: bool): St =
    if (written and synced)
      { ...s, phase: "releasing", sinkResult: "Confirmed", journalSize: s.journalSize + line, committed: s.committed + 1 }
    else
      { ...s, phase: "releasing", sinkResult: if (restored) "Refused" else "Uncertain" }

  val cur: St = {
    phase: phase, kind: kind, status: status, failureName: failureName,
    vendorOut: vendorOut, eventOut: eventOut, sessionOut: sessionOut, preview: preview, required: required,
    journalSize: journalSize, prior: prior, attempts: attempts, committed: committed, acked: acked,
    owned: owned, sinkResult: sinkResult
  }

  action publish(name: str, x: In, s: St): bool = all {
    op' = name,
    inVendor' = x.vendor, inSource' = x.source, inRead' = x.read, inJson' = x.json, inShape' = x.shape,
    inEvent' = x.event, inRecording' = x.recording, inStrict' = x.strict, inContext' = x.context,
    inLine' = x.line, inFill' = x.fill, inLocked' = x.locked, inWritten' = x.written,
    inSynced' = x.synced, inRestored' = x.restored,
    phase' = s.phase, kind' = s.kind, status' = s.status, failureName' = s.failureName,
    vendorOut' = s.vendorOut, eventOut' = s.eventOut, sessionOut' = s.sessionOut,
    preview' = s.preview, required' = s.required, journalSize' = s.journalSize, prior' = s.prior,
    attempts' = s.attempts, committed' = s.committed, acked' = s.acked, owned' = s.owned,
    sinkResult' = s.sinkResult,
  }

  action init: bool = publish("init", NONE_IN, START)

  val quiet: bool = phase == "idle" or phase == "done"

  action startRequest(x: In): bool = all {
    quiet,
    publish("request", x, requestOp(cur, x)),
  }

  action takeLock(locked: bool): bool = all {
    phase == "pending",
    publish("lock", { ...NONE_IN, locked: locked }, lockOp(cur, locked)),
  }

  action admitLine(line: int): bool = all {
    phase == "locked",
    publish("admit", { ...NONE_IN, line: line }, admitOp(cur, line)),
  }

  // The committed length is the admitted one, still held in inLine.
  action commitLine(written: bool, synced: bool, restored: bool): bool = all {
    phase == "admitted",
    publish("commit", { ...NONE_IN, line: inLine, written: written, synced: synced, restored: restored },
      commitOp(cur, inLine, written, synced, restored)),
  }

  action releaseJournal: bool = all {
    phase == "releasing",
    publish("release", NONE_IN, settleOp(cur)),
  }

  // The environment changes the journal length between requests.
  action fillJournal(total: int): bool = all {
    quiet,
    publish("fill", { ...NONE_IN, fill: total }, { ...cur, journalSize: total }),
  }

  pure def request(vendor: str, source: str, event: str, recording: str, strict: bool, context: str): In = {
    ...NONE_IN, vendor: vendor, source: source, read: "ok", json: "valid", shape: "good",
    event: event, recording: recording, strict: strict, context: context
  }

  pure val PLAIN: In = request("claude", "stdin", "SessionStart", "", false, "full")

  action step: bool = {
    nondet vendor = Set("claude", "codex", "cursor", "gemini").oneOf()
    nondet source = Set("stdin", "file", "dry").oneOf()
    nondet read = Set("ok", "ok", "ok", "failed", "large").oneOf()
    nondet body = Set("valid", "valid", "valid", "invalid").oneOf()
    nondet shape = Set("good", "good", "no_session", "no_cwd", "bad_model", "bad_transcript").oneOf()
    nondet event = Set("SessionStart", "pre-tool-use", "before_tool", "mystery").oneOf()
    nondet recording = Set("", "auto", "required", "off", "bogus").oneOf()
    nondet strict = Set(true, false).oneOf()
    nondet context = Set("full", "full", "fallback", "missing").oneOf()
    nondet line = Set(0, 1, 100, 4096, 4097).oneOf()
    nondet total = Set(0, 100, 16773120, 16777116, 16777215, 16777216).oneOf()
    nondet locked = Set(true, true, false).oneOf()
    nondet written = Set(true, true, false).oneOf()
    nondet synced = Set(true, true, false).oneOf()
    nondet restored = Set(true, false).oneOf()
    any {
      startRequest({ ...NONE_IN, vendor: vendor, source: source, read: read, json: body, shape: shape,
        event: event, recording: recording, strict: strict, context: context }),
      startRequest({ ...PLAIN, vendor: vendor, event: event, strict: strict }),
      takeLock(locked),
      admitLine(line),
      commitLine(written, synced, restored),
      releaseJournal,
      fillJournal(total),
    }
  }

  val safe: bool = and {
    journalSize >= 0, journalSize <= CAPACITY,
    acked <= committed, committed <= attempts,
    phase == "done" implies acked == committed,
    owned == (phase == "locked" or phase == "admitted" or phase == "releasing"),
    (status == "Ok" and not(preview)) implies sinkResult == "Confirmed",
    preview implies (not(owned) and phase == "done"),
    (status == "Skipped" or status == "Failed") implies (vendorOut == "" and sessionOut == ""),
    (op == "request" and inRecording == "off" and failureName == "None") implies status == "Skipped",
  }

  // Deterministic witnesses.
  run preview_run = init
    .then(startRequest(request("codex", "dry", "", "", false, "full"))).expect(status == "Ok" and preview and attempts == 0)
    .then(startRequest(request("claude", "dry", "", "required", false, "missing"))).expect(failureName == "MissingContext")
    .then(startRequest(request("cursor", "dry", "", "", false, "missing"))).expect(status == "Skipped" and committed == 0)

  run off_run = init
    .then(startRequest({ ...PLAIN, recording: "off", strict: true, shape: "no_session" })).expect(status == "Skipped")
    .then(startRequest({ ...PLAIN, recording: "off", json: "invalid" })).expect(failureName == "InvalidJson")
    .then(startRequest({ ...PLAIN, recording: "off", read: "large" })).expect(failureName == "TooLarge")

  run strict_run = init
    .then(startRequest({ ...PLAIN, strict: true, shape: "bad_model" })).expect(failureName == "InvalidPayload")
    .then(startRequest({ ...PLAIN, shape: "no_cwd" })).expect(status == "Skipped")
    .then(startRequest({ ...PLAIN, recording: "required", context: "missing" })).expect(failureName == "MissingContext")
    .then(startRequest({ ...PLAIN, recording: "bogus" })).expect(failureName == "InvalidControls")
    .then(startRequest({ ...PLAIN, read: "failed" })).expect(failureName == "Input")

  run append_run = init
    .then(startRequest(PLAIN)).expect(phase == "pending" and acked == 0)
    .then(takeLock(true)).expect(owned)
    .then(admitLine(100)).expect(phase == "admitted" and acked == 0)
    .then(commitLine(true, true, false)).expect(committed == 1 and acked == 0)
    .then(releaseJournal).expect(status == "Ok" and acked == 1 and not(owned) and journalSize == 100)

  run edge_run = init
    .then(fillJournal(16777116))
    .then(startRequest(PLAIN)).then(takeLock(true)).then(admitLine(100)).expect(phase == "admitted")
    .then(commitLine(true, true, false)).then(releaseJournal).expect(journalSize == CAPACITY)
    .then(startRequest({ ...PLAIN, recording: "required" })).then(takeLock(true)).then(admitLine(1))
    .then(releaseJournal).expect(failureName == "Sink" and journalSize == CAPACITY)

  run refusal_run = init
    .then(startRequest(PLAIN)).then(takeLock(false)).expect(status == "Skipped" and not(owned))
    .then(startRequest(PLAIN)).then(takeLock(true)).then(admitLine(4097)).then(releaseJournal).expect(status == "Skipped")
    .then(startRequest(PLAIN)).then(takeLock(true)).then(admitLine(100))
    .then(commitLine(false, false, true)).then(releaseJournal).expect(status == "Skipped" and journalSize == 0)
    .then(startRequest(PLAIN)).then(takeLock(true)).then(admitLine(100))
    .then(commitLine(true, false, false)).then(releaseJournal).expect(failureName == "Sink" and acked == 0)

  run vendor_run = init
    .then(startRequest(request("cursor", "file", "pre-tool-use", "", false, "fallback")))
    .then(takeLock(true)).then(admitLine(200)).then(commitLine(true, true, false)).then(releaseJournal)
    .expect(vendorOut == "cursor" and eventOut == "PreToolUse" and sessionOut == "[REDACTED]")
    .then(startRequest(request("gemini", "stdin", "mystery", "", false, "full")))
    .then(takeLock(true)).then(admitLine(200)).then(commitLine(true, true, false)).then(releaseJournal)
    .expect(vendorOut == "gemini" and eventOut == "[REDACTED]" and journalSize == 400)
}
