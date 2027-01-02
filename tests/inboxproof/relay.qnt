// One outstanding page and one retained replay identity. Quota rows are
// represented by their count and shared expiry, and have disjoint keys.
module relay {
  type Row = { op: str, args: List[str], result: str, token: str, wire: str }
  type Pending = {
    key: str, binding: str, prior: str, token: str, wire: str, checksum: str
  }
  type Replay = { key: str, signed: str, canonical: str, expires: int }
  type State = {
    link: str, draft: str, draftPrior: str, stamp: int, needsReopen: bool, page: bool, flagged: bool,
    pending: Pending, replay: Replay, quotaRows: int, held: bool,
    candidate: bool, batchChecked: bool, receipt: bool, seen: bool, indexed: bool, cursor: str, cleaned: bool,
    accepts: int, promotions: int, promotionProven: bool
  }
  var s: State
  var row: Row

  pure val base = 2000000000
  pure val skew = 300
  pure val lifetime = 600
  pure val quota = 100000
  pure val maxClock = 9223372036854775807 - lifetime
  pure val emptyPending: Pending = {
    key: "", binding: "", prior: "", token: "", wire: "", checksum: ""
  }
  pure val emptyReplay: Replay = { key: "", signed: "", canonical: "", expires: 0 }
  // Key and Checksum name the exact components of the committed admission,
  // whether Original or Room. A competing delivery never occupies the slot.
  pure val original: Pending = {
    key: "Key", binding: "Binding", prior: "Prior",
    token: "Token", wire: "Wire", checksum: "Checksum"
  }
  pure val exact = "Exact"
  pure def draftSigned(frame: str): str =
    if (Set("SignedConflict", "BodyConflict").contains(frame)) "ChangedSigned" else "Signed"
  pure def draftCanonical(frame: str): str =
    if (frame == "BodyConflict") "ChangedCanonical" else "Canonical"
  pure def draftPage(frame: str, prior: str, key: str): Pending = {
    val changedBody = frame == "BodyConflict"
    val changed = key != original.key or prior != original.prior or draftSigned(frame) != "Signed"
    {
      ...original, key: key, prior: prior,
      token: if (changedBody) "ChangedToken" else original.token,
      wire: if (changedBody) "ChangedWire" else original.wire,
      checksum: if (changed) "ChangedChecksum" else original.checksum
    }
  }
  pure def bump(n: int): int = if (n < 2) n + 1 else 2
  pure def fresh(stamp: int, now: int): bool =
    now > 0 and now <= maxClock and stamp >= now - skew and stamp <= now + skew

  val safe = and {
    s.accepts <= 1,
    s.promotions <= 1,
    s.promotions <= s.accepts,
    s.quotaRows + (if (s.replay.key == "") 0 else 1) <= quota,
    (s.accepts == 1) == (s.replay.key != ""),
    s.replay.key != "" implies s.replay.key == original.key
      and s.replay.signed == "Signed" and s.replay.canonical == "Canonical"
      and (s.replay.expires == base + lifetime or s.replay.expires == base + 601 + lifetime),
    s.pending.key != "" implies s.pending == original and s.replay.key == s.pending.key,
    s.accepts == 1 and not(s.cleaned) implies s.pending == original,
    s.cleaned implies s.pending == emptyPending and s.replay.key == original.key
      and s.cursor == "Successor" and s.promotionProven,
    s.candidate implies s.pending == original and s.cursor == "Prior",
    s.batchChecked implies s.candidate and not(s.needsReopen),
    s.seen implies s.receipt,
    s.indexed implies s.seen and s.receipt,
    s.cursor == "Successor" implies s.promotions == 1 and s.promotionProven
      and s.receipt and s.seen and s.indexed,
    s.flagged implies s.cursor == "Successor" and s.pending == original,
    s.link == "Closed" implies s.draft == "" and not(s.page) and not(s.flagged),
    Set("", "Prior", "Successor").contains(s.draftPrior),
    (s.draftPrior == "") == (s.draft == ""),
    (s.stamp == 0) == (s.draft == ""),
    s.draft != "" implies s.link == "Open" and s.stamp > 0,
    s.draftPrior == "Successor" implies s.cursor == "Successor",
    s.needsReopen implies Set("Unknown", "Open", "Closed", "Invalid").contains(row.result)
  }

