// Decision model of local task handover packets. Each step records its inputs
// and the expected decision so a separate consumer can replay them through the
// public Odin decisions.
module task_handover {
  type Observation = {
    opName: str,
    priorPhase: int,
    current: bool,
    rootSame: bool,
    receiptSame: bool,
    attemptSame: bool,
    liveOk: bool,
    requestSame: bool,
    decision: str,
    packetCount: int,
    flag: bool,
    atA: int,
    idA: int,
    atB: int,
    idB: int,
    presence: bool,
    confirmed: bool,
    submitted: bool,
    identified: bool,
    mutating: bool,
    profileName: str,
    fieldName: str,
    hasCurrent: bool,
    sameAttempt: bool,
    priorTerminal: bool,
    runUsed: bool,
    generationNow: int,
    expectedGeneration: int,
    visibleTasks: int,
    terminalB: bool,
    supplied: bool,
    screenTrait: bool,
  }

  // 1 bound, 2 requested, 3 sealed
  var phase: int
  var packets: int
  var last: Observation

  pure val blank: Observation = {
    opName: "init", priorPhase: 1, current: true, rootSame: true, receiptSame: true,
    attemptSame: true, liveOk: true, requestSame: true, decision: "none", packetCount: 0,
    flag: false, atA: 0, idA: 0, atB: 0, idB: 0, presence: false, confirmed: false,
    submitted: false, identified: false, mutating: false, profileName: "None", fieldName: "none",
    hasCurrent: false, sameAttempt: false, priorTerminal: false, runUsed: false, generationNow: 0,
    expectedGeneration: 0, visibleTasks: 0, terminalB: false, supplied: false, screenTrait: false,
  }

