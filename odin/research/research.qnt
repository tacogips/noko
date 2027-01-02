// Thread admission, promotion recovery, receipts and retrieval recheck. Owner 1
// and topic 1 hold the thread. Every action records its name, inputs and result.
module research_threads {
  pure val Limit = 9223372036854775807
  // The transcript bound, TRANSCRIPT_MAX.
  pure val ByteLimit = 16777216

  var op: str
  var inWho: int
  var inTopic: int
  var inRev: int
  var inWidth: int
  var inFlag: bool
  var inExtra: bool
  var inSource: str
  // inAdded: transcript bytes of a batch. inSeen: the tag a claimant read.
  var inAdded: int
  var inSeen: int
  var out: str

  var isOpen: bool
  var failed: bool
  var archived: bool
  var conflict: bool
  var revision: int
  var last: int
  var transcriptBytes: int

  var boardVersion: int
  var planned: int
  var cardPresent: bool
  var cardEdit: int
  var cardRev: int
  var cardMatch: bool
  var cards: int

  var linked: bool
  var queued: int
  var receipt: str

  // One publication intent: zero is absent. Two writers may act on it in turn.
  // tag tells two intents of one target apart.
  var slot: int
  var tag: int
  var published: int
  var publications: int

  action logSized(name: str, who: int, topicIn: int, revIn: int, width: int, flag: bool, extra: bool, source: str, added: int, seen: int, result: str): bool = all {
    op' = name,
    inWho' = who,
    inTopic' = topicIn,
    inRev' = revIn,
    inWidth' = width,
    inFlag' = flag,
    inExtra' = extra,
    inSource' = source,
    inAdded' = added,
    inSeen' = seen,
    out' = result,
  }

  action logStep(name: str, who: int, topicIn: int, revIn: int, width: int, flag: bool, extra: bool, source: str, result: str): bool =
    logSized(name, who, topicIn, revIn, width, flag, extra, source, 0, 0, result)

  action simple(name: str, result: str): bool = logStep(name,0, 0, 0, 0, false, false, "", result)

  action keepThread: bool = all {
    isOpen' = isOpen, failed' = failed, archived' = archived, conflict' = conflict, revision' = revision, last' = last,
    transcriptBytes' = transcriptBytes,
  }

  action keepBoard: bool = all {
    boardVersion' = boardVersion, planned' = planned, cardPresent' = cardPresent, cardEdit' = cardEdit,
    cardRev' = cardRev, cardMatch' = cardMatch, cards' = cards,
  }

  action keepSlot: bool = all { slot' = slot, tag' = tag, published' = published, publications' = publications }

  action keepLink: bool = all { linked' = linked, queued' = queued, keepSlot }

  action init = all {
    simple("init", ""),
    isOpen' = true, failed' = false, archived' = false, conflict' = false, revision' = 0, last' = -1, transcriptBytes' = 0,
    boardVersion' = 3, planned' = -1, cardPresent' = false, cardEdit' = 0, cardRev' = 0, cardMatch' = false, cards' = 0,
    linked' = false, queued' = 0, receipt' = "missing",
    slot' = 0, tag' = 0, published' = 0, publications' = 0,
  }

  pure def admit(who: int, topicIn: int, revIn: int, width: int, opened: bool, broken: bool, stored: bool, pending: bool, rev: int, lastSeq: int, bytes: int, added: int): str =
    if (who != 1) "Foreign"
    else if (topicIn != 1) "Not_Writable"
    else if (not(opened) or broken or stored or pending) "Not_Writable"
    else if (rev != revIn) "Stale"
    else if (lastSeq > Limit - width) "Overflow"
    else if (added > ByteLimit or bytes > ByteLimit - added) "Overflow"
    else "Admitted"

  action ask(who: int, topicIn: int, revIn: int, width: int, added: int): bool =
    val d = admit(who, topicIn, revIn, width, isOpen, failed, archived, conflict, revision, last, transcriptBytes, added)
    all {
      logSized("ask", who, topicIn, revIn, width, false, false, "", added, 0, d),
      last' = if (d == "Admitted") last + width else last,
      revision' = if (d == "Admitted") revision + 1 else revision,
      transcriptBytes' = if (d == "Admitted") transcriptBytes + added else transcriptBytes,
      receipt' = if (d == "Admitted") "done" else "failed",
      isOpen' = isOpen, failed' = failed, archived' = archived, conflict' = conflict,
      keepBoard, keepLink,
    }