  action init = all {
    s' = {
      link: "Closed", draft: "", draftPrior: "", stamp: 0, needsReopen: false, page: false, flagged: false,
      pending: emptyPending, replay: emptyReplay, quotaRows: 0, held: false,
      candidate: false, batchChecked: false, receipt: false, seen: false, indexed: false, cursor: "Prior",
      cleaned: false, accepts: 0, promotions: 0, promotionProven: false
    },
    row' = { op: "init", args: List(), result: "", token: "", wire: "" }
  }

  action record(op: str, args: List[str], result: str, output: Pending, image: State): bool = all {
    s' = image,
    row' = { op: op, args: args, result: result, token: output.token, wire: output.wire }
  }

  val connected = s.link == "Open" and not(s.needsReopen)
  val pendingPresent = s.pending.key != ""
  val roomAdmitted = s.replay.expires == base + 601 + lifetime

  def draftKey(frame: str): str =
    if (s.accepts == 0 or (frame == "Room") == roomAdmitted) original.key else "OtherKey"

  action seedQuota(quotaClass: str): bool = all {
    s.link == "Closed" and s.accepts == 0 and s.quotaRows == 0 and not(s.needsReopen),
    record("seedQuota", List(quotaClass), "Ok", emptyPending,
      { ...s, quotaRows: if (quotaClass == "Full") quota else quota - 1 })
  }

  action connect = all {
    s.link == "Closed",
    record("connect", List(), "Open", emptyPending, { ...s, link: "Open" })
  }

  pure def drop(image: State): State = {
    ...image, link: "Closed", draft: "", draftPrior: "", stamp: 0, page: false, flagged: false,
    batchChecked: false
  }

  action disconnect = all {
    s.link != "Closed",
    record("disconnect", List(), "Closed", emptyPending, drop(s))
  }

  action fragment(part: str): bool = all {
    connected and s.draft == "" and not(s.cleaned),
    record("fragment", List(part), "Partial", emptyPending, { ...s, link: part })
  }

  action lost = all {
    Set("Header", "Length", "Payload").contains(s.link),
    record("lost", List(), "Transient", emptyPending, drop(s))
  }

  pure def elapsed(clock: str): int =
    if (clock == "BeforeExpiry") 599
    else if (clock == "AtExpiry") 600
    else if (clock == "AfterExpiry") 601
    else 0

  pure def clockAt(clock: str): int =
    if (clock == "Zero") 0 else if (clock == "Overflow") maxClock + 1
    else base + elapsed(clock)

  pure def stampAt(frame: str): int =
    if (frame == "Room") base + lifetime
    else if (frame == "Early") base - skew
    else if (frame == "TooEarly") base - skew - 1
    else if (frame == "TooLate") base + skew + 1
    else base + skew

  action exchange(frame: str, clock: str): bool = {
    val stamp = stampAt(frame)
    val valid = frame != "IncompleteFrame" and fresh(stamp, clockAt(clock))
    val first = s.accepts == 0
    all {
      connected and s.draft == "" and not(s.page) and not(s.candidate),
      // Partition by boundary. A fresh changed digest after the retained
      // window could start a different lifetime, outside this instance.
      if (first) {
        if (s.quotaRows == quota) frame == "Room" and Set("AtExpiry", "AfterExpiry").contains(clock)
        else Set("Original", "Early", "TooEarly", "TooLate", "IncompleteFrame").contains(frame)
          and clock == "Base"
      } else if (s.cleaned) {
        if (roomAdmitted) frame == "Room" and clock == "AfterExpiry"
        else if (frame == "Original") Set("BeforeExpiry", "AtExpiry", "AfterExpiry").contains(clock)
        else Set("SignedConflict", "CanonicalConflict", "BodyConflict").contains(frame) and clock == "AtExpiry"
      } else (Set("Original", "BodyConflict").contains(frame) and clock == "Base")
        or (roomAdmitted and frame == "Room" and clock == "AfterExpiry"),
      record("exchange", List(frame, clock), if (valid) "Page" else "Invalid",
        if (valid) draftPage(frame, s.cursor, draftKey(frame)) else emptyPending,
        if (valid) { ...s, draft: frame, draftPrior: s.cursor, stamp: stamp } else drop(s))
    }
  }

  val observedDraft: Pending = draftPage(s.draft, s.draftPrior, draftKey(s.draft))

  // The raw prepare comparison uses the captured request. The owner gate
  // below must first compare its predecessor with the current checkpoint.
  def compareDraft(now: int): str =
    if (pendingPresent) { if (observedDraft == s.pending) "Publish" else "Denied" }
    else if (not(fresh(s.stamp, now))) "Denied"
    else if (s.replay.key != "" and observedDraft.key == s.replay.key and s.replay.expires >= now) {
      // CanonicalConflict exchanges authentic bytes and perturbs only
      // the canonical operand of the retained evidence comparison.
      val canonical = if (s.draft == "CanonicalConflict") "ChangedCanonical" else draftCanonical(s.draft)
      if (draftSigned(s.draft) == s.replay.signed and canonical == s.replay.canonical) "Duplicate" else "Denied"
    } else if (now <= base + lifetime and s.quotaRows >= quota) "Hold"
    else "Publish"

  action prepare(evidence: str, clock: str, write: str): bool = {
    val now = clockAt(clock)
    val expired = now > base + lifetime
    val used = if (expired) 0 else s.quotaRows
    val result =
      if (evidence != exact or s.draftPrior != s.cursor) "Denied" else compareDraft(now)
    val insert = result == "Publish" and not(pendingPresent) and write != "Old"
    val unknown = result == "Publish" and write != "Commit"
    val consume = not(unknown) and (result == "Publish" or result == "Duplicate")
    all {
      connected and s.draft != "" and s.draft != "Early",
      not(unknown) or not(s.candidate),
      if (s.cleaned) Set("BeforeExpiry", "AtExpiry", "AfterExpiry").contains(clock)
      else if (s.draft == "Room") Set("AtExpiry", "AfterExpiry").contains(clock)
      else if (pendingPresent) Set("Base", "AfterExpiry").contains(clock)
      else Set("Base", "AfterExpiry", "Zero", "Overflow").contains(clock),
      (result == "Publish" and not(pendingPresent)) or write == "Commit",
      result != "Publish" or pendingPresent or s.accepts == 0,
      record("prepare", List(evidence, clock, write), if (unknown) "Unknown" else result,
        emptyPending, {
          ...s, draft: if (consume) "" else s.draft, draftPrior: if (consume) "" else s.draftPrior,
          stamp: if (consume) 0 else s.stamp,
          needsReopen: unknown, held: s.held or result == "Hold",
          pending: if (insert) observedDraft else s.pending,
          replay: if (insert) { key: observedDraft.key, signed: draftSigned(s.draft), canonical: draftCanonical(s.draft),
            expires: now + lifetime } else s.replay,
          quotaRows: if (insert) used else s.quotaRows,
          accepts: if (insert) bump(s.accepts) else s.accepts
        })
    }
  }

  // Raw recovery compares the request to the retained handoff. It cannot
  // establish that the request represents the actual owner checkpoint.
  def rawRecovery(position: str): { result: str, output: Pending, hint: bool } = {
    val page = pendingPresent and position == s.pending.prior
    val hint = pendingPresent and position == "Successor"
    {
      result: if (page) "Page" else if (not(pendingPresent) or hint) "Idle" else "Invalid",
      output: if (page) s.pending else emptyPending,
      hint: hint
    }
  }

  action reopen(position: str, clock: str): bool = {
    val prior = position == "Prior"
    val successor = position == "Successor"
    val matching = (prior or successor) and position == s.cursor
    val raw = rawRecovery(position)
    val result = if (pendingPresent and not(matching)) "Invalid" else raw.result
    all {
      s.link == "Open" and s.draft == "",
      if (pendingPresent) Set("Base", "AfterExpiry").contains(clock) else clock == "Base",
      record("reopen", List(position, clock), result,
        if (result == "Invalid") emptyPending else raw.output, {
          ...s, needsReopen: if (result == "Invalid") s.needsReopen else false,
          page: result == "Page", batchChecked: false,
          flagged: matching and raw.hint
        })
    }
  }

  action verifyBatch(evidence: str): bool = all {
    connected and s.page and s.candidate,
    record("verifyBatch", List(evidence), if (evidence == exact) "Ok" else "Suspended",
      emptyPending, if (evidence == exact) { ...s, batchChecked: true } else drop(s))
  }

  action saveCandidate(evidence: str, write: str): bool = {
    val allowed = evidence == exact
    all {
      connected and pendingPresent and s.cursor == "Prior" and not(s.candidate),
      allowed or write == "Commit",
      record("saveCandidate", List(evidence, write),
        if (not(allowed)) "Suspended" else if (write == "Commit") "Ok" else "Unknown",
        emptyPending, if (not(allowed)) drop(s) else {
          ...s, candidate: write != "Old", batchChecked: write == "Commit", needsReopen: write != "Commit"
        })
    }
  }

  action receipt(evidence: str, write: str): bool = {
    val allowed = evidence == exact
    all {
      connected and s.candidate and s.batchChecked and not(s.receipt),
      allowed or write == "Commit",
      record("receipt", List(evidence, write),
        if (not(allowed)) "Invalid" else if (write == "Commit") "Ok" else "Unknown",
        emptyPending, if (not(allowed)) s else {
          ...s, receipt: write != "Old", batchChecked: write == "Commit", needsReopen: write != "Commit"
        })
    }
  }

  action seen(evidence: str, write: str): bool = {
    val allowed = evidence == exact
    all {
      connected and s.candidate and s.batchChecked and s.receipt and not(s.indexed),
      allowed or write == "Commit",
      // Exact witness work resyncs the receipt and may reuse the same leaf.
      // The leaf and the drained index survive distinct write boundaries.
      record("seen", List(evidence, write),
        if (not(allowed)) "Invalid" else if (write == "Commit") "Ok" else "Unknown",
        emptyPending, if (not(allowed)) s else {
          ...s, seen: s.seen or write != "Old", indexed: write == "Commit",
          batchChecked: write == "Commit", needsReopen: write != "Commit"
        })
    }
  }

  action promote(evidence: str, write: str): bool = {
    val proven = s.receipt and s.seen and s.indexed and evidence == exact
    val committed = proven and write != "Old"
    all {
      connected and s.candidate and s.batchChecked,
      proven or write == "Commit",
      record("promote", List(evidence, write),
        if (not(proven)) "Invalid" else if (write == "Commit") "Ok" else "Unknown",
        emptyPending, {
          ...s, cursor: if (committed) "Successor" else s.cursor,
          candidate: not(committed), batchChecked: not(committed) and write == "Commit", page: if (committed) false else s.page,
          promotions: if (committed) bump(s.promotions) else s.promotions,
          promotionProven: if (committed) proven else s.promotionProven,
          needsReopen: write != "Commit"
        })
    }
  }

  action settled(position: str, evidence: str, write: str): bool = {
    val positioned = position == "Successor" and s.cursor == position
    val ownerProven = s.receipt and s.seen and s.indexed and evidence == exact
    val allowed = positioned and ownerProven
    val removed = allowed and write != "Old"
    all {
      connected and pendingPresent,
      allowed or write == "Commit",
      record("settled", List(position, evidence, write),
        if (not(positioned)) "False" else if (not(ownerProven)) "Unwitnessed"
        else if (write == "Commit") "True" else "Unknown",
        emptyPending, {
          ...s, pending: if (removed) emptyPending else s.pending, cleaned: removed,
          flagged: if (removed) false else s.flagged, needsReopen: write != "Commit"
        })
    }
  }

  action step = any {
    {
      nondet quotaClass = Set("Full", "OneFree").oneOf()
      seedQuota(quotaClass)
    },
    connect,
    disconnect,
    {
      nondet part = Set("Header", "Length", "Payload").oneOf()
      fragment(part)
    },
    lost,
    {
      nondet frame = Set("Original", "Room", "Early", "TooEarly", "TooLate",
        "IncompleteFrame", "BodyConflict", "SignedConflict", "CanonicalConflict").oneOf()
      nondet clock = Set("Base", "BeforeExpiry", "AtExpiry", "AfterExpiry").oneOf()
      exchange(frame, clock)
    },
    {
      nondet evidence = Set(exact, "Registration", "Ticket", "Predecessor", "Digest", "Authority").oneOf()
      nondet clock = Set("Base", "BeforeExpiry", "AtExpiry", "AfterExpiry", "Zero", "Overflow").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      prepare(evidence, clock, write)
    },
    {
      nondet position = Set("Prior", "Successor", "Wrong").oneOf()
      nondet clock = Set("Base", "AfterExpiry").oneOf()
      reopen(position, clock)
    },
    {
      nondet evidence = Set(exact, "Ticket", "Page", "Routes", "Candidate").oneOf()
      verifyBatch(evidence)
    },
    {
      nondet evidence = Set(exact, "Ticket", "Page", "Routes", "Candidate").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      saveCandidate(evidence, write)
    },
    {
      nondet evidence = Set(exact, "Wrong").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      receipt(evidence, write)
    },
    {
      nondet evidence = Set(exact, "Wrong").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      seen(evidence, write)
    },
    {
      nondet evidence = Set(exact, "Marker", "Remaining", "Wrong").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      promote(evidence, write)
    },
    {
      nondet position = Set("Prior", "Successor", "Wrong").oneOf()
      nondet evidence = Set(exact, "Log", "SeenIndex").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      settled(position, evidence, write)
    }
  }

  val noDraftLoss = not(row.op == "lost" and row.result == "Transient" and s.accepts == 0
    and s.link == "Closed" and s.draft == "")
  val noPendingRetry = not(row.op == "reopen" and row.args == List("Prior", "AfterExpiry")
    and row.result == "Page" and s.candidate and s.accepts == 1 and row.wire == original.wire)
  val noCleanupGap = not(row.op == "reopen" and row.result == "Idle" and s.flagged
    and s.pending == original and s.promotions == 1)
  val noCollision = not(row.op == "prepare" and row.args == List(exact, "AtExpiry", "Commit")
    and row.result == "Denied" and s.draft == "BodyConflict" and s.cleaned and s.accepts == 1)
  val noRoomRetry = not(row.op == "prepare" and row.args == List(exact, "AfterExpiry", "Commit")
    and row.result == "Publish" and s.held and s.accepts == 1 and s.quotaRows == 0)

  run fragment_run = init.then(connect)
    .then(fragment("Header")).then(lost).expect(not(noDraftLoss))
    .then(connect).then(fragment("Length")).then(lost).expect(not(noDraftLoss))
    .then(connect).then(fragment("Payload")).then(lost).expect(not(noDraftLoss))
    .then(connect).then(exchange("IncompleteFrame", "Base"))
    .expect(safe and row.result == "Invalid" and s.link == "Closed" and s.draft == "")
    .then(connect).then(exchange("TooEarly", "Base")).expect(row.result == "Invalid" and s.link == "Closed")
    .then(connect).then(exchange("TooLate", "Base")).expect(row.result == "Invalid" and s.link == "Closed")
    .then(connect).then(exchange("Early", "Base")).expect(row.result == "Page")
    .then(disconnect).then(connect).then(exchange("Original", "Base"))
    .expect(row.result == "Page" and s.draft == "Original")
    .then(disconnect).then(connect).then(reopen("Prior", "Base"))
    .expect(safe and row.result == "Idle" and s.accepts == 0 and s.draft == "")

  run pending_run = init.then(seedQuota("OneFree")).then(connect).then(exchange("Original", "Base"))
    .then(prepare("Ticket", "Base", "Commit")).expect(row.result == "Denied" and s.accepts == 0)
    .then(prepare(exact, "Base", "Commit")).expect(row.result == "Publish" and s.pending == original)
    .then(exchange("BodyConflict", "Base"))
    .expect(row.result == "Page" and row.token == "ChangedToken" and row.wire == "ChangedWire")
    .then(prepare(exact, "Base", "Commit")).expect(row.result == "Denied" and s.pending == original)
    .then(disconnect).then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "AfterExpiry", "Commit")).expect(row.result == "Publish" and s.accepts == 1)
    .then(disconnect).then(connect).then(reopen("Wrong", "AfterExpiry")).expect(row.result == "Invalid")
    .then(reopen("Prior", "AfterExpiry"))
    .expect(row.result == "Page" and row.token == original.token and row.wire == original.wire)
    .then(saveCandidate(exact, "Commit")).then(disconnect).then(connect)
    .then(reopen("Prior", "AfterExpiry")).expect(not(noPendingRetry))
    .then(verifyBatch("Routes")).expect(row.result == "Suspended")
    .then(connect).then(reopen("Prior", "AfterExpiry")).then(verifyBatch(exact))
    .expect(safe and row.result == "Ok" and s.pending == original and s.accepts == 1)

  run promotion_run = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Old"))
    .expect(row.result == "Unknown" and s.needsReopen and s.accepts == 0 and not(pendingPresent))
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).expect(row.result == "Idle")
    .then(exchange("Original", "Base")).then(prepare(exact, "Base", "New"))
    .expect(row.result == "Unknown" and s.needsReopen and s.pending == original)
    .then(disconnect).then(connect).then(reopen("Prior", "Base"))
    .expect(row.result == "Page" and not(s.needsReopen))
    .then(saveCandidate(exact, "Commit")).then(receipt(exact, "Commit"))
    .then(seen(exact, "Commit")).then(promote(exact, "Commit"))
    .then(disconnect).then(connect).then(reopen("Successor", "Base")).expect(not(noCleanupGap))
    .then(settled("Wrong", exact, "Commit")).expect(row.result == "False" and pendingPresent)
    .then(settled("Successor", "SeenIndex", "Commit")).expect(row.result == "Unwitnessed" and pendingPresent)
    .then(settled("Successor", exact, "Commit")).expect(row.result == "True")
    .then(disconnect).then(connect).then(reopen("Successor", "Base"))
    .expect(safe and row.result == "Idle" and not(s.flagged) and s.cleaned and s.accepts == 1)

  run collision_run = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Commit")).expect(s.replay.expires == base + lifetime)
    .then(saveCandidate(exact, "Commit")).then(receipt(exact, "Commit"))
    .then(seen(exact, "Commit")).then(promote(exact, "Commit"))
    .then(settled("Successor", exact, "Commit"))
    .then(exchange("Original", "BeforeExpiry")).then(prepare(exact, "BeforeExpiry", "Commit"))
    .expect(row.result == "Duplicate" and s.draft == "")
    .then(exchange("Original", "AtExpiry")).then(prepare(exact, "AtExpiry", "Commit"))
    .expect(row.result == "Duplicate" and s.draft == "")
    .then(exchange("BodyConflict", "AtExpiry")).then(prepare(exact, "AtExpiry", "Commit"))
    .expect(not(noCollision) and s.replay.signed == "Signed" and s.replay.canonical == "Canonical")
    .then(disconnect).then(connect).then(exchange("Original", "AfterExpiry"))
    .expect(safe and row.result == "Invalid" and s.link == "Closed" and s.accepts == 1 and not(pendingPresent))

  run room_run = init.then(seedQuota("Full")).then(connect).then(exchange("Room", "AtExpiry"))
    .then(prepare(exact, "AtExpiry", "Commit"))
    .expect(row.result == "Hold" and s.quotaRows == quota and s.draft == "Room" and s.accepts == 0)
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(safe and not(noRoomRetry) and s.pending == original and s.replay.expires == base + 1201)

  // Run these tests separately without exporting ITF.
  run stale_draft_after_cleanup_test = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Commit")).then(exchange("Original", "Base"))
    .then(saveCandidate(exact, "Commit")).then(receipt(exact, "Commit"))
    .then(seen(exact, "Commit")).then(promote(exact, "Commit"))
    .expect(safe and s.cursor == "Successor" and s.draftPrior == "Prior" and observedDraft == original)
    .then(settled("Successor", exact, "Commit"))
    .expect(row.result == "True" and compareDraft(clockAt("AtExpiry")) == "Duplicate")
    .then(prepare(exact, "AtExpiry", "Commit"))
    .expect(safe and row.result == "Denied" and s.draft == "Original" and s.draftPrior == "Prior"
      and s.stamp == base + skew and not(pendingPresent) and s.cleaned and s.accepts == 1 and s.promotions == 1
      and s.replay == { key: original.key, signed: "Signed", canonical: "Canonical", expires: base + lifetime })
    .then(disconnect).then(connect).then(exchange("Original", "AtExpiry"))
    .expect(row.result == "Page" and s.draftPrior == "Successor" and observedDraft.prior == "Successor"
      and observedDraft.checksum != original.checksum)
    .then(prepare(exact, "AtExpiry", "Commit"))
    .expect(safe and row.result == "Duplicate" and s.draft == "" and s.draftPrior == "" and s.stamp == 0
      and s.accepts == 1 and s.promotions == 1)

  run stale_draft_before_cleanup_test = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Commit")).then(exchange("Original", "Base"))
    .then(saveCandidate(exact, "Commit")).then(receipt(exact, "Commit"))
    .then(seen(exact, "Commit")).then(promote(exact, "Commit"))
    .expect(compareDraft(clockAt("AfterExpiry")) == "Publish")
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(safe and row.result == "Denied" and s.draft == "Original" and s.draftPrior == "Prior"
      and s.stamp == base + skew and s.pending == original and s.replay.expires == base + lifetime
      and s.accepts == 1 and s.promotions == 1)
    .then(disconnect).then(connect).then(exchange("Original", "Base"))
    .expect(row.result == "Page" and s.draftPrior == "Successor"
      and observedDraft.prior != s.pending.prior and observedDraft.checksum != s.pending.checksum)
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(safe and row.result == "Denied" and s.draftPrior == "Successor" and s.pending == original)

  run room_identity_test = init.then(seedQuota("Full")).then(connect).then(exchange("Room", "AtExpiry"))
    .then(prepare(exact, "AtExpiry", "Commit"))
    .expect(row.result == "Hold" and s.draftPrior == "Prior" and s.stamp == base + lifetime)
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(row.result == "Publish" and s.pending == original and roomAdmitted)
    .then(exchange("Room", "AfterExpiry"))
    .expect(row.result == "Page" and observedDraft == s.pending and s.stamp == base + lifetime)
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(row.result == "Publish" and s.draft == "" and s.accepts == 1)
    .then(exchange("Original", "Base"))
    .expect(row.result == "Page" and observedDraft.token == s.pending.token and observedDraft.wire == s.pending.wire
      and observedDraft.key != s.pending.key and observedDraft.checksum != s.pending.checksum)
    .then(prepare(exact, "Base", "Commit"))
    .expect(row.result == "Denied" and s.draft == "Original" and s.pending == original and roomAdmitted)
    .then(disconnect).then(connect).then(exchange("BodyConflict", "Base"))
    .expect(row.token == "ChangedToken" and row.wire == "ChangedWire" and observedDraft.key != s.pending.key)
    .then(prepare(exact, "Base", "Commit"))
    .expect(row.result == "Denied" and s.draft == "BodyConflict" and s.pending == original and roomAdmitted)
    .then(disconnect).then(connect).then(saveCandidate(exact, "Commit")).then(receipt(exact, "Commit"))
    .then(seen(exact, "Commit")).then(promote(exact, "Commit")).then(settled("Successor", exact, "Commit"))
    .then(exchange("Room", "AfterExpiry")).then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(safe and row.result == "Duplicate" and s.draftPrior == "" and s.accepts == 1
      and s.promotions == 1 and s.cleaned and roomAdmitted and not(pendingPresent))

  run room_ambiguous_commit_test = init.then(seedQuota("Full")).then(connect).then(exchange("Room", "AtExpiry"))
    .then(prepare(exact, "AfterExpiry", "Old"))
    .expect(safe and row.result == "Unknown" and s.needsReopen and s.draft == "Room"
      and s.draftPrior == "Prior" and s.stamp == base + lifetime and not(roomAdmitted)
      and s.pending == emptyPending and s.replay == emptyReplay and s.quotaRows == quota)
    .then(disconnect).then(connect).then(reopen("Prior", "Base"))
    .expect(row.result == "Idle" and not(s.needsReopen) and s.draftPrior == "")
    .then(exchange("Room", "AfterExpiry")).then(prepare(exact, "AfterExpiry", "New"))
    .expect(safe and row.result == "Unknown" and s.needsReopen and s.draft == "Room"
      and s.draftPrior == "Prior" and s.stamp == base + lifetime and roomAdmitted
      and s.pending == original and s.accepts == 1 and s.quotaRows == 0)
    .then(disconnect).then(connect).then(reopen("Prior", "AfterExpiry"))
    .expect(safe and row.result == "Page" and row.token == original.token and row.wire == original.wire
      and not(s.needsReopen) and s.draftPrior == "" and s.pending == original and roomAdmitted)

  run retained_digest_comparison_test = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Commit")).then(saveCandidate(exact, "Commit"))
    .then(receipt(exact, "Commit")).then(seen(exact, "Commit"))
    .then(promote(exact, "Commit")).then(settled("Successor", exact, "Commit"))
    .then(exchange("SignedConflict", "AtExpiry"))
    .expect(row.result == "Page" and row.token == original.token and row.wire == original.wire
      and draftSigned(s.draft) == "ChangedSigned" and draftCanonical(s.draft) == "Canonical")
    .then(prepare(exact, "AtExpiry", "Commit"))
    .expect(row.result == "Denied" and s.draft == "SignedConflict" and s.accepts == 1)
    .then(disconnect).then(connect).then(exchange("CanonicalConflict", "AtExpiry"))
    .expect(row.result == "Page" and observedDraft == draftPage("Original", "Successor", original.key)
      and draftSigned(s.draft) == "Signed" and draftCanonical(s.draft) == "Canonical")
    .then(prepare("Authority", "AtExpiry", "Commit"))
    .expect(row.result == "Denied" and s.draft == "CanonicalConflict" and s.draftPrior == "Successor")
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(row.result == "Denied" and s.draft == "CanonicalConflict")
    .then(prepare(exact, "AtExpiry", "Commit"))
    .expect(safe and row.result == "Denied" and s.draft == "CanonicalConflict"
      and s.stamp == base + skew and s.accepts == 1 and not(pendingPresent)
      and s.replay == { key: original.key, signed: "Signed", canonical: "Canonical", expires: base + lifetime })

  run recovery_owner_mismatch_test = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "New")).then(disconnect).then(connect)
    .expect(s.cursor == "Prior" and s.needsReopen and rawRecovery("Successor").result == "Idle"
      and rawRecovery("Successor").hint and rawRecovery("Successor").output == emptyPending)
    .then(reopen("Successor", "Base"))
    .expect(row.result == "Invalid" and row.token == "" and row.wire == ""
      and s.needsReopen and not(s.flagged) and not(s.page) and not(s.candidate) and not(s.cleaned))
    .then(reopen("Prior", "AfterExpiry")).then(saveCandidate(exact, "Commit"))
    .then(receipt(exact, "Commit")).then(seen(exact, "Commit")).then(promote(exact, "New"))
    .expect(s.cursor == "Successor" and s.needsReopen and rawRecovery("Prior").result == "Page"
      and rawRecovery("Prior").output == original and not(rawRecovery("Prior").hint))
    .then(disconnect).then(connect).then(reopen("Prior", "Base"))
    .expect(row.result == "Invalid" and row.token == "" and row.wire == ""
      and s.needsReopen and not(s.flagged) and not(s.page) and not(s.candidate) and not(s.cleaned))
    .then(reopen("Successor", "Base"))
    .expect(safe and row.result == "Idle" and s.flagged and not(s.needsReopen) and s.pending == original)

  run seen_index_repair_test = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Commit")).then(saveCandidate(exact, "Old"))
    .expect(row.result == "Unknown" and not(s.candidate) and s.cursor == "Prior" and s.pending == original)
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(saveCandidate(exact, "New"))
    .expect(row.result == "Unknown" and s.candidate and not(s.batchChecked) and s.cursor == "Prior")
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(receipt("Wrong", "Commit"))
    .expect(row.result == "Invalid" and s.batchChecked and not(s.receipt))
    .then(receipt(exact, "Old"))
    .expect(row.result == "Unknown" and s.candidate and not(s.receipt))
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(receipt(exact, "New"))
    .expect(row.result == "Unknown" and s.candidate and s.receipt and not(s.seen) and not(s.indexed))
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(seen(exact, "Old"))
    .expect(row.result == "Unknown" and not(s.seen) and not(s.indexed))
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(seen(exact, "New"))
    .expect(row.result == "Unknown" and s.seen and not(s.indexed))
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(promote(exact, "Commit"))
    .expect(row.result == "Invalid" and s.cursor == "Prior" and s.promotions == 0 and not(s.indexed))
    .then(seen("Wrong", "Commit"))
    .expect(row.result == "Invalid" and s.batchChecked and s.seen and not(s.indexed))
    .then(seen(exact, "Old"))
    .expect(row.result == "Unknown" and s.seen and not(s.indexed))
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(seen(exact, "Commit"))
    .expect(row.result == "Ok" and s.seen and s.indexed)
    .then(promote(exact, "Old"))
    .expect(row.result == "Unknown" and s.pending == original and s.candidate and s.indexed
      and s.cursor == "Prior" and s.promotions == 0)
    .then(disconnect).then(connect).then(reopen("Prior", "Base")).then(verifyBatch(exact))
    .then(promote(exact, "New"))
    .expect(safe and row.result == "Unknown" and s.pending == original and not(s.candidate) and not(s.page)
      and s.indexed and s.cursor == "Successor" and s.promotions == 1)

  run settlement_images_test = init.then(connect).then(exchange("Original", "Base"))
    .then(prepare(exact, "Base", "Commit")).then(saveCandidate(exact, "Commit"))
    .then(receipt(exact, "Commit")).then(seen(exact, "Commit")).then(promote(exact, "Commit"))
    .then(reopen("Successor", "Base")).expect(row.result == "Idle" and s.flagged)
    .then(settled("Successor", "Log", "Commit"))
    .expect(row.result == "Unwitnessed" and s.flagged and s.pending == original)
    .then(settled("Successor", exact, "Old"))
    .expect(row.result == "Unknown" and s.needsReopen and s.pending == original and not(s.cleaned))
    .then(disconnect).then(connect).then(reopen("Successor", "Base"))
    .expect(row.result == "Idle" and s.flagged and not(s.needsReopen))
    .then(settled("Successor", exact, "New"))
    .expect(row.result == "Unknown" and s.needsReopen and not(s.flagged) and not(pendingPresent) and s.cleaned)
    .then(disconnect).then(connect).then(reopen("Successor", "Base"))
    .expect(safe and row.result == "Idle" and not(s.flagged) and not(s.needsReopen)
      and not(rawRecovery("Successor").hint) and s.replay.key == original.key)

  run prepare_refusals_test = init.then(seedQuota("OneFree")).then(connect).then(exchange("Original", "Base"))
    .then(prepare("Registration", "Base", "Commit")).expect(row.result == "Denied")
    .then(prepare("Ticket", "Base", "Commit")).expect(row.result == "Denied")
    .then(prepare("Predecessor", "Base", "Commit")).expect(row.result == "Denied")
    .then(prepare("Digest", "Base", "Commit")).expect(row.result == "Denied")
    .then(prepare("Authority", "Base", "Commit")).expect(row.result == "Denied")
    .then(prepare(exact, "Zero", "Commit")).expect(row.result == "Denied")
    .then(prepare(exact, "Overflow", "Commit")).expect(row.result == "Denied")
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(row.result == "Denied" and s.draft == "Original" and s.draftPrior == "Prior"
      and s.accepts == 0 and s.pending == emptyPending and s.replay == emptyReplay and s.quotaRows == quota - 1)
    .then(prepare(exact, "Base", "Commit"))
    .expect(row.result == "Publish" and s.pending == original and s.quotaRows == quota - 1)
    .then(exchange("Original", "Base"))
    .then(prepare("Registration", "AfterExpiry", "Commit")).expect(row.result == "Denied")
    .then(prepare("Ticket", "AfterExpiry", "Commit")).expect(row.result == "Denied")
    .then(prepare("Predecessor", "AfterExpiry", "Commit")).expect(row.result == "Denied")
    .then(prepare("Digest", "AfterExpiry", "Commit")).expect(row.result == "Denied")
    .then(prepare("Authority", "AfterExpiry", "Commit"))
    .expect(row.result == "Denied" and s.draft == "Original" and s.draftPrior == "Prior"
      and s.pending == original and s.quotaRows == quota - 1 and s.replay.expires == base + lifetime)
    .then(prepare(exact, "AfterExpiry", "Commit"))
    .expect(safe and row.result == "Publish" and s.pending == original and s.accepts == 1
      and s.draft == "" and s.draftPrior == "" and s.stamp == 0)
}
