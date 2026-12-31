// Independent physical schedule for the two parked Prepare expiry words.
module handoff_loss {
  // The child owns the store from locked validation through its refusal.
  // Release precedes the report, and neither side grants or changes the store.
  type Binding = { session: int, plan: int, instance: int, grant: int, stamp: int,
                   access: int, bytes: int, route: int, level: int, consent: bool }
  type Event = { op: str, arg: str, key: int, input: Binding, result: str }
  type History = { prevFailure: str, prevResult: str, exchange: str, expected: str }
  type Edge = { kind: str, row: int, site: str }
  type Probe = { requestAt: str, sampleAt: str, returnAt: str, outcome: str }
  type Report = { prepared: str, phase: str, session: int, classification: str,
                  pid: int, birth: int, ticket: int, generation: int }
  type Prior = { writer: str, held: bool, failure: str, observed: str, failed: bool,
                 freeSeen: bool, row: int, spent: Set[Edge], last: Event }
  type State = {
    start: str, row: int, op: Edge, operand: Event, dispatched: bool, last: Event, history: History, prior: Prior,
    serial: int, offer: int, offerKey: int, takenSerial: int, takenKey: int, hub: int,
    ticket: int, acceptedTicket: int, mode: str, binding: Binding, owner: bool,
    slot: int, generation: int, pid: int, birth: int, child: str, process: str,
    writer: str, actualHeld: bool, referenceHeld: bool, refused: bool, clock: str, callback: str,
    resultWritten: bool, completionWritten: bool, report: Report, reportConsumed: bool,
    failure: str, observed: str,
    logicalStop: bool, logicalStatus: str, parent: str, named: str, saved: str, temp: str,
    pending: str, sync: str, syncError: str, fault: str, fileSynced: bool, renamed: bool, directorySynced: bool,
    ackCount: int, stopAt: bool, channel: str, failed: bool, internalStatus: str, publicStatus: str,
    busy: bool, blocked: bool, reaped: bool, exitCode: int, waitStatus: int, recovery: str,
    selection: str, image: str, nextSession: int, rows: int,
    reserved: bool, runDirectory: bool, started: bool, dispatchCount: int, issued: int, journal: bool,
    probeRow: int, cursor: int, probePhase: str, probe: Probe, freeSeen: bool,
    lossSample: str, reportSample: str, completeAtLossSample: bool, completeAtLossRow: bool,
    spent: Set[Edge],
  }

  pure val SERIAL_MAX = 72057594037927935
  pure val FAILURE = "AdmissionInterrupted"
  pure val A: Binding = { session: 1, plan: 1, instance: 11, grant: 21, stamp: 1,
                          access: 1, bytes: 1, route: 1, level: 1, consent: true }
  pure val B: Binding = A.with("plan", 2).with("instance", 12).with("grant", 22)
  pure def event(op: str, arg: str, key: int, input: Binding, result: str): Event =
    { op: op, arg: arg, key: key, input: input, result: result }
  pure val emptyProbe: Probe = { requestAt: "None", sampleAt: "None", returnAt: "None", outcome: "None" }
  pure val noReport: Report = { prepared: "Absent", phase: "None", session: -1, classification: "None",
                                 pid: 0, birth: 0, ticket: 0, generation: 0 }
  pure def refusedReport(pid: int, birth: int, ticket: int, generation: int): Report =
    { prepared: "False", phase: "Starting", session: 0, classification: FAILURE,
      pid: pid, birth: birth, ticket: ticket, generation: generation }
  pure def seed(start: str): int = if (start == "serialInit") SERIAL_MAX - 1 else 0

  var x: State

