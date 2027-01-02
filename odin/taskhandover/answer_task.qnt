// Decision model of the answerTask operation. Each step records its inputs, the
// expected code and the effect counts so a separate consumer can replay them
// through the public Odin decisions.
module answer_task {
  type Observation = {
    opName: str,
    identity: bool,
    supplied: bool,
    equalPrincipal: bool,
    idsValid: bool,
    taskEqual: bool,
    questionEqual: bool,
    shapeOk: bool,
    found: bool,
    current: bool,
    terminal: bool,
    presence: bool,
    generationSame: bool,
    runSame: bool,
    questionSame: bool,
    revisionSame: bool,
    ownerFree: bool,
    pinSame: bool,
    value: bool,
    ownerLost: str,
    journalMatches: bool,
    code: str,
    pending: bool,
    answerCount: int,
    continuationCount: int,
  }

  var pending: bool
  var answerCount: int
  var recordedValue: bool
  var continuationCount: int
  var last: Observation

  pure val blank: Observation = {
    opName: "init", identity: true, supplied: false, equalPrincipal: true, idsValid: true,
    taskEqual: true, questionEqual: true, shapeOk: true, found: true, current: true, terminal: false,
    presence: false, generationSame: true, runSame: true, questionSame: true, revisionSame: true,
    ownerFree: true, pinSame: true, value: true, ownerLost: "never", journalMatches: true, code: "none",
    pending: true, answerCount: 0, continuationCount: 0,
  }

  action init = all {
    pending' = true, answerCount' = 0, recordedValue' = false, continuationCount' = 0, last' = blank,
  }

  action requestStep(known: bool, given: bool, same: bool, ids: bool, task: bool, question: bool, shape: bool): bool = {
    val outcome =
      if (not(known) or (given and not(same))) "Unauthorized"
      else if (not(ids)) "Invalid_Input"
      else if (not(task) or not(question)) "Unauthorized"
      else if (not(shape)) "Invalid_Input"
      else "Ok"
    all {
      pending' = pending, answerCount' = answerCount, recordedValue' = recordedValue,
      continuationCount' = continuationCount,
      last' = blank.with("opName", "request").with("identity", known).with("supplied", given)
        .with("equalPrincipal", same).with("idsValid", ids).with("taskEqual", task)
        .with("questionEqual", question).with("shapeOk", shape).with("code", outcome)
        .with("pending", pending).with("answerCount", answerCount)
        .with("continuationCount", continuationCount),
    }
  }

  // One attempt over the sealed packet. lost is "never", "beforeCommit" or
  // "afterCommit" and names where the run owner is lost.
  action attemptStep(there: bool, cur: bool, closed: bool, local: bool, gen: bool, run_: bool,
      quest: bool, rev: bool, free: bool, pin: bool, sent: bool, lost: str, matches: bool): bool = {
    val viewed =
      if (not(there)) "Not_Found"
      else if (not(quest) or not(gen) or not(run_)) "Conflict"
      else if (not(cur) or closed or local or not(pending)) "Conflict"
      else if (not(rev)) "Conflict"
      else "Ok"
    val continued = viewed == "Ok"
    val admitted = continued and free and pin
    val committed = admitted and lost != "beforeCommit"
    val outcome =
      if (not(continued)) viewed
      else if (not(admitted)) "Conflict"
      else if (lost != "never" or not(matches)) "Internal"
      else "Ok"
    val remaining = if (committed) false else pending
    val count = if (committed) answerCount + 1 else answerCount
    val calls = if (continued) continuationCount + 1 else continuationCount
    all {
      pending' = remaining, answerCount' = count, continuationCount' = calls,
      recordedValue' = if (committed) sent else recordedValue,
      last' = blank.with("opName", "attempt").with("found", there).with("current", cur)
        .with("terminal", closed).with("presence", local).with("generationSame", gen)
        .with("runSame", run_).with("questionSame", quest).with("revisionSame", rev)
        .with("ownerFree", free).with("pinSame", pin).with("value", sent).with("ownerLost", lost)
        .with("journalMatches", matches).with("code", outcome).with("pending", remaining)
        .with("answerCount", count).with("continuationCount", calls),
    }
  }

  // The CLI channel consumes the same Park.
  action cliStep(sent: bool): bool = {
    val remaining = false
    val count = if (pending) answerCount + 1 else answerCount
    all {
      pending' = remaining, answerCount' = count, continuationCount' = continuationCount,
      recordedValue' = if (pending) sent else recordedValue,
      last' = blank.with("opName", "cli").with("value", sent).with("pending", remaining)
        .with("answerCount", count).with("continuationCount", continuationCount),
    }
  }