  action seedSize(bytes: int): bool = all {
    logStep("size", 0, 0, bytes, 0, false, false, "", "sized"),
    transcriptBytes' = bytes,
    isOpen' = isOpen, failed' = failed, archived' = archived, conflict' = conflict, revision' = revision, last' = last, receipt' = receipt,
    keepBoard, keepLink,
  }

  action archive: bool = all {
    simple("archive", "archived"),
    archived' = true, revision' = revision + 1,
    isOpen' = isOpen, failed' = failed, conflict' = conflict, last' = last, transcriptBytes' = transcriptBytes, receipt' = receipt,
    keepBoard, keepLink,
  }

  action closeThread: bool = all {
    simple("close", if (isOpen) "closed" else "repeat"),
    archived' = true, isOpen' = false, revision' = if (isOpen) revision + 1 else revision,
    failed' = failed, conflict' = conflict, last' = last, transcriptBytes' = transcriptBytes, receipt' = "done",
    keepBoard, keepLink,
  }

  action breakThread: bool = all {
    simple("fail", "failed"),
    failed' = true, revision' = revision + 1,
    isOpen' = isOpen, archived' = archived, conflict' = conflict, last' = last, transcriptBytes' = transcriptBytes, receipt' = receipt,
    keepBoard, keepLink,
  }

  action seedTail(lastSeq: int): bool = all {
    logStep("seed", 0, 0, lastSeq, 0, false, false, "", "seeded"),
    last' = lastSeq,
    isOpen' = isOpen, failed' = failed, archived' = archived, conflict' = conflict, revision' = revision, transcriptBytes' = transcriptBytes, receipt' = receipt,
    keepBoard, keepLink,
  }

  action plan: bool = all {
    not(linked), planned == -1,
    simple("plan", "planned"),
    planned' = boardVersion, archived' = true, conflict' = true, receipt' = "pending",
    isOpen' = isOpen, failed' = failed, revision' = revision + 1, last' = last, transcriptBytes' = transcriptBytes,
    boardVersion' = boardVersion, cardPresent' = cardPresent, cardEdit' = cardEdit, cardRev' = cardRev, cardMatch' = cardMatch, cards' = cards,
    keepLink,
  }

  // The create applied, then the process stopped before linking.
  action applyCard: bool = all {
    planned != -1, boardVersion == planned, not(cardPresent),
    simple("apply", "applied"),
    boardVersion' = boardVersion + 1, cardPresent' = true, cardEdit' = boardVersion + 1, cardRev' = 0, cardMatch' = true,
    cards' = cards + 1, planned' = planned, receipt' = receipt,
    keepThread, keepLink,
  }

  // A competing writer takes the planned ID.
  action otherWriter(matching: bool): bool = all {
    planned != -1, not(cardPresent),
    logStep("other", 0, 0, 0, 0, matching, false, "", "written"),
    boardVersion' = boardVersion + 1, cardPresent' = true, cardEdit' = boardVersion + 1, cardRev' = 0, cardMatch' = matching,
    cards' = cards, planned' = planned, receipt' = receipt,
    keepThread, keepLink,
  }

  action editCard: bool = all {
    cardPresent,
    simple("edit", "edited"),
    boardVersion' = boardVersion + 1, cardRev' = cardRev + 1, cardEdit' = boardVersion + 1,
    cardPresent' = cardPresent, cardMatch' = cardMatch, cards' = cards, planned' = planned, receipt' = receipt,
    keepThread, keepLink,
  }

  action rewind: bool = all {
    planned != -1, not(cardPresent),
    simple("rewind", "rewound"),
    boardVersion' = planned - 1, planned' = planned, cardPresent' = cardPresent, cardEdit' = cardEdit, cardRev' = cardRev,
    cardMatch' = cardMatch, cards' = cards, receipt' = receipt,
    keepThread, keepLink,
  }

  pure def recovery(v: int, current: int, present: bool, edit: int, rev: int, content: bool): str =
    if (current == v) "Apply"
    else if (current < v) "Corrupt"
    else if (not(present)) "Replace"
    else if (edit == v + 1 and rev == 0) (if (content) "Adopt" else "Replace")
    else "Indeterminate"

