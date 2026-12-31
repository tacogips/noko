// Independent journal and peer model for docs/migration/xcompletion.md.
// The invariant is a contiguous verified prefix of create-once records, with
// matching parent links and one physical send per ordinal. APPEND contributes
// its exact byte interval once. Only the final durable acceptance is plan
// success. A read-only recovery can extend the proven prefix without owning
// submission. Host success separately requires committed host publication.
module x_upload_once {
  type Phase = {kind: str, file: int, segment: int, offset: int, bytes: int}
  type Row = {
    claimParent: int, sends: int, receipt: str, resolution: str,
    resolutionParent: int, defect: str, spent: int, reads: int,
    unclaimed: bool, unready: bool, recoveryOnly: bool,
  }
  type State = {
    fixture: str, owner: int, consumed: bool, actionHeld: bool,
    cursor: int, parent: int, live: bool, generation: int,
    rows: List[Row], reader: int, readPhase: int, readStage: str,
    host: bool, earlySuccess: bool,
  }
  type Input = {op: str, actor: int, phase: int, value: str}
  type Progress = {category: str, phase: int, confirmed: int, bytes: int, tag: int, scan: bool, durable: bool}

  pure val emptyRow: Row = {
    claimParent: 0, sends: 0, receipt: "missing", resolution: "missing",
    resolutionParent: 0, defect: "", spent: 0, reads: 0, unclaimed: false, unready: false, recoveryOnly: false,
  }
  pure val initial: State = {
    fixture: "", owner: 0, consumed: false, actionHeld: false, cursor: 0,
    parent: 1, live: true, generation: 1, rows: [], reader: 0,
    readPhase: 0, readStage: "", host: false, earlySuccess: false,
  }

  var state: State
  var input: Input
  var status: Progress

  pure def recipe(kind: str, file: int, segment: int, offset: int, bytes: int): Phase =
    {kind: kind, file: file, segment: segment, offset: offset, bytes: bytes}
  // A short fixture matches the reviewed Claim 3 → Pending → Resolution →
  // Claim 4 chain. The two-file fixture includes a full chunk, a last
  // remainder, another file starting at offset zero, and metadata.
  pure def phases(fixture: str): List[Phase] =
    if (fixture == "") []
    else if (fixture == "two") [
      recipe("init", 1, 0, 0, 0),
      recipe("append", 1, 0, 0, 2), recipe("append", 1, 1, 2, 1),
      recipe("finalize", 1, 0, 0, 0), recipe("init", 2, 0, 0, 0),
      recipe("append", 2, 0, 0, 1), recipe("finalize", 2, 0, 0, 0),
      recipe("metadata", 2, 0, 0, 0), recipe("publish", 0, 0, 0, 0),
    ] else [
      recipe("init", 1, 0, 0, 0), recipe("append", 1, 0, 0, 1),
      recipe("finalize", 1, 0, 0, 0), recipe("publish", 0, 0, 0, 0),
    ]

  pure def claimTag(i: int): int = 3 * i + 2
  pure def receiptTag(i: int): int = 3 * i + 3
  pure def resolutionTag(i: int): int = 3 * i + 4
  pure def base(category: str): Progress =
    {category: category, phase: 0, confirmed: 0, bytes: 0, tag: 1, scan: true, durable: false}
  pure def prefix(p: Progress, stop: bool, tag: int, last: bool, bytes: int): Progress =
    { ...p, confirmed: p.confirmed + 1, bytes: p.bytes + bytes, tag: tag,
      category: if (last) "complete" else "partial", scan: not(stop or last), durable: true }