  // A fresh process reads only durable state.
  action reopenStep = all {
    pending' = pending, answerCount' = answerCount, recordedValue' = recordedValue,
    continuationCount' = continuationCount,
    last' = blank.with("opName", "reopen").with("pending", pending).with("answerCount", answerCount)
      .with("continuationCount", continuationCount),
  }

  action liveAttempt(sent: bool): bool =
    attemptStep(true, true, false, false, true, true, true, true, true, true, sent, "never", true)

  action step = {
    nondet a = Set(true, false).oneOf()
    nondet b = Set(true, false).oneOf()
    nondet c = Set(true, false).oneOf()
    nondet d = Set(true, false).oneOf()
    nondet e = Set(true, false).oneOf()
    nondet f = Set(true, false).oneOf()
    nondet g = Set(true, false).oneOf()
    nondet lost = Set("never", "beforeCommit", "afterCommit").oneOf()
    any {
      requestStep(a, b, c, d, e, f, g),
      attemptStep(a, b, c, d, e, f, g, a, b, c, d, lost, e),
      liveAttempt(a),
      cliStep(a),
      reopenStep,
    }
  }

  val inv = answerCount <= 1 and (pending iff answerCount == 0) and
    (last.opName == "attempt" and last.code == "Ok" implies (answerCount == 1 and recordedValue == last.value))

  run trueOnceTest = init
    .then(liveAttempt(true))
    .expect(last.code == "Ok" and answerCount == 1 and recordedValue)
    .then(liveAttempt(true))
    .expect(last.code == "Conflict" and answerCount == 1)
    .then(liveAttempt(false))
    .expect(last.code == "Conflict" and recordedValue)

  run falseOnceTest = init
    .then(liveAttempt(false))
    .expect(last.code == "Ok" and not(recordedValue))
    .then(reopenStep)
    .expect(not(last.pending))

  run cliFirstTest = init
    .then(cliStep(true))
    .then(liveAttempt(false))
    .expect(last.code == "Conflict" and continuationCount == 0 and recordedValue)

  run ownerBusyTest = init
    .then(attemptStep(true, true, false, false, true, true, true, true, false, true, true, "never", true))
    .expect(last.code == "Conflict" and pending)
    .then(liveAttempt(true))
    .expect(last.code == "Ok")

  run driftTest = init
    .then(attemptStep(true, true, false, false, true, true, true, true, true, false, true, "never", true))
    .expect(last.code == "Conflict" and pending)

  run lostBeforeCommitTest = init
    .then(attemptStep(true, true, false, false, true, true, true, true, true, true, true, "beforeCommit", true))
    .expect(last.code == "Internal" and pending)
    .then(reopenStep)
    .then(liveAttempt(true))
    .expect(last.code == "Ok")

  run lostAfterCommitTest = init
    .then(attemptStep(true, true, false, false, true, true, true, true, true, true, true, "afterCommit", true))
    .expect(last.code == "Internal" and answerCount == 1)
    .then(reopenStep)
    .expect(not(last.pending))
    .then(liveAttempt(true))
    .expect(last.code == "Conflict")
    .then(liveAttempt(false))
    .expect(last.code == "Conflict")

  run staleRevisionTest = init
    .then(attemptStep(true, true, false, false, true, true, true, false, true, true, true, "never", true))
    .expect(last.code == "Conflict" and continuationCount == 0 and pending)

  run replacedAttemptTest = init
    .then(attemptStep(true, false, false, false, false, true, false, true, true, true, true, "never", true))
    .expect(last.code == "Conflict" and continuationCount == 0)

  run scopeTest = init
    .then(requestStep(true, true, false, false, true, true, false))
    .expect(last.code == "Unauthorized")
    .then(requestStep(true, false, false, false, true, true, true))
    .expect(last.code == "Invalid_Input")
    .then(requestStep(true, false, false, true, false, true, true))
    .expect(last.code == "Unauthorized")
    .then(requestStep(true, false, false, true, true, true, false))
    .expect(last.code == "Invalid_Input")
    .then(requestStep(false, false, false, true, true, true, true))
    .expect(last.code == "Unauthorized")
    .then(requestStep(true, true, true, true, true, true, true))
    .expect(last.code == "Ok" and continuationCount == 0)

  run missingTest = init
    .then(attemptStep(false, true, false, false, true, true, true, true, true, true, true, "never", true))
    .expect(last.code == "Not_Found" and pending)

  run evidenceTest = init
    .then(attemptStep(true, true, false, false, true, true, true, true, true, true, true, "never", false))
    .expect(last.code == "Internal" and answerCount == 1)
}