  action recover: bool =
    val d = recovery(planned, boardVersion, cardPresent, cardEdit, cardRev, cardMatch)
    val done = d == "Apply" or d == "Adopt"
    all {
      planned != -1,
      simple("recover", d),
      boardVersion' = if (d == "Apply") boardVersion + 1 else boardVersion,
      cards' = if (d == "Apply") cards + 1 else cards,
      cardPresent' = if (d == "Apply") true else if (d == "Replace") false else cardPresent,
      cardEdit' = if (d == "Apply") boardVersion + 1 else cardEdit,
      cardRev' = if (d == "Apply") 0 else cardRev,
      cardMatch' = if (d == "Apply") true else cardMatch,
      planned' = if (done) -1 else if (d == "Replace") boardVersion else planned,
      conflict' = if (done) false else conflict,
      linked' = done,
      queued' = if (done) queued + 1 else queued,
      receipt' = if (done) "done" else "failed",
      isOpen' = isOpen, failed' = failed, archived' = archived, revision' = revision, last' = last, transcriptBytes' = transcriptBytes,
      keepSlot,
    }

  action repeatPromote: bool = all {
    simple("repeat", if (linked) "linked" else "fresh"),
    receipt' = if (linked) "done" else receipt,
    keepThread, keepBoard, keepLink,
  }

  pure def observation(status: str, matches: bool, running: bool): str =
    if (status == "missing") "Not_Found"
    else if (status == "failed") "Fail"
    else if (status == "done") (if (matches) "Succeed" else "Fail")
    else if (running) "Wait"
    else "Stopped"

  action observe(matches: bool, running: bool): bool = all {
    logStep("observe", 0, 0, 0, 0, matches, running, "", observation(receipt, matches, running)),
    receipt' = receipt,
    keepThread, keepBoard, keepLink,
  }

  action hit(source: str, general: bool): bool =
    val kept = source == "topic:a" or (general and source == "topic:general")
    all {
      logStep("hit", 0, 0, 0, 0, general, false, source, if (kept) "kept" else "dropped"),
      receipt' = receipt,
      keepThread, keepBoard, keepLink,
    }

  pure def claimStep(done: bool, unchanged: bool): str =
    if (done) "Finished" else if (not(unchanged)) "Stale" else "Write"

  pure def completeStep(recorded: int, intent: int, target: int, same: bool): str =
    if (target == 0) "Stale"
    else if (recorded != 0) (if (recorded == target) "Finished" else "Stale")
    else if (intent != target or not(same)) "Stale"
    else "Write"

  // A writer that read the intent (prior, seen) claims (target, version). It read
  // none when prior is zero, and the store compares the whole intent.
  action claimIntent(prior: int, seen: int, target: int, version: int): bool =
    val d = claimStep(published != 0, slot == prior and tag == seen)
    all {
      logSized("claim", target, 0, prior, version, false, false, "", 0, seen, d),
      slot' = if (d == "Write") target else slot,
      tag' = if (d == "Write") version else tag,
      published' = published, publications' = publications, linked' = linked, queued' = queued, receipt' = receipt,
      keepThread, keepBoard,
    }

  // A writer completes the publication it made under the intent (target, version).
  action completeIntent(target: int, version: int): bool =
    val d = completeStep(published, slot, target, slot == target and tag == version)
    all {
      logStep("complete", target, 0, 0, version, false, false, "", d),
      slot' = if (d == "Write") 0 else slot,
      tag' = if (d == "Write") 0 else tag,
      published' = if (d == "Write") target else published,
      publications' = if (d == "Write") publications + 1 else publications,
      linked' = linked, queued' = queued, receipt' = receipt,
      keepThread, keepBoard,
    }

  val safe = queued <= 1 and cards <= 1 and (linked implies queued == 1) and last >= -1
    and publications <= 1 and (published != 0 implies publications == 1)
    and transcriptBytes <= ByteLimit

  action stepAsk =
    nondet who = Set(1, 2).oneOf()
    nondet topicIn = Set(1, 2).oneOf()
    nondet revIn = Set(revision, revision + 1).oneOf()
    nondet width = Set(1, 2, 3, 4).oneOf()
    nondet added = Set(0, 9, ByteLimit, ByteLimit + 1).oneOf()
    ask(who, topicIn, revIn, width, added)

  action stepOther =
    nondet matching = Set(true, false).oneOf()
    otherWriter(matching)

  action stepObserve =
    nondet matches = Set(true, false).oneOf()
    nondet running = Set(true, false).oneOf()
    observe(matches, running)

  action stepHit =
    nondet source = Set("topic:a", "topic:b", "topic:general").oneOf()
    nondet general = Set(true, false).oneOf()
    hit(source, general)