  // Reopen independently scans the durable rows. No live counter or
  // transport count is consulted to determine recovered progress.
  pure def scanRow(s: State, p: Progress, i: int): Progress = {
    val row = s.rows.nth(i)
    val spec = phases(s.fixture).nth(i)
    val last = i + 1 == s.rows.length()
    val here = { ...p, phase: i + 1, durable: false }
    if (not(p.scan)) p
    else if (row.claimParent == 0)
      { ...here, scan: false, category: if (p.confirmed == 0) "unknown" else "partial" }
    else if (row.claimParent != p.tag or Set("claimWire", "receiptParent").contains(row.defect))
      { ...here, scan: false, category: "unknown" }
    else if (row.receipt == "complete") prefix(here, false, receiptTag(i), last, spec.bytes)
    else if (row.resolution != "missing") {
      val follows = row.receipt == "pending" and s.fixture != "legacy"
      val parent = if (follows) receiptTag(i) else claimTag(i)
      if (row.defect != "" or row.resolutionParent != parent)
        { ...here, scan: false, category: "unknown" }
      else if (row.resolution == "complete") prefix(here, not(follows), resolutionTag(i), last, spec.bytes)
      else { ...here, scan: false, category: "unsent", durable: true }
    } else { ...here, scan: false, durable: row.receipt != "missing", category:
      if (row.receipt == "missing") "unknown" else row.receipt }
  }

  pure def reopen(s: State): Progress =
    if (s.generation != 1) base("denied")
    else if (not(s.consumed)) base("unsent")
    else if (not(s.actionHeld)) base("unknown")
    else range(0, s.rows.length()).foldl(base("unknown"), (p, i) => scanRow(s, p, i))