  action init = all { phase' = 1, packets' = 0, last' = blank }

  action requestStep(cur: bool, root: bool, receipt: bool, attempt: bool, live: bool): bool = {
    val exact = cur and root and receipt and attempt and live
    val outcome =
      if (not(exact)) "Conflict"
      else if (phase == 1) "Apply"
      else if (phase == 2) "Replay"
      else "Conflict"
    all {
      phase' = if (outcome == "Apply") 2 else phase,
      packets' = packets,
      last' = blank.with("opName", "request").with("priorPhase", phase).with("current", cur)
        .with("rootSame", root).with("receiptSame", receipt).with("attemptSame", attempt)
        .with("liveOk", live).with("decision", outcome).with("packetCount", packets),
    }
  }

  action sealStep(cur: bool, root: bool, receipt: bool, attempt: bool, live: bool, req: bool): bool = {
    val exact = root and receipt and attempt and live
    val outcome =
      if (not(cur and req)) "Conflict"
      else if (phase == 3) "Replay"
      else if (phase == 2 and exact) "Apply"
      else "Conflict"
    val count = if (outcome == "Apply") packets + 1 else packets
    all {
      phase' = if (outcome == "Apply") 3 else phase,
      packets' = count,
      last' = blank.with("opName", "seal").with("priorPhase", phase).with("current", cur)
        .with("rootSame", root).with("receiptSame", receipt).with("attemptSame", attempt)
        .with("liveOk", live).with("requestSame", req).with("decision", outcome)
        .with("packetCount", count),
    }
  }

  action orderStep(timeA: int, first: int, timeB: int, second: int): bool = all {
    phase' = phase,
    packets' = packets,
    last' = blank.with("opName", "order").with("atA", timeA).with("idA", first)
      .with("atB", timeB).with("idB", second).with("packetCount", packets)
      .with("flag", timeA > timeB or (timeA == timeB and first > second)),
  }

  action answerStep(local: bool, committed: bool, sent: bool): bool = all {
    phase' = phase,
    packets' = packets,
    last' = blank.with("opName", "answer").with("presence", local).with("confirmed", committed)
      .with("submitted", sent).with("packetCount", packets)
      .with("flag", not(local) and not(committed)),
  }

  action grantStep(profile: str, known: bool, writes: bool, rootName: str): bool = all {
    phase' = phase,
    packets' = packets,
    last' = blank.with("opName", "grant").with("profileName", profile).with("identified", known)
      .with("mutating", writes).with("fieldName", rootName).with("packetCount", packets)
      .with("flag", known and (
        (profile == "Request" and writes and rootName == "requestTaskHandover") or
        (profile == "Packet" and not(writes) and rootName == "taskHandover") or
        (profile == "Awaiting" and not(writes) and rootName == "tasksAwaitingHandover"))),
  }

  action bindStep(has: bool, same: bool, closed: bool, reused: bool, live: bool,
      generation: int, guard: int, tasks: int): bool = {
    val outcome =
      if (not(has)) {
        if (reused or guard != 0 or not(live) or tasks >= 64) "Conflict" else "Apply"
      } else if (same and guard + 1 == generation) "Replay"
      else if (reused or not(closed) or guard != generation or generation >= 16 or not(live)) "Conflict"
      else "Apply"
    all {
      phase' = phase,
      packets' = packets,
      last' = blank.with("opName", "bind").with("hasCurrent", has).with("sameAttempt", same)
        .with("priorTerminal", closed).with("runUsed", reused).with("liveOk", live)
        .with("generationNow", generation).with("expectedGeneration", guard).with("visibleTasks", tasks)
        .with("decision", outcome).with("packetCount", packets),
    }
  }

  // Two sealed packets of one task. The first is a current open input packet.
  action selectStep(timeA: int, first: int, timeB: int, second: int, cur: bool, closed: bool,
      local: bool, filtered: bool, screen: bool): bool = {
    val secondWins = timeB > timeA or (timeB == timeA and second > first)
    val listed =
      if (secondWins) cur and not(closed) and (not(filtered) or not(local) or screen)
      else true
    all {
      phase' = phase,
      packets' = packets,
      last' = blank.with("opName", "select").with("atA", timeA).with("idA", first)
        .with("atB", timeB).with("idB", second).with("current", cur).with("terminalB", closed)
        .with("presence", local).with("supplied", filtered).with("screenTrait", screen)
        .with("flag", listed).with("packetCount", packets),
    }
  }

  action step = {
    nondet a = Set(true, false).oneOf()
    nondet b = Set(true, false).oneOf()
    nondet c = Set(true, false).oneOf()
    nondet d = Set(true, false).oneOf()
    nondet e = Set(true, false).oneOf()
    nondet f = Set(true, false).oneOf()
    any {
      requestStep(a, b, c, d, e),
      sealStep(a, b, c, d, e, f),
      answerStep(a, b, c),
    }
  }

  val inv = packets <= 1 and (phase == 3 iff packets == 1)

  run sealOnceTest = init
    .then(requestStep(true, true, true, true, true))
    .then(requestStep(true, true, true, true, true))
    .then(sealStep(true, true, true, true, true, true))
    .then(sealStep(true, true, true, true, true, true))
    .expect(packets == 1 and last.decision == "Replay")

  run scopeTest = init
    .then(requestStep(true, false, true, true, true))
    .expect(last.decision == "Conflict")

  run receiptTest = init
    .then(requestStep(true, true, false, true, true))
    .expect(last.decision == "Conflict")

  run attemptTest = init
    .then(requestStep(true, true, true, false, true))
    .expect(last.decision == "Conflict")

  run ownerLostTest = init
    .then(requestStep(true, true, true, true, true))
    .then(sealStep(true, true, true, true, false, true))
    .expect(packets == 0 and last.decision == "Conflict")

  run tieTest = init
    .then(orderStep(1, 2, 1, 1))
    .expect(last.flag)

  run answerTest = init
    .then(answerStep(false, false, true))
    .expect(last.flag)

  run grantTest = init
    .then(grantStep("Packet", true, true, "requestTaskHandover"))
    .expect(not(last.flag))

  run bindTest = init
    .then(bindStep(false, false, false, false, true, 0, 0, 0))
    .expect(last.decision == "Apply")
    .then(bindStep(true, true, false, true, false, 1, 0, 1))
    .expect(last.decision == "Replay")
    .then(bindStep(true, false, false, false, true, 1, 1, 1))
    .expect(last.decision == "Conflict")
    .then(bindStep(true, false, true, false, true, 1, 1, 1))
    .expect(last.decision == "Apply")
    .then(bindStep(true, false, true, false, true, 16, 16, 1))
    .expect(last.decision == "Conflict")
    .then(bindStep(false, false, false, false, true, 0, 0, 64))
    .expect(last.decision == "Conflict")

  // A newer closed or filtered packet never revives the older one.
  run selectTest = init
    .then(selectStep(1, 1, 2, 2, true, true, false, false, false))
    .expect(not(last.flag))
    .then(selectStep(2, 2, 1, 1, false, false, false, false, false))
    .expect(last.flag)
    .then(selectStep(1, 1, 2, 2, false, false, false, false, false))
    .expect(not(last.flag))
    .then(selectStep(1, 1, 2, 2, true, false, true, true, false))
    .expect(not(last.flag))
}