  action stepClaim =
    nondet prior = Set(0, 7, 8).oneOf()
    nondet target = Set(7, 8).oneOf()
    nondet version = Set(1, 2).oneOf()
    nondet seen = Set(0, 1, 2).oneOf()
    claimIntent(prior, seen, target, version)

  action stepComplete =
    nondet target = Set(0, 7, 8).oneOf()
    nondet version = Set(1, 2).oneOf()
    completeIntent(target, version)

  action step = any {
    stepAsk, archive, closeThread, breakThread, plan, applyCard, stepOther, editCard, rewind, recover, repeatPromote,
    stepObserve, stepHit, stepClaim, stepComplete,
  }

  run askRun = init.then(ask(1, 1, 0, 2, 0)).then(ask(1, 1, 1, 1, 0)).expect(safe)
  run refusalRun = init.then(ask(2, 1, 0, 2, 0)).then(ask(1, 2, 0, 2, 0)).then(ask(1, 1, 5, 2, 0)).then(breakThread).then(ask(1, 1, 1, 2, 0)).expect(safe)
  run overflowRun = init.then(seedTail(Limit - 3)).then(ask(1, 1, 0, 4, 0)).then(ask(1, 1, 0, 2, 0)).then(ask(1, 1, 1, 1, 0)).expect(safe)
  run closeRun = init.then(ask(1, 1, 0, 2, 0)).then(closeThread).then(closeThread).then(ask(1, 1, 2, 2, 0)).expect(safe)
  run archivedRun = init.then(archive).then(ask(1, 1, 1, 2, 0)).expect(safe)
  run promoteRun = init.then(plan).then(recover).then(repeatPromote).expect(safe)
  run adoptRun = init.then(plan).then(applyCard).then(recover).then(repeatPromote).expect(safe)
  run replaceRun = init.then(plan).then(otherWriter(false)).then(recover).then(recover).expect(safe)
  run indeterminateRun = init.then(plan).then(applyCard).then(editCard).then(recover).expect(safe)
  run corruptRun = init.then(plan).then(rewind).then(recover).expect(safe)
  run receiptRun = init.then(observe(true, false)).then(plan).then(observe(true, false)).then(observe(true, true)).then(recover).then(observe(false, false)).then(observe(true, false)).expect(safe)
  // The second writer read no intent: it may not replace the first one's.
  run claimRun = init.then(claimIntent(0, 0, 7, 1)).then(claimIntent(0, 0, 8, 1)).then(claimIntent(7, 1, 8, 1))
    .then(claimIntent(7, 1, 7, 1)).expect(safe)
  run completionRun = init.then(claimIntent(0, 0, 8, 1)).then(completeIntent(7, 1)).then(completeIntent(8, 1))
    .then(completeIntent(8, 1)).then(completeIntent(7, 1)).then(claimIntent(0, 0, 7, 1)).expect(safe)
  // A replacement keeps the target: the first writer changes nothing, the second
  // completes, and a repeat is finished.
  run replacedRun = init.then(claimIntent(0, 0, 8, 1)).then(claimIntent(8, 1, 8, 2)).then(completeIntent(8, 1))
    .expect(published == 0 and slot == 8 and tag == 2 and out == "Stale")
    .then(completeIntent(8, 2)).then(completeIntent(8, 1))
    .expect(safe and published == 8 and slot == 0 and out == "Finished")
  // The claimant read (8, 1), which (8, 2) has replaced: the same target is not
  // the same intent.
  run staleClaimRun = init.then(claimIntent(0, 0, 8, 1)).then(claimIntent(8, 1, 8, 2)).then(claimIntent(8, 1, 8, 1))
    .expect(safe and out == "Stale" and slot == 8 and tag == 2)
  // One byte over the bound is refused, the exact size is admitted and a full
  // transcript takes nothing more.
  run bytesRun = init.then(seedSize(ByteLimit - 10)).then(ask(1, 1, 0, 2, 11))
    .expect(out == "Overflow" and transcriptBytes == ByteLimit - 10)
    .then(ask(1, 1, 0, 2, 10)).expect(out == "Admitted" and transcriptBytes == ByteLimit)
    .then(ask(1, 1, 1, 1, 1)).expect(safe and out == "Overflow")
  run retrievalRun = init.then(hit("topic:a", false)).then(hit("topic:general", false)).then(hit("topic:general", true)).then(hit("topic:b", true)).expect(safe)
}
