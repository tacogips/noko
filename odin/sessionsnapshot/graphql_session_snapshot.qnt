// One workflowSession attempt
// (docs/migration/noko-graphql-session-snapshot.md). The model covers
// reservation, identification, preflight, skip, the single dispatch, the typed
// read answer, projection, interruption, settlement and retirement. The frozen
// run ID is 7. Outcomes are 0 unread, 1 confirmed, 2 missing and 3 failed.
// Causes are the ordinals of the production enum, 0 nonterminal, 1 succeeded
// and 5 cancelled. Every state keeps the decoded input of the action that
// produced it, so a replay drives the production decisions from inputs alone.
module graphql_session_snapshot {
  type Input = {
    op: str, identityOk: bool, principalOk: bool, ownerOk: bool, rootOk: bool, grantOk: bool,
    isQuery: bool, fieldOk: bool, argCount: int, argIsString: bool, arg: int,
    answer: int, answerId: int, cause: int, live: bool
  }

  var inp: Input
  var borrowed: bool
  var identified: bool
  var admitted: bool
  var denied: bool
  var granted: bool
  var reads: int
  var outcome: int
  var returnedId: int
  var causeNo: int
  var projectDone: bool
  var projected: bool
  var status: str
  var published: bool
  var reason: str
  var failed: bool
  var retired: bool

  pure val FROZEN = 7

  pure val blank: Input = {
    op: "init", identityOk: false, principalOk: false, ownerOk: false, rootOk: false, grantOk: false,
    isQuery: false, fieldOk: false, argCount: 0, argIsString: false, arg: 0,
    answer: 0, answerId: 0, cause: 0, live: false
  }

  pure def statusOf(c: int): str =
    if (c == 0) "null" else if (c == 1) "completed" else if (c == 5) "cancelled" else "failed"

  pure def missReason(o: int): str =
    if (o == 2) "SESSION_NOT_FOUND" else if (o == 3) "SESSION_STORE_ERROR" else "UNAVAILABLE"

  action init = all {
    inp' = blank,
    borrowed' = false,
    identified' = false,
    admitted' = false,
    denied' = false,
    granted' = false,
    reads' = 0,
    outcome' = 0,
    returnedId' = 0,
    causeNo' = 0,
    projectDone' = false,
    projected' = false,
    status' = "unset",
    published' = false,
    reason' = "none",
    failed' = false,
    retired' = false,
  }

  action keepRead = all {
    reads' = reads,
    outcome' = outcome,
    returnedId' = returnedId,
    causeNo' = causeNo,
    projectDone' = projectDone,
    projected' = projected,
  }

  action keepGate = all {
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
  }

  action keepResult = all {
    status' = status,
    published' = published,
    reason' = reason,
    failed' = failed,
  }

  action reserveAttempt = all {
    not(borrowed), not(retired), reads == 0, not(identified), not(denied),
    inp' = blank.with("op", "reserve"),
    borrowed' = true,
    granted' = granted,
    retired' = retired,
    keepGate, keepRead, keepResult,
  }

  action identifyBearer(i: bool): bool = all {
    borrowed, not(identified), not(granted), reads == 0,
    inp' = blank.with("op", "identify").with("identityOk", i),
    identified' = i,
    admitted' = admitted,
    denied' = denied,
    borrowed' = borrowed,
    granted' = granted,
    retired' = retired,
    keepRead, keepResult,
  }

  pure def rootAllowed(i: Input): bool =
    i.principalOk and i.ownerOk and i.rootOk and i.grantOk and i.isQuery and i.fieldOk and
      i.argCount == 1 and i.argIsString and i.arg == FROZEN

  // The engine authorizes each planned root. A denial latches.
  action planRoot(p: bool, o: bool, r: bool, g: bool, q: bool, f: bool, n: int, s: bool, a: int): bool = {
    val request = blank.with("op", "plan").with("principalOk", p).with("ownerOk", o).with("rootOk", r)
      .with("grantOk", g).with("isQuery", q).with("fieldOk", f).with("argCount", n)
      .with("argIsString", s).with("arg", a)
    val ok = identified and borrowed and rootAllowed(request)
    all {
      borrowed, not(granted), reads == 0,
      inp' = request,
      denied' = if (denied) true else not(ok),
      admitted' = if (denied) false else ok,
      reason' = if (denied or not(ok)) "FORBIDDEN" else reason,
      status' = status,
      published' = published,
      failed' = failed,
      identified' = identified,
      borrowed' = borrowed,
      granted' = granted,
      retired' = retired,
      keepRead,
    }
  }

