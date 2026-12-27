// One-shot sessionEvents request of `noko workflow serve --runtime --events`
// (docs/migration/noko-graphql-events.md). The model covers authorization,
// the single dispatch, settlement, interruption and finish. Every state keeps
// the decoded input of the action that produced it, so a replay can drive the
// production eventquery decisions from inputs alone.
module graphql_events {
  pure val MAX_AFTER = 4096
  pure val MAX_LIMIT = 64

  type Input = { op: str, after: int, limit: int, principalOk: bool, confirmed: bool, projected: bool }

  var inp: Input
  var admitted: bool
  var denied: bool
  var granted: bool
  var reads: int
  var published: bool
  var failed: bool
  var finished: bool

  // Built by a pure helper so action parameters are not record fields (QNT200).
  pure def mkInput(o: str, a: int, l: int, p: bool, c: bool, pr: bool): Input =
    { op: o, after: a, limit: l, principalOk: p, confirmed: c, projected: pr }

  pure def boundsOk(a: int, l: int): bool = a >= 0 and a <= MAX_AFTER and l >= 1 and l <= MAX_LIMIT

  // Boolean combinations of action parameters live in pure helpers: `and` and
  // `or` directly over a parameter make the mode checker treat it as an action.
  pure def rootOk(a: int, l: int, p: bool): bool = p and boundsOk(a, l)
  pure def bothTrue(x: bool, y: bool): bool = x and y

  action init = all {
    inp' = { op: "init", after: 0, limit: 0, principalOk: false, confirmed: false, projected: false },
    admitted' = false,
    denied' = false,
    granted' = false,
    reads' = 0,
    published' = false,
    failed' = false,
    finished' = false,
  }

  // The engine authorizes each planned root. A denial latches and closes the gate.
  action check(a: int, l: int, p: bool): bool = all {
    not(finished), not(granted), not(published),
    inp' = mkInput("check", a, l, p, false, false),
    denied' = if (denied) true else not(rootOk(a, l, p)),
    admitted' = if (denied) false else rootOk(a, l, p),
    granted' = granted,
    reads' = reads,
    published' = published,
    failed' = failed,
    finished' = finished,
  }

  // The only read. Needs an admitted gate and no earlier dispatch.
  action dispatch: bool = all {
    not(finished), admitted, not(denied), not(granted), reads == 0,
    inp' = { op: "dispatch", after: 0, limit: 0, principalOk: true, confirmed: false, projected: false },
    granted' = true,
    reads' = 1,
    admitted' = admitted,
    denied' = denied,
    published' = published,
    failed' = failed,
    finished' = finished,
  }

  // Publication needs a confirmed and fully projected read.
  action settle(c: bool, pr: bool): bool = all {
    granted, not(finished),
    inp' = mkInput("settle", 0, 0, true, c, pr),
    granted' = false,
    published' = bothTrue(c, pr),
    failed' = not(bothTrue(c, pr)),
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
    finished' = finished,
  }

  // Transport ended while the read was granted. Settles unavailable.
  action interrupt: bool = all {
    granted, not(finished),
    inp' = { op: "interrupt", after: 0, limit: 0, principalOk: true, confirmed: false, projected: false },
    granted' = false,
    published' = false,
    failed' = true,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
    finished' = finished,
  }

  action finish: bool = all {
    not(granted), not(finished),
    inp' = { op: "finish", after: 0, limit: 0, principalOk: true, confirmed: false, projected: false },
    finished' = true,
    granted' = granted,
    published' = published,
    failed' = failed,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
  }

  action step = any {
    all {
      nondet a = Set(0, 1, 4096, 4097, -1).oneOf()
      nondet l = Set(0, 1, 64, 65).oneOf()
      nondet p = Set(true, false).oneOf()
      check(a, l, p)
    },
    dispatch,
    all {
      nondet c = Set(true, false).oneOf()
      nondet pr = Set(true, false).oneOf()
      settle(c, pr)
    },
    interrupt,
    finish,
    // Terminal stutter so a finished session is not a model deadlock.
    all {
      finished,
      inp' = inp,
      granted' = granted,
      published' = published,
      failed' = failed,
      admitted' = admitted,
      denied' = denied,
      reads' = reads,
      finished' = finished,
    },
  }

  val atMostOneRead = reads <= 1
  val publishNeedsRead = published implies (reads == 1 and not(failed) and not(granted))
  val grantNeedsRead = granted implies reads == 1
  val noPublishAndFail = not(published and failed)
  val inv = atMostOneRead and publishNeedsRead and grantNeedsRead and noPublishAndFail

  // Deterministic witnesses.
  run reachableFailedReadTest =
    init.then(check(1, 2, true)).then(dispatch).then(settle(false, false))
      .expect(not(published) and not(granted) and failed and reads == 1)
  run skippedTerminalRepeatTest =
    init.then(finish).then(step).then(step)
      .expect(finished and not(published) and not(failed) and reads == 0)
  run publishedTerminalRepeatTest =
    init.then(check(1, 2, true)).then(dispatch).then(settle(true, true)).then(finish).then(step).then(step)
      .expect(finished and published and not(failed) and reads == 1)
  run failedTerminalRepeatTest =
    init.then(check(1, 2, true)).then(dispatch).then(settle(false, false)).then(finish).then(step).then(step)
      .expect(finished and not(published) and failed and reads == 1)
  run successTest =
    init.then(check(0, 32, true)).then(dispatch).then(settle(true, true)).then(finish)
      .expect(published and not(failed) and reads == 1 and finished)
  run deniedPrincipalTest =
    init.then(check(0, 1, false)).expect(denied and not(admitted) and reads == 0)
  run zeroLimitDeniedTest =
    init.then(check(0, 0, true)).expect(denied and not(admitted) and reads == 0)
  run lateDenialTest =
    init.then(check(0, 32, true)).then(check(0, 0, true)).then(dispatch).fail()
  run invalidBoundsTest =
    init.then(check(4097, 1, true)).then(dispatch).fail()
  run foreignPrincipalTest =
    init.then(check(0, 1, false)).then(dispatch).fail()
  run skippedRootTest =
    init.then(finish).expect(reads == 0 and not(published) and finished)
  run failedConfirmationTest =
    init.then(check(1, 2, true)).then(dispatch).then(settle(false, true))
      .expect(not(published) and failed and reads == 1)
  run failedProjectionTest =
    init.then(check(1, 2, true)).then(dispatch).then(settle(true, false))
      .expect(not(published) and failed)
  run interruptedGrantTest =
    init.then(check(0, 1, true)).then(dispatch).then(interrupt).then(finish)
      .expect(not(published) and failed and reads == 1 and finished)
  run secondDispatchRefusedTest =
    init.then(check(0, 1, true)).then(dispatch).then(settle(true, true)).then(dispatch).fail()
  run finishWhileGrantedRefusedTest =
    init.then(check(0, 1, true)).then(dispatch).then(finish).fail()
}