  action initialize(start: str): bool = {
    val first = event("init", "physical", seed(start), A, "Idle")
    x' = {
      start: start, row: 0, op: { kind: "init", row: 0, site: "" }, operand: first, dispatched: true, last: first,
      history: { prevFailure: "None", prevResult: "None", exchange: "None", expected: "None" },
      prior: { writer: "Absent", held: false, failure: "None", observed: "None", failed: false,
               freeSeen: false, row: 0, spent: Set(), last: first },
      serial: seed(start), offer: 0, offerKey: 0, takenSerial: 0, takenKey: 0, hub: 0,
      ticket: 0, acceptedTicket: 0, mode: "Instance", binding: A, owner: true,
      slot: 0, generation: 0, pid: 0, birth: 0, child: "None", process: "Absent",
      writer: "Absent", actualHeld: false, referenceHeld: false, refused: false,
      clock: "Unarmed", callback: "Absent", resultWritten: false, completionWritten: false,
      report: noReport, reportConsumed: false, failure: "None", observed: "None",
      logicalStop: false, logicalStatus: "Idle", parent: "Idle",
      named: "Idle", saved: "Idle", temp: "None", pending: "None", sync: "None", syncError: "None", fault: "None",
      fileSynced: false, renamed: false, directorySynced: false,
      ackCount: 0, stopAt: false, channel: "Absent", failed: false,
      internalStatus: "Idle", publicStatus: "Idle", busy: false, blocked: false,
      reaped: false, exitCode: -1, waitStatus: -1, recovery: "None",
      selection: "Pinned", image: "Original", nextSession: 1, rows: 0,
      reserved: false, runDirectory: false, started: false, dispatchCount: 0, issued: 0, journal: false,
      probeRow: 0, cursor: 0, probePhase: "Idle", probe: emptyProbe, freeSeen: false,
      lossSample: "None", reportSample: "None", completeAtLossSample: false, completeAtLossRow: false,
      spent: Set(),
    }
  }
  action init = initialize("init")
  action serialInit = initialize("serialInit")

  // Source order within a row: preimage, any action/hook probes, after image.
  // The four row 6 hooks belong to Intent. Row 11's hooks belong to Prepared.
  pure def sites(row: int): List[str] =
    if (row == 0) ["post"]
    else if (row == 6) ["pre", "intentBeforeFile", "intentAfterFile", "intentBeforeDirectory", "intentAfterDirectory", "post"]
    else if (row == 7) ["pre", "enterKey", "post"]
    else if (row == 8) ["pre", "beforeFile", "post"]
    else if (row == 9) ["pre", "loss", "post"]
    else if (row == 10) ["pre", "report", "post"]
    else if (row == 11) ["pre", "afterFile", "postWrite", "storeReadback", "post"]
    else if (row >= 1 and row <= 5) ["pre", "post"]
    else []
  val plan = sites(x.probeRow)
  val site = if (x.cursor >= 0 and x.cursor < plan.length()) plan[x.cursor] else ""
  def at(row: int, name: str): bool =
    x.probeRow == row and site == name and x.probePhase == "Idle"
  val replyCut = site == "post" and x.probePhase == "Idle" and x.row + 1 == x.probeRow

  val replyEvent =
    if (x.probeRow == 1) event("offerSuccessor", "", 1, A, "Published")
    else if (x.probeRow == 2) event("offerTakeExact", "", seed(x.start) + 1, A.with("stamp", 1), "Taken")
    else if (x.probeRow == 3) event("allocateTicket", "", 1, A, "Allocated")
    else if (x.probeRow == 4) event("review", "Concurrent", 1, B, "Affirmative")
    else if (x.probeRow == 5) event("launch", "Concurrent", 1, B, "Pending")
    else if (x.probeRow == 6) event("spawn", "Concurrent", 1, B, "Pending")
    else if (x.probeRow == 7) event("enterKey", "", 1, B, "Locked")
    else if (x.probeRow == 8) event("frame", "Prepare", 1, B, "Prepared")
    else if (x.probeRow == 9) event("loss", "expiry", 1, B, "Interrupted")
    else if (x.probeRow == 10) event("childFailure", "", 1, B, FAILURE)
    else if (x.probeRow == 11) event("persist", "broken", 1, B, "Requested")
    else event("None", "", 0, A, "None")

  def canReply(e: Event): bool = replyCut and e == replyEvent and (
    if (x.probeRow == 1) x.parent == "Idle" and x.serial == seed(x.start) and x.offer == 0
    else if (x.probeRow == 2) x.offer == e.key and x.offerKey == e.input.stamp
    else if (x.probeRow == 3) x.takenSerial == seed(x.start) + 1 and x.takenKey == e.key and x.hub == 0
    else if (x.probeRow == 4) x.ticket == e.key and x.parent == "Idle" and x.mode == "Instance"
    else if (x.probeRow == 5) x.ticket == e.key and x.mode == e.arg and x.binding == e.input
    else if (x.probeRow == 6) x.parent == "Enqueued" and x.generation == 0
    else if (x.probeRow == 7) x.writer == "Validating"
    else if (x.probeRow == 8) x.parent == "BeforeFileSync" and x.callback == "Waiting"
    else if (x.probeRow == 9) x.parent == "Parked" and x.clock == "Expired" and x.lossSample != "None"
    else if (x.probeRow == 10) x.parent == "Parked" and x.completionWritten and not(x.reportConsumed)
    else if (x.probeRow == 11) x.parent == "Stopped" and x.fault == "Restored"
    else false)

  val canRequestProbe =
    if (site == "post") x.row == x.probeRow
    else if (site == "pre") x.row + 1 == x.probeRow
    else if (Set("intentBeforeFile", "intentAfterFile", "intentBeforeDirectory", "intentAfterDirectory").contains(site))
      x.parent == "Enqueued" and x.row == 5
    else if (site == "enterKey") x.writer == "Validating"
    else if (site == "beforeFile") x.parent == "BeforeFileSync"
    else if (site == "loss") x.parent == "Parked" and x.clock == "Expired"
    else if (site == "report") x.parent == "Parked" and x.completionWritten
    else if (site == "afterFile") x.sync == "AfterFileSync" and x.fault == "Restored"
    else if (site == "postWrite" or site == "storeReadback") x.parent == "Stopped"
    else false

  def ready(kind: str, mutation: str): bool =
    if (kind == "reply") canReply(replyEvent)
    else if (kind == "probeRequest") x.probePhase == "Idle" and canRequestProbe
    else if (kind == "probeSample") x.probePhase == "Requested"
    else if (kind == "probeReturn") x.probePhase == "Sampled"
    else if (kind == "acquire") at(7, "enterKey") and x.writer == "Absent" and x.named == "Intent"
      and x.saved == "Intent" and x.channel == "Open" and x.nextSession == x.binding.session
    else if (kind == "beginPrepare") at(8, "beforeFile") and x.writer == "Validating"
      and x.referenceHeld and x.parent == "Active" and x.clock == "Live"
    else if (kind == "deadline") x.row >= 8 and x.parent == "Parked" and x.clock == "Live"
    else if (kind == "callbackFalse") x.clock == "Expired" and x.writer == "Waiting"
    else if (kind == "refuse") x.writer == "ReturnedFalse"
    else if (kind == "release") x.writer == "RefusedUnderLock"
    else if (kind == "writeResult") not(x.resultWritten) and
      (x.writer == "Released" or (mutation == "EarlyReport" and x.writer == "ReturnedFalse"))
    else if (kind == "writeCompletion") x.writer == "ResultWritten"
    else if (kind == "childExit") x.completionWritten and x.process == "Running"
    else if (kind == "brokenInput") at(11, "afterFile") and x.row == 10 and x.reportConsumed and x.parent == "Parked"
    else if (kind == "installFault") x.parent == "LeavingHook" and x.fault == "None"
    else if (kind == "afterFileSync") x.fault == "Installed" and x.sync == "BeforeFileSync"
    else if (kind == "restoreFault") x.fault == "Installed" and x.sync == "AfterFileSync"
    else if (kind == "writeFailure") at(11, "postWrite") and x.parent == "LeavingHook" and x.fault == "Restored"
    else if (kind == "stop") x.parent == "WriteFailed"
    else if (kind == "exactWait") x.probeRow == 12 and x.process == "Exited" and x.parent == "Stopped"
      and x.exitCode == 1 and x.pid == x.report.pid and x.birth == x.report.birth
    else if (kind == "publishBlocked") x.parent == "Waited"
    else if (kind == "recover") x.parent == "Blocked" and x.failed
    else if (kind == "stutter") x.parent == "Terminal"
    else false

  // Only request/sample/return use the probe cursor as part of the bit identity.
  // Child steps keep their identity when interleaved at different cursor positions.
  def edgeFor(kind: str): Edge = {
    val probeEdge = Set("probeRequest", "probeSample", "probeReturn").contains(kind)
    val row = if (probeEdge or kind == "reply") x.probeRow
      else if (kind == "acquire") 7
      else if (kind == "beginPrepare") 8
      else if (Set("brokenInput", "installFault", "afterFileSync", "restoreFault", "writeFailure", "stop").contains(kind)) 11
      else if (Set("exactWait", "publishBlocked", "recover", "stutter").contains(kind)) 12
      else 8
    { kind: kind, row: row, site: if (probeEdge) site else if (kind == "brokenInput") "broken" else "" }
  }

  def replyState(e: Event, mutation: str): State = {
    val h = x.history.with("prevFailure", x.failure).with("prevResult", x.observed)
    val replied = x.with("row", x.probeRow).with("last", e).with("history", h)
    if (e.op == "offerSuccessor") replied.with("serial", x.serial + 1).with("offer", x.serial + 1).with("offerKey", e.key)
    else if (e.op == "offerTakeExact") replied.with("offer", 0).with("offerKey", 0)
      .with("takenSerial", e.key).with("takenKey", e.input.stamp)
    else if (e.op == "allocateTicket") replied.with("ticket", x.hub + 1).with("hub", x.hub + 1)
    else if (e.op == "review") replied.with("binding", e.input).with("mode", e.arg)
    else if (e.op == "launch") replied.with("acceptedTicket", e.key).with("parent", "Enqueued")
      .with("logicalStatus", "Pending").with("internalStatus", "Pending").with("publicStatus", "Pending").with("busy", true)
    else if (e.op == "spawn") replied.with("generation", 1).with("pid", 1).with("birth", 1)
      .with("process", "Running").with("clock", "Live").with("parent", "Active").with("child", "Intent")
      .with("named", "Intent").with("saved", "Intent").with("channel", "Open")
    else if (e.op == "enterKey") replied.with("referenceHeld", true)
    else if (e.op == "frame") replied.with("parent", "Parked").with("history", h.with("exchange", "Prepare"))
    else if (e.op == "loss") replied.with("logicalStop", true).with("logicalStatus", "Requested")
      .with("failure", FAILURE).with("completeAtLossRow", x.completionWritten)
      .with("history", h.with("expected", FAILURE))
      .with("ackCount", if (mutation == "GrantAfterExpiry") 1 else x.ackCount)
      .with("publicStatus", if (mutation == "PublishWhileParked") "Requested" else x.publicStatus)
    else if (e.op == "childFailure") replied.with("reportConsumed", true).with("observed", x.report.classification)
      .with("last", e.with("result", x.report.classification))
    else if (mutation == "ChangePair") replied.with("failure", "Indeterminate").with("observed", "Indeterminate")
    else replied
  }

  def update(kind: str, e: Event, mutation: str): State =
    if (kind == "reply") replyState(e, mutation)
    else if (kind == "probeRequest") x.with("probePhase", "Requested")
      .with("probe", emptyProbe.with("requestAt", x.clock))
    else if (kind == "probeSample") {
      val sample = if (x.actualHeld) "Held" else "Free"
      x.with("probePhase", "Sampled").with("probe", x.probe.with("sampleAt", x.clock).with("outcome", sample))
        .with("freeSeen", x.freeSeen or (x.referenceHeld and sample == "Free"))
        .with("lossSample", if (site == "loss") sample else x.lossSample)
        .with("completeAtLossSample", if (site == "loss") x.completionWritten else x.completeAtLossSample)
        .with("reportSample", if (site == "report") sample else x.reportSample)
    }
    else if (kind == "probeReturn") x.with("probePhase", "Idle").with("probe", x.probe.with("returnAt", x.clock))
      .with("probeRow", if (site == "post") x.probeRow + 1 else x.probeRow)
      .with("cursor", if (site == "post") 0 else x.cursor + 1)
    else if (kind == "acquire") x.with("writer", "Validating").with("actualHeld", true)
    else if (kind == "beginPrepare") x.with("writer", "Waiting").with("callback", "Waiting")
      .with("parent", "BeforeFileSync").with("temp", "Prepared").with("pending", "Prepared").with("sync", "BeforeFileSync")
      .with("actualHeld", if (mutation == "ReleaseLive") false else x.actualHeld)
    else if (kind == "deadline") x.with("clock", "Expired")
    else if (kind == "callbackFalse") x.with("writer", "ReturnedFalse").with("callback", "False")
    else if (kind == "refuse") x.with("writer", "RefusedUnderLock").with("refused", true)
    else if (kind == "release") x.with("writer", "Released").with("actualHeld", mutation == "RetainLock")
    else if (kind == "writeResult") x.with("writer", "ResultWritten").with("resultWritten", true)
      .with("report", refusedReport(x.pid, x.birth, x.ticket, x.generation))
    else if (kind == "writeCompletion") x.with("writer", "CompletionWritten").with("completionWritten", true)
    else if (kind == "childExit") x.with("process", "Exited").with("exitCode", 1)
    else if (kind == "brokenInput") x.with("parent", "LeavingHook")
    else if (kind == "installFault") x.with("fault", "Installed")
    else if (kind == "afterFileSync") x.with("sync", "AfterFileSync").with("syncError", "EINVAL")
    else if (kind == "restoreFault") x.with("fault", "Restored")
    else if (kind == "writeFailure") x.with("parent", "WriteFailed").with("failed", true).with("pending", "None")
    else if (kind == "stop") x.with("parent", "Stopped").with("stopAt", true)
      .with("channel", "Closed").with("internalStatus", "Requested")
    else if (kind == "exactWait") x.with("parent", "Waited").with("process", "Reaped")
      .with("reaped", true).with("waitStatus", 256).with("pid", 0).with("birth", 0)
    else if (kind == "publishBlocked") x.with("parent", "Blocked").with("blocked", true)
      .with("internalStatus", "Indeterminate").with("publicStatus", "Indeterminate").with("busy", false)
    else if (kind == "recover") {
      val terminal = x.with("parent", "Terminal").with("recovery", "Refused")
      if (mutation == "FailedReuse") terminal.with("recovery", "Reused").with("publicStatus", "Idle")
        .with("blocked", false)
      else terminal
    }
    else x

  action move(kind: str, input: Event, mutation: str): bool = {
    val bit = edgeFor(kind)
    val changed = update(kind, input, mutation)
    val operand = if (kind == "reply") input
      else if (kind == "brokenInput") event("persist", bit.site, x.ticket, x.binding, "None")
      else event(kind, bit.site, x.ticket, x.binding, "None")
    all {
      ready(kind, mutation),
      kind == "reply" implies canReply(input),
      not(x.spent.contains(bit)),
      x' = changed.with("op", bit).with("operand", operand).with("dispatched", kind == "reply")
        .with("prior", { writer: x.writer, held: x.actualHeld, failure: x.failure, observed: x.observed,
                         failed: x.failed, freeSeen: x.freeSeen, row: x.row, spent: x.spent, last: x.last })
        .with("spent", if (kind == "stutter") x.spent else x.spent.union(Set(bit))),
    }
  }

  pure val kinds = Set("reply", "probeRequest", "probeSample", "probeReturn", "acquire", "beginPrepare",
    "deadline", "callbackFalse", "refuse", "release", "writeResult", "writeCompletion", "childExit",
    "brokenInput", "installFault", "afterFileSync", "restoreFault", "writeFailure", "stop",
    "exactWait", "publishBlocked", "recover", "stutter")
  def available(kind: str, mutation: str): bool = ready(kind, mutation) and not(x.spent.contains(edgeFor(kind)))
  def enabledKinds(mutation: str): Set[str] = kinds.filter(kind => available(kind, mutation))
  action schedule(mutation: str): bool = {
    nondet kind = enabledKinds(mutation).oneOf()
    move(kind, replyEvent, mutation)
  }

  action step = schedule("None")
  action stepReleaseLive = schedule("ReleaseLive")
  action stepRetainLock = schedule("RetainLock")
  action stepEarlyReport = schedule("EarlyReport")
  action stepGrantAfterExpiry = schedule("GrantAfterExpiry")
  action stepPublishWhileParked = schedule("PublishWhileParked")
  action stepChangePair = schedule("ChangePair")
  action stepFailedReuse = schedule("FailedReuse")

  val lockStage = Set("Validating", "Waiting", "ReturnedFalse", "RefusedUnderLock").contains(x.writer)
  val exclusionThroughDecision = lockStage implies x.actualHeld
  val freeAfterRelease =
    (Set("Released", "ResultWritten", "CompletionWritten").contains(x.writer) implies not(x.actualHeld))
    and ((x.prior.held and not(x.actualHeld)) implies x.op.kind == "release")
    and ((not(x.prior.held) and x.actualHeld) implies x.op.kind == "acquire")
  val reportOrdering = all {
    x.refused implies x.callback == "False",
    x.callback == "False" implies x.clock == "Expired",
    x.resultWritten implies (x.refused and x.report == refusedReport(1, 1, x.ticket, x.generation)),
    not(x.resultWritten) implies x.report == noReport,
    x.completionWritten implies (x.resultWritten and not(x.actualHeld)),
    x.reportConsumed implies (x.completionWritten and x.reportSample == "Free" and x.row >= 10),
  }

  pure def clockOrder(region: str): int =
    if (region == "Unarmed") 0 else if (region == "Live") 1 else if (region == "Expired") 2 else -1
  val monotoneProbes = all {
    x.prior.freeSeen implies x.freeSeen,
    x.op.kind == "probeSample" implies all {
      x.probe.outcome == (if (x.prior.held) "Held" else "Free"),
      clockOrder(x.probe.requestAt) >= 0,
      clockOrder(x.probe.requestAt) <= clockOrder(x.probe.sampleAt),
      x.prior.freeSeen implies x.probe.outcome == "Free",
      x.op.site == "beforeFile" implies (x.probe.outcome == "Held" and x.probe.sampleAt == "Live"),
      x.op.site == "loss" implies x.probe.sampleAt == "Expired",
      x.op.site == "report" implies x.probe.outcome == "Free",
    },
    x.op.kind == "probeReturn" implies
      clockOrder(x.probe.sampleAt) <= clockOrder(x.probe.returnAt),
    (x.op.kind == "probeReturn" and x.op.site == "beforeFile") implies x.probe.returnAt == "Live",
  }

  val classificationStable = all {
    x.failure == (if (x.row < 9) "None" else FAILURE),
    x.observed == (if (x.row < 10) "None" else FAILURE),
    x.reportConsumed implies x.observed == x.report.classification,
    x.prior.failure != "None" implies x.failure == x.prior.failure,
    x.prior.observed != "None" implies x.observed == x.prior.observed,
  }
  val noGrant = x.ackCount == 0 and not(x.reserved) and not(x.runDirectory) and not(x.started)
    and x.dispatchCount == 0 and x.issued == 0 and not(x.journal)
  val noStoreEffect = all {
    x.nextSession == 1, x.rows == 0, x.selection == "Pinned", x.image == "Original",
    x.row >= 6 implies (x.named == "Intent" and x.saved == "Intent" and x.child == "Intent"),
    Set("BeforeFileSync", "Parked", "LeavingHook", "WriteFailed", "Stopped", "Waited", "Blocked", "Terminal")
      .contains(x.parent) implies x.temp == "Prepared",
    not(x.fileSynced), not(x.renamed), not(x.directorySynced),
  }
  val noPrematureInternalUpdate = all {
    Set("BeforeFileSync", "Parked", "LeavingHook", "WriteFailed").contains(x.parent) implies
      (not(x.stopAt) and x.channel == "Open" and x.internalStatus == "Pending"),
    Set("Stopped", "Waited").contains(x.parent) implies
      (x.stopAt and x.channel == "Closed" and x.internalStatus == "Requested" and x.failed),
  }
  val noPrematurePublicUpdate =
    (x.row >= 5 and not(Set("Blocked", "Terminal").contains(x.parent))) implies
      (x.publicStatus == "Pending" and x.busy and not(x.blocked))
  val failedQuarantine = all {
    x.prior.failed implies x.failed,
    x.failed implies (x.fault == "Restored" and x.sync == "AfterFileSync" and x.syncError == "EINVAL"
      and x.pending == "None" and x.saved == "Intent" and x.temp == "Prepared"),
    x.reaped implies (x.row == 11 and x.process == "Reaped" and x.exitCode == 1 and x.waitStatus == 256
      and x.failed and x.pid == 0 and x.birth == 0),
    not(x.reaped) implies x.waitStatus == -1,
    Set("Exited", "Reaped").contains(x.process) implies x.completionWritten,
    (x.generation == 1 and not(x.reaped)) implies (x.pid == 1 and x.birth == 1),
  }
  val noFailedReuse = Set("Blocked", "Terminal").contains(x.parent) implies all {
    x.failed, x.reaped, x.blocked, not(x.busy), x.publicStatus == "Indeterminate",
    x.internalStatus == "Indeterminate", x.parent == "Terminal" implies x.recovery == "Refused",
  }

  val wordProjection = all {
    x.dispatched == Set("init", "reply").contains(x.op.kind),
    x.op.kind != "init" implies
      (x.row == x.prior.row + (if (x.dispatched) 1 else 0)),
    not(x.dispatched) implies x.last == x.prior.last,
    x.referenceHeld == (x.row >= 7),
    x.logicalStop == (x.row >= 9),
    x.logicalStatus == (if (x.row < 5) "Idle" else if (x.row < 9) "Pending" else "Requested"),
    x.history.exchange == (if (x.row < 8) "None" else "Prepare"),
    x.history.expected == (if (x.row < 9) "None" else FAILURE),
    x.history.prevFailure == (if (x.row < 10) "None" else FAILURE),
    x.history.prevResult == (if (x.row < 11) "None" else FAILURE),
  }
  val progressBits = all {
    x.op.kind == "init" implies x.spent == Set(),
    x.op.kind == "stutter" implies (x.parent == "Terminal" and x.spent == x.prior.spent),
    not(Set("init", "stutter").contains(x.op.kind)) implies all {
      not(x.prior.spent.contains(x.op)),
      x.spent == x.prior.spent.union(Set(x.op)),
      x.spent.size() <= 131,
    },
  }
  val noDeadEnd = enabledKinds("None").size() > 0
  val safe = exclusionThroughDecision and freeAfterRelease and reportOrdering and monotoneProbes
    and classificationStable and noGrant and noStoreEffect and noPrematureInternalUpdate
    and noPrematurePublicUpdate and failedQuarantine and noFailedReuse and wordProjection
    and progressBits and noDeadEnd

  // Directed schedules use the same enabled edges as the exhaustive relation.
  action edge(kind: str): bool = move(kind, replyEvent, "None")
  action requestProbe = edge("probeRequest")
  action sampleProbe = edge("probeSample")
  action returnProbe = edge("probeReturn")
  action probe = requestProbe.then(sampleProbe).then(returnProbe)
  action reply = edge("reply")
  action ordinaryRow = probe.then(reply).then(probe)
  action beforePrepare = probe
    .then(ordinaryRow).then(ordinaryRow).then(ordinaryRow).then(ordinaryRow).then(ordinaryRow)
    .then(probe).then(probe).then(probe).then(probe).then(probe).then(reply).then(probe)
    .then(probe).then(edge("acquire")).then(probe).then(reply).then(probe).then(probe)
    .expect(safe and x.row == 7 and x.actualHeld and x.referenceHeld)
  action parked = beforePrepare.then(edge("beginPrepare")).then(probe).then(reply).then(probe)
    .expect(safe and x.row == 8 and x.clock == "Live" and x.parent == "Parked")
  action decide = edge("callbackFalse").then(edge("refuse"))
  action releaseWriter = edge("release")
  action completeReport = edge("writeResult").then(edge("writeCompletion"))
  action observeReport = probe.then(probe).then(reply).then(probe)
    .expect(safe and x.row == 10 and x.reportConsumed and x.reportSample == "Free"
      and x.referenceHeld and not(x.actualHeld) and not(x.stopAt))
  action brokenReply = probe.then(edge("brokenInput")).then(edge("installFault")).then(edge("afterFileSync"))
    .then(edge("restoreFault")).then(probe).then(edge("writeFailure")).then(edge("stop"))
    .then(probe).then(probe).then(reply).then(probe)
    .expect(safe and x.row == 11 and x.internalStatus == "Requested" and x.publicStatus == "Pending"
      and x.failed and not(x.reaped))
  action quarantine = edge("exactWait").then(edge("publishBlocked")).then(edge("recover"))
    .expect(safe and x.parent == "Terminal" and x.row == 11 and not(x.dispatched))
    .then(edge("stutter")).expect(safe and not(x.dispatched) and x.spent.size() == 131)

  action heldCompletionLate = probe.then(edge("deadline")).then(probe).then(reply).then(probe)
    .expect(safe and x.lossSample == "Held" and not(x.completeAtLossRow))
    .then(decide).then(releaseWriter).then(completeReport).then(observeReport)
    .then(brokenReply).then(edge("childExit")).then(quarantine)
  action freeCompletionEarly = requestProbe.then(sampleProbe).then(edge("deadline")).then(decide).then(returnProbe)
    .expect(safe and x.probe.requestAt == "Live" and x.probe.returnAt == "Expired" and x.probe.outcome == "Held")
    .then(releaseWriter).then(completeReport).then(edge("childExit")).then(probe).then(reply).then(probe)
    .expect(safe and x.lossSample == "Free" and x.completeAtLossSample and x.completeAtLossRow
      and x.process == "Exited" and not(x.reportConsumed))
    .then(observeReport).then(brokenReply).then(quarantine)
  action freeCompletionLate = probe.then(edge("deadline")).then(decide).then(requestProbe).then(releaseWriter)
    .then(sampleProbe).then(returnProbe).then(reply).then(probe)
    .expect(safe and x.lossSample == "Free" and not(x.completeAtLossRow))
    .then(completeReport).then(observeReport).then(edge("childExit")).then(brokenReply).then(quarantine)
  action heldCompletionEarly = probe.then(edge("deadline")).then(requestProbe).then(sampleProbe)
    .then(decide).then(releaseWriter).then(completeReport).then(returnProbe).then(reply).then(probe)
    .expect(safe and x.lossSample == "Held" and not(x.completeAtLossSample) and x.completeAtLossRow
      and x.probe.outcome == "Free")
    .then(observeReport).then(edge("childExit")).then(brokenReply).then(quarantine)

  run held_completion_late_run = init.then(parked).then(heldCompletionLate)
  run free_completion_early_run = init.then(parked).then(freeCompletionEarly)
  run free_completion_late_run = init.then(parked).then(freeCompletionLate)
  run held_completion_early_run = init.then(parked).then(heldCompletionEarly)
  run serial_held_completion_late_run = serialInit.then(parked).then(heldCompletionLate)
  run serial_free_completion_early_run = serialInit.then(parked).then(freeCompletionEarly)
  run serial_free_completion_late_run = serialInit.then(parked).then(freeCompletionLate)
  run serial_held_completion_early_run = serialInit.then(parked).then(heldCompletionEarly)
}