  // A skipped field is authorized and never resolved.
  action skipRoot = all {
    borrowed, admitted, not(denied), not(granted), reads == 0,
    inp' = blank.with("op", "skip"),
    borrowed' = borrowed,
    granted' = granted,
    retired' = retired,
    keepGate, keepRead, keepResult,
  }

  action dispatchRead = all {
    borrowed, admitted, not(denied), not(granted), reads == 0,
    inp' = blank.with("op", "dispatch"),
    granted' = true,
    reads' = 1,
    borrowed' = borrowed,
    retired' = retired,
    outcome' = outcome,
    returnedId' = returnedId,
    causeNo' = causeNo,
    projectDone' = projectDone,
    projected' = projected,
    keepGate, keepResult,
  }

  action answerRead(o: int, rid: int, c: int): bool = all {
    granted, outcome == 0,
    inp' = blank.with("op", "answer").with("answer", o).with("answerId", rid).with("cause", c),
    outcome' = o,
    returnedId' = rid,
    causeNo' = c,
    reads' = reads,
    projectDone' = projectDone,
    projected' = projected,
    borrowed' = borrowed,
    granted' = granted,
    retired' = retired,
    keepGate, keepResult,
  }

  action projectValue(ok: bool): bool = {
    val complete = ok and outcome == 1 and returnedId == FROZEN
    all {
      granted, outcome != 0, not(projectDone),
      inp' = blank.with("op", "project").with("live", ok),
      projectDone' = true,
      projected' = complete,
      status' = if (complete) statusOf(causeNo) else status,
      reads' = reads,
      outcome' = outcome,
      returnedId' = returnedId,
      causeNo' = causeNo,
      published' = published,
      reason' = reason,
      failed' = failed,
      borrowed' = borrowed,
      granted' = granted,
      retired' = retired,
      keepGate,
    }
  }

  // A release needs a live settlement of a complete projection. A settlement
  // that fails has lost the session and its reservation.
  action settleRead(ok: bool): bool = {
    val release = ok and projected and outcome == 1 and returnedId == FROZEN
    all {
      granted, projectDone,
      inp' = blank.with("op", "settle").with("live", ok),
      granted' = false,
      published' = release,
      failed' = not(release),
      status' = if (release) status else "unset",
      reason' = if (release) "none" else missReason(outcome),
      borrowed' = (borrowed and ok),
      retired' = retired,
      keepGate, keepRead,
    }
  }

  action interruptRead = all {
    granted,
    inp' = blank.with("op", "interrupt"),
    granted' = false,
    published' = false,
    failed' = true,
    status' = "unset",
    reason' = "UNAVAILABLE",
    borrowed' = borrowed,
    retired' = retired,
    keepGate, keepRead,
  }

  action retireAttempt = all {
    borrowed, not(granted), not(retired),
    inp' = blank.with("op", "retire"),
    borrowed' = false,
    retired' = true,
    granted' = granted,
    keepGate, keepRead, keepResult,
  }

  action goodPlan = {
    nondet a = Set(7, 8).oneOf()
    planRoot(true, true, true, true, true, true, 1, true, a)
  }

  action anyPlan = {
    nondet p = Set(true, false).oneOf()
    nondet o = Set(true, false).oneOf()
    nondet r = Set(true, false).oneOf()
    nondet g = Set(true, false).oneOf()
    nondet q = Set(true, false).oneOf()
    nondet f = Set(true, false).oneOf()
    nondet n = Set(0, 1, 2).oneOf()
    nondet s = Set(true, false).oneOf()
    nondet a = Set(7, 8).oneOf()
    planRoot(p, o, r, g, q, f, n, s, a)
  }