  action record(s: State, op: str, actor: int, i: int, value: str): bool = {
    // Evaluate the entire transition in the pre-state before assigning any field.
    val after = s
    val event = {op: op, actor: actor, phase: i + 1, value: value}
    val recovered = reopen(after)
    all { state' = after, input' = event, status' = recovered }
  }
  action init = record(initial, "init", 0, -1, "")
  action preview(fixture: str): bool = all {
    state.fixture == "",
    record({ ...state, fixture: fixture, rows: phases(fixture).foldl(List(), (rows, _) => rows.append(emptyRow)) },
      "preview", 0, -1, fixture),
  }
  action refuseFile(actor: int, fault: str): bool = all {
    state.fixture != "", not(state.consumed), state.live,
    record(state, "fileDenied", actor, -1, fault),
  }
  action consume(actor: int): bool = all {
    state.fixture != "", not(state.consumed), state.live, state.generation == 1,
    record({ ...state, consumed: true, owner: actor }, "consume", actor, -1, ""),
  }
  // Identity 1/2 denotes the caller. The alternate approval fences the
  // same logical action. Both reapply variants leave effects unchanged.
  action reapply(actor: int, approval: str): bool = all {
    state.consumed, approval == "same" or state.actionHeld,
    record(state, "reapply", actor, -1, approval),
  }
  action holdAction(actor: int): bool = all {
    actor != 0, state.owner == actor, state.consumed, not(state.actionHeld), state.live, state.generation == 1,
    record({ ...state, actionHeld: true }, "action", actor, -1, ""),
  }

  pure def rowAt(s: State, i: int): Row =
    if (i >= 0 and i < s.rows.length()) s.rows.nth(i) else emptyRow
  pure def writeRow(s: State, i: int, row: Row): State =
    if (i >= 0 and i < s.rows.length()) { ...s, rows: s.rows.replaceAt(i, row) } else s
  val current = rowAt(state, state.cursor)
  val active = state.owner != 0 and state.actionHeld and state.live and
    state.generation == 1 and state.cursor < state.rows.length()
  val finalIndex = state.rows.length() - 1

  action claimWith(actor: int, parent: int): bool = all {
    active, state.owner == actor, current.claimParent == 0, current.sends == 0,
    record(writeRow(state, state.cursor, { ...current, claimParent: parent }),
      "claim", actor, state.cursor, if (parent == state.parent) "exact" else "wrong"),
  }
  action claim(actor: int): bool = claimWith(actor, state.parent)

  action sendWith(actor: int, bypass: bool): bool = all {
    active, state.owner == actor, current.sends == 0,
    bypass or current.claimParent == state.parent,
    record(writeRow(state, state.cursor, { ...current, sends: 1,
      unclaimed: current.claimParent == 0,
      unready: state.cursor == finalIndex and status.confirmed != finalIndex }),
      "send", actor, state.cursor, ""),
  }
  action send(actor: int): bool = sendWith(actor, false)

  action receipt(actor: int, category: str): bool = {
    val i = state.cursor
    val effect = if (active) phases(state.fixture).nth(i) else recipe("", 0, 0, 0, 0)
    val saved = writeRow(state, i, { ...current, receipt: category })
    val updatedState = if (category == "complete") { ...saved, cursor: i + 1, parent: receiptTag(i) }
      else if (category == "pending" and state.fixture != "legacy") saved else { ...saved, owner: 0 }
    all {
      active, state.owner == actor, current.sends == 1, current.receipt == "missing",
      category != "pending" or effect.kind == "finalize",
      record(updatedState, "receipt", actor, i, category),
    }
  }

  // Crash/cancel lose submission ownership without changing a durable row.
  // readStage is volatile, even when the charge or the GET already happened.
  action stop(actor: int, kind: str): bool = all {
    state.fixture != "", state.live or state.reader != 0,
    record({ ...state, owner: 0, live: false, reader: 0, readStage: "",
      generation: if (kind == "generation") 2 else state.generation },
      "stop", actor, state.cursor, kind),
  }
  action openStatus(actor: int): bool = all {
    state.fixture != "",
    record(state, "status", actor, -1, ""),
  }
  action hostPublish(actor: int): bool = all {
    state.live, actor != 0, state.owner == actor, state.generation == 1, not(state.host),
    status.category == "complete", state.cursor == state.rows.length(),
    record({ ...state, host: true, owner: 0 }, "host", actor, finalIndex, ""),
  }

  // Only the inline original owner can continue a suffix. External
  // reconciliation is serialized against that invocation and stays read-only.
  val readIndex = status.phase - 1
  val selected = rowAt(state, readIndex)
  val readerTarget = if (readIndex >= 0 and readIndex < state.rows.length())
    phases(state.fixture).nth(readIndex).kind == "finalize" else false
  val resolvable = state.generation == 1 and readerTarget and
    selected.claimParent != 0 and selected.defect == "" and
    selected.resolution == "missing" and
    Set("pending", "unsent", "unknown", "missing").contains(selected.receipt)
  action charge(actor: int, target: str): bool = all {
    state.reader == 0, selected.spent < 10, resolvable,
    (state.owner == 0 or (state.owner == actor and state.live and selected.receipt == "pending")),
    target == "exact",
    record(writeRow({ ...state, reader: actor, readPhase: readIndex, readStage: "charged" },
      readIndex, { ...selected, spent: selected.spent + 1 }), "charge", actor, readIndex, target),
  }
  action denyRead(actor: int, reason: str): bool = all {
    state.fixture != "",
    (Set("target", "right", "deadline").contains(reason) and resolvable or
     reason == "budget" and selected.spent == 10 or
     reason == "generation" and state.generation != 1),
    record(state, "readDenied", actor, readIndex, reason),
  }
  action readWire(actor: int): bool = {
    val i = state.readPhase
    val row = rowAt(state, i)
    all {
      state.reader == actor, state.readStage == "charged", state.generation == 1,
      record(writeRow({ ...state, readStage: "read" }, i, { ...row, reads: row.reads + 1 }),
        "get", actor, i, ""),
    }
  }
  action resolveWith(actor: int, verdict: str, substitution: bool, stale: bool): bool = {
    val i = state.readPhase
    val row = rowAt(state, i)
    val pending = row.receipt == "pending" and state.fixture != "legacy"
    val parent = if (pending and not(substitution)) receiptTag(i) else claimTag(i)
    val result = if (verdict == "effect") "complete" else "unsent"
    val released = { ...state, reader: 0, readStage: "" }
    val settled = writeRow(released, i, { ...row, resolution: result, resolutionParent: parent,
      defect: if (stale) "generation" else "", recoveryOnly: state.owner == 0 })
    val matched = (verdict == "effect" and row.sends == 1) or verdict == "noEffect"
    val mayAdvance = pending and result == "complete" and state.owner == actor and state.live
    val updatedState = if (not(matched)) released
      else if (mayAdvance) { ...settled, cursor: i + 1, parent: resolutionTag(i) }
      else { ...settled, owner: 0 }
    all {
      state.reader == actor, state.readStage == "read", state.generation == 1,
      record(updatedState, "resolve", actor, i,
        if (substitution) "claimSubstitution" else if (stale) "stale" else verdict),
    }
  }
  action resolve(actor: int, verdict: str): bool = resolveWith(actor, verdict, false, false)

  // Authenticated but inconsistent private fixtures. A fresh open must
  // reject these as unknown and cannot use them to authorize a continuation.
  action inject(defect: str): bool = {
    val i = readIndex
    val row = selected
    all {
      state.owner == 0, state.reader == 0, state.generation == 1,
      row.claimParent != 0, row.resolution == "missing", row.defect == "",
      Set("pending", "missing", "unknown", "unsent").contains(row.receipt),
      record(writeRow(state, i, { ...row, defect: defect,
        resolution: if (Set("claimWire", "receiptParent").contains(defect)) "missing" else "complete",
        resolutionParent: if (defect == "parent" or row.receipt != "pending" or state.fixture == "legacy")
          claimTag(i) else receiptTag(i) }),
        "inject", 0, i, defect),
    }
  }

  pure val actors = Set(1, 2)
  pure val terminal = Set("complete", "pending", "unknown", "unsent", "rejected")
  pure val defects = Set("parent", "ordinal", "wire", "correlation", "generation",
    "launch", "claimWire", "receiptParent", "invalid", "evidence")
  action choosePreview = {
    nondet fixture = Set("one", "two", "legacy").oneOf()
    preview(fixture)
  }
  action chooseFileRefusal = {
    nondet fault = Set("missing", "duplicate", "swapped", "oversized", "changed").oneOf()
    refuseFile(1, fault)
  }
  action chooseConsume = {
    nondet actor = actors.oneOf()
    consume(actor)
  }
  action chooseReapply = {
    nondet actor = actors.oneOf()
    nondet approval = Set("same", "distinct").oneOf()
    reapply(actor, approval)
  }
  action chooseReceipt = {
    nondet category = terminal.oneOf()
    receipt(state.owner, category)
  }
  action chooseStop = {
    nondet kind = Set("crash", "cancel", "generation").oneOf()
    stop(state.owner, kind)
  }
  action chooseStatus = {
    nondet actor = actors.oneOf()
    openStatus(actor)
  }
  action chooseCharge = {
    nondet actor = actors.oneOf()
    charge(actor, "exact")
  }
  action chooseDenial = {
    nondet actor = actors.oneOf()
    nondet reason = Set("budget", "target", "generation", "right", "deadline").oneOf()
    denyRead(actor, reason)
  }
  action chooseResolution = {
    nondet verdict = Set("effect", "noEffect", "pending", "mismatch", "lostSync").oneOf()
    resolve(state.reader, verdict)
  }
  action chooseInjection = {
    nondet defect = defects.oneOf()
    inject(defect)
  }
  action step = any {
    choosePreview, chooseFileRefusal, chooseConsume, chooseReapply, holdAction(state.owner), claim(state.owner),
    send(state.owner), chooseReceipt, chooseStop, chooseStatus, hostPublish(state.owner),
    chooseCharge, chooseDenial, readWire(state.reader), chooseResolution, chooseInjection,
  }

  // Independent predicate for an eligible prefix row. It does not use the
  // recovery fold or executor cursor. A terminal resolution can prove its
  // own phase, but the following claim must never consume that tag.
  pure def verified(s: State, i: int): bool = {
    val row = s.rows.nth(i)
    val expected = if (row.receipt == "pending" and s.fixture != "legacy")
      receiptTag(i) else claimTag(i)
    row.claimParent != 0 and row.defect == "" and
      (row.receipt == "complete" or
       (row.resolution == "complete" and row.resolutionParent == expected))
  }
  pure def canFollow(s: State, i: int): bool = {
    val row = s.rows.nth(i)
    verified(s, i) and
      (row.receipt == "complete" or
       (row.receipt == "pending" and s.fixture != "legacy" and not(row.recoveryOnly)))
  }
  val actualPrefix = state.rows.indices().filter(i =>
    verified(state, i) and
      state.rows.indices().forall(j => j >= i or canFollow(state, j)))
  val expectedBytes = actualPrefix.fold(0, (n, i) => n + phases(state.fixture).nth(i).bytes)
  val allPhases = state.rows.indices()

  val defined = and {
    state.rows.length() == phases(state.fixture).length(),
    state.cursor >= 0 and state.cursor <= state.rows.length(),
    state.reader != 0 implies (state.readPhase >= 0 and state.readPhase < state.rows.length()),
    input.phase >= 0 and input.phase <= state.rows.length() + 1,
    status.confirmed >= 0 and status.confirmed <= state.rows.length(),
  }
  val noClaimSubstitution = allPhases.forall(i => {
    val row = state.rows.nth(i)
    row.receipt == "pending" and state.fixture != "legacy" and
      row.resolution != "missing" and row.defect == ""
      implies row.resolutionParent == receiptTag(i)
  })
  val noPrefixSuccess = not(state.earlySuccess) and
    (status.category == "complete" implies
      (status.confirmed == state.rows.length() and state.rows.length() > 0))
  val noSkippedClaim = allPhases.forall(i => not(state.rows.nth(i).unclaimed))
  val noStaleResolution = allPhases.forall(i =>
    state.rows.nth(i).defect == "generation" implies
      (state.cursor <= i and (status.category == "unknown" or status.category == "denied")))
  val noFinalReissue = rowAt(state, finalIndex).sends <= 1
  val successorBound = allPhases.forall(i => {
    val row = state.rows.nth(i)
    val prior = rowAt(state, i - 1)
    val tag = if (i == 0) 1
      else if (prior.receipt == "complete") receiptTag(i - 1) else resolutionTag(i - 1)
    row.claimParent != 0 implies
      (row.claimParent == tag and (i == 0 or (prior.defect == "" and
        (prior.receipt == "complete" or
         (prior.receipt == "pending" and state.fixture != "legacy" and
          prior.resolution == "complete" and prior.resolutionParent == receiptTag(i - 1) and
          not(prior.recoveryOnly))))))
  })
  val safe = and {
    defined, noClaimSubstitution, noPrefixSuccess, noSkippedClaim, noStaleResolution,
    noFinalReissue, successorBound,
    state.owner != 0 implies (state.live and state.consumed and state.generation == 1),
    state.actionHeld implies state.consumed,
    allPhases.forall(i => {
      val row = state.rows.nth(i)
      val blocked = Set("pending", "unknown", "unsent", "rejected").contains(row.receipt)
      and {
        row.sends >= 0 and row.sends <= 1,
        row.reads >= 0 and row.reads <= row.spent and row.spent <= 10,
        row.sends > 0 implies (state.actionHeld and row.claimParent != 0),
        row.receipt != "missing" implies row.sends == 1,
        not(row.unready),
        blocked and not(canFollow(state, i)) implies
          allPhases.forall(j => j <= i or state.rows.nth(j).sends == 0),
      }
    }),
    state.generation == 1 implies
      (status.confirmed == actualPrefix.size() and status.bytes == expectedBytes),
    state.host implies reopen({ ...state, generation: 1 }).category == "complete",
  }

  // Each mutant step changes one rule and retains the ordinary step. These
  // are separate negative-control entry points for Rust-first refutation.
  action stepClaimSubstitution = any {
    step, all {selected.receipt == "pending", state.fixture != "legacy",
      resolveWith(state.reader, "effect", true, false)},
  }
  action showPrefix: bool = all {
    status.confirmed > 0, status.confirmed < state.rows.length(), not(state.earlySuccess),
    record({ ...state, earlySuccess: true }, "prefixSuccess", state.owner, state.cursor, ""),
  }
  action stepPrefixSuccess = any {step, showPrefix}
  action stepSkippedClaim = any {step, sendWith(state.owner, true)}
  action stepStaleResolution = any {
    step, all {selected.receipt == "pending", state.fixture != "legacy", state.owner != 0,
      resolveWith(state.reader, "effect", false, true)},
  }
  action reissueFinal: bool = {
    val row = rowAt(state, finalIndex)
    all {
      row.sends == 1, state.consumed, state.owner == 0,
      record(writeRow(state, finalIndex, { ...row, sends: 2 }), "reissueFinal", 2, finalIndex, ""),
    }
  }
  action stepFinalReissue = any {step, reissueFinal}

  run before_consume_run = init.then(preview("one")).then(stop(1, "crash")).then(openStatus(2))
    .expect(status.category == "unsent" and status.confirmed == 0 and safe)
  run preflight_run = init.then(preview("two")).then(refuseFile(1, "missing"))
    .then(refuseFile(1, "duplicate")).then(refuseFile(1, "swapped"))
    .then(refuseFile(1, "oversized")).then(refuseFile(1, "changed"))
    .expect(not(state.consumed) and status.category == "unsent" and
      allPhases.forall(i => rowAt(state, i).claimParent == 0 and rowAt(state, i).sends == 0) and safe)
  run after_consume_run = init.then(preview("one")).then(consume(1)).then(stop(1, "crash"))
    .then(reapply(2, "same")).then(openStatus(2))
    .expect(status.category == "unknown" and status.phase == 0 and safe)
  run after_action_claim_run = init.then(preview("one")).then(consume(2)).then(holdAction(2))
    .then(stop(2, "crash")).then(reapply(1, "distinct")).then(openStatus(1))
    .expect(status.category == "unknown" and status.phase == 1 and rowAt(state, 0).sends == 0 and safe)
  run before_wire_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(stop(1, "cancel")).then(openStatus(2))
    .expect(status.category == "unknown" and rowAt(state, 2).sends == 0 and safe)
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "noEffect"))
    .expect(status.category == "unsent" and status.durable and status.confirmed == 2 and safe)

  run after_wire_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(stop(1, "crash")).then(reapply(2, "same"))
    .then(openStatus(2)).expect(status.category == "unknown" and rowAt(state, 2).sends == 1 and safe)
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "effect")).then(openStatus(2))
    .expect(status.category == "partial" and status.confirmed == 3 and status.phase == 3 and
      rowAt(state, 2).resolutionParent == claimTag(2) and rowAt(state, 3).claimParent == 0 and safe)

  run after_receipt_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete")).then(stop(1, "crash"))
    .then(reapply(2, "same")).then(openStatus(2))
    .expect(status.category == "partial" and status.phase == 3 and status.confirmed == 2 and
      status.bytes == 1 and not(status.durable) and safe)

  run inline_pending_run = init.then(preview("one")).then(consume(1)).then(reapply(2, "same"))
    .then(holdAction(1)).then(reapply(2, "distinct"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .expect(status.category == "pending" and status.confirmed == 2 and status.bytes == 1 and safe)
    .then(denyRead(1, "target")).then(denyRead(1, "right")).then(denyRead(1, "deadline"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "mismatch"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "lostSync"))
    .expect(status.category == "pending" and rowAt(state, 2).reads == 2 and safe)
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "effect"))
    .expect(status.category == "partial" and status.confirmed == 3 and status.bytes == 1 and
      rowAt(state, 2).resolutionParent == receiptTag(2) and safe)
    .then(claim(1)).expect(rowAt(state, 3).claimParent == resolutionTag(2) and safe)
    .then(send(1)).then(receipt(1, "complete")).then(hostPublish(1)).then(openStatus(2))
    .expect(status.category == "complete" and status.confirmed == 4 and status.bytes == 1 and state.host and safe)

  run pending_reconcile_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending")).then(stop(1, "crash"))
    .then(openStatus(2)).expect(status.category == "pending" and status.confirmed == 2 and safe)
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "effect"))
    .then(reapply(2, "same")).then(openStatus(2))
    .expect(status.category == "partial" and status.phase == 4 and status.confirmed == 3 and
      status.bytes == 1 and rowAt(state, 3).claimParent == 0 and rowAt(state, 3).sends == 0 and safe)

  run resolution_cut_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "effect"))
    .then(stop(1, "crash")).then(openStatus(2))
    .expect(status.category == "partial" and status.phase == 4 and status.confirmed == 3 and
      rowAt(state, 3).claimParent == 0 and safe)

  run generation_cut_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(stop(1, "generation"))
    .then(denyRead(2, "generation")).then(openStatus(2))
    .expect(status.category == "denied" and rowAt(state, 2).resolution == "missing" and
      rowAt(state, 3).sends == 0 and safe)

  run legacy_stop_run = init.then(preview("legacy")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "effect")).then(openStatus(2))
    .expect(status.category == "partial" and status.phase == 3 and status.confirmed == 3 and
      rowAt(state, 2).resolutionParent == claimTag(2) and rowAt(state, 3).claimParent == 0 and safe)

  run two_files_run = init.then(preview("two")).then(consume(2)).then(holdAction(2))
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .expect(status.bytes == 2 and status.confirmed == 2 and safe)
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .expect(status.bytes == 3 and status.confirmed == 3 and safe)
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .expect(status.bytes == 4 and status.confirmed == 6 and safe)
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .then(claim(2)).then(send(2)).then(receipt(2, "complete"))
    .expect(status.category == "partial" and status.confirmed == 8 and status.bytes == 4 and safe)
    .then(claim(2)).then(send(2)).then(receipt(2, "complete")).then(stop(2, "crash"))
    .then(reapply(1, "same")).then(openStatus(1))
    .expect(status.category == "complete" and status.confirmed == 9 and status.bytes == 4 and
      rowAt(state, 8).sends == 1 and not(state.host) and safe)

  run poll_budget_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(stop(1, "crash"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "pending"))
    .then(denyRead(2, "budget")).then(openStatus(2))
    .expect(status.category == "pending" and rowAt(state, 2).spent == 10 and
      rowAt(state, 2).reads == 9 and rowAt(state, 3).sends == 0 and safe)

  run tenth_poll_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "effect"))
    .expect(status.category == "partial" and status.confirmed == 3 and rowAt(state, 2).spent == 10 and
      rowAt(state, 2).reads == 10 and safe)
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .expect(status.category == "complete" and rowAt(state, 3).sends == 1 and safe)

  run final_lost_reply_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "effect"))
    .then(claim(1)).then(send(1)).then(stop(1, "crash"))
    .then(reapply(2, "same")).then(reapply(2, "distinct")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 3 and status.bytes == 1 and
      rowAt(state, 3).sends == 1 and not(state.host) and safe)

  run unknown_receipt_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "unknown")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and safe)
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "effect")).then(openStatus(2))
    .expect(status.category == "partial" and status.confirmed == 3 and status.phase == 3 and
      rowAt(state, 2).resolutionParent == claimTag(2) and rowAt(state, 3).claimParent == 0 and safe)

  run unsent_receipt_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "unsent")).then(openStatus(2))
    .expect(status.category == "unsent" and status.confirmed == 2 and safe)
    .then(charge(2, "exact")).then(readWire(2)).then(resolve(2, "effect")).then(openStatus(2))
    .expect(status.category == "partial" and status.confirmed == 3 and status.phase == 3 and
      rowAt(state, 2).resolutionParent == claimTag(2) and rowAt(state, 3).claimParent == 0 and safe)

  run rejection_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "rejected")).then(reapply(2, "same"))
    .then(openStatus(2))
    .expect(status.category == "rejected" and status.confirmed == 0 and rowAt(state, 1).sends == 0 and safe)

  run bad_parent_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("parent")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_ordinal_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("ordinal")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_wire_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("wire")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_correlation_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("correlation")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_generation_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("generation")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_launch_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("launch")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_claimWire_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("claimWire")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_receiptParent_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("receiptParent")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_invalid_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("invalid")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run bad_evidence_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(stop(1, "crash")).then(inject("evidence")).then(openStatus(2))
    .expect(status.category == "unknown" and status.confirmed == 2 and status.bytes == 1 and
      rowAt(state, 3).claimParent == 0 and safe)

  run claim_substitution_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolveWith(1, "effect", true, false))
    .expect(not(noClaimSubstitution) and status.category == "unknown")
  run stale_resolution_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolveWith(1, "effect", false, true))
    .expect(not(noStaleResolution) and status.category == "unknown")
  run premature_success_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete")).then(showPrefix)
    .expect(not(noPrefixSuccess))
  run skipped_claim_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(sendWith(1, true)).expect(not(noSkippedClaim))
  run final_reissue_run = init.then(preview("one")).then(consume(1)).then(holdAction(1))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "complete"))
    .then(claim(1)).then(send(1)).then(receipt(1, "pending"))
    .then(charge(1, "exact")).then(readWire(1)).then(resolve(1, "effect"))
    .then(claim(1)).then(send(1)).then(stop(1, "crash")).then(reissueFinal)
    .expect(not(noFinalReissue) and status.category == "unknown")
}