  action step = any {
    reserveAttempt,
    { nondet i = Set(true, false).oneOf()
      identifyBearer(i) },
    goodPlan,
    anyPlan,
    skipRoot,
    dispatchRead,
    { nondet o = Set(1, 2, 3).oneOf()
      nondet rid = Set(7, 8).oneOf()
      nondet c = Set(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10).oneOf()
      answerRead(o, rid, c) },
    { nondet ok = Set(true, false).oneOf()
      projectValue(ok) },
    { nondet ok = Set(true, false).oneOf()
      settleRead(ok) },
    interruptRead,
    retireAttempt,
    all {
      retired or (not(borrowed) and reads == 1),
      inp' = inp,
      borrowed' = borrowed,
      granted' = granted,
      retired' = retired,
      keepGate, keepRead, keepResult,
    },
  }

  val atMostOneRead = reads <= 1
  val readNeedsAdmission = reads == 1 implies (admitted and identified and not(denied))
  val publishNeedsExactRead =
    published implies (reads == 1 and outcome == 1 and returnedId == FROZEN and projected and not(failed))
  val failureReleasesNothing = failed implies (not(published) and status == "unset")
  val inv = atMostOneRead and readNeedsAdmission and publishNeedsExactRead and failureReleasesNothing

  run admittedRun =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, true, 1, true, 7))
      .then(dispatchRead)

  run answeredRun(o: int, rid: int, c: int): bool =
    admittedRun.then(answerRead(o, rid, c)).then(projectValue(true)).then(settleRead(true))

  run successTest =
    answeredRun(1, 7, 1).then(retireAttempt).expect(published and status == "completed" and reads == 1 and retired)
  run pendingTest =
    answeredRun(1, 7, 0).expect(published and status == "null")
  run cancelledTest =
    answeredRun(1, 7, 5).expect(published and status == "cancelled")
  run failureCauseTest =
    answeredRun(1, 7, 6).expect(published and status == "failed")
  run missingTest =
    answeredRun(2, 7, 0).expect(not(published) and failed and reason == "SESSION_NOT_FOUND")
  run storeErrorTest =
    answeredRun(3, 7, 0).expect(not(published) and failed and reason == "SESSION_STORE_ERROR")
  run wrongReturnedIdTest =
    answeredRun(1, 8, 1).expect(not(published) and failed and reason == "UNAVAILABLE")
  run projectionFailureTest =
    admittedRun.then(answerRead(1, 7, 1)).then(projectValue(false)).then(settleRead(true))
      .expect(not(published) and failed)
  run lateSettlementTest =
    admittedRun.then(answerRead(1, 7, 1)).then(projectValue(true)).then(settleRead(false))
      .expect(not(published) and failed and not(borrowed) and status == "unset")
  run interruptedTest =
    admittedRun.then(interruptRead).then(retireAttempt).expect(not(published) and failed and reads == 1)
  run skippedTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, true, 1, true, 7))
      .then(skipRoot).then(retireAttempt).expect(reads == 0 and not(published))
  run foreignIdTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, true, 1, true, 8))
      .expect(denied and not(admitted) and reads == 0 and reason == "FORBIDDEN")
  run foreignSubjectTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(false, true, true, true, true, true, 1, true, 7))
      .expect(denied and reads == 0)
  run wrongOwnerTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, false, true, true, true, true, 1, true, 7))
      .expect(denied and reads == 0)
  run wrongRootTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, false, true, true, true, 1, true, 7))
      .expect(denied and reads == 0)
  run wrongGrantTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, false, true, true, 1, true, 7))
      .expect(denied and reads == 0)
  run mutationTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, false, true, 1, true, 7))
      .expect(denied and reads == 0)
  run foreignFieldTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, false, 1, true, 7))
      .expect(denied and reads == 0)
  run extraArgumentTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, true, 2, true, 7))
      .expect(denied and reads == 0)
  run untypedArgumentTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, true, 1, false, 7))
      .expect(denied and reads == 0)
  run foreignIdentityTest =
    init.then(reserveAttempt).then(identifyBearer(false)).then(planRoot(true, true, true, true, true, true, 1, true, 7))
      .expect(denied and not(identified) and reads == 0)
  run repeatedDispatchTest =
    answeredRun(1, 7, 1).then(dispatchRead).fail()
  run deniedDispatchTest =
    init.then(reserveAttempt).then(identifyBearer(true)).then(planRoot(true, true, true, true, true, true, 1, true, 8))
      .then(dispatchRead).fail()
  run retireWhileGrantedTest =
    admittedRun.then(retireAttempt).fail()
}
