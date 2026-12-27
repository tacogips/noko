// One-shot sessionModels request of `noko workflow serve --runtime --models`
// (docs/migration/noko-graphql-models.md). The model covers identification,
// preflight, skip, the single dispatch, read result, projection, interruption,
// settlement and finish. Every state keeps the decoded input of the action that
// produced it, so a replay can drive the production modelquery decisions and
// the runtimesession wrapper from inputs alone.
module graphql_models {
  type Input = { op: str, identityOk: bool, principalOk: bool, fieldOk: bool, noArgs: bool, readOk: bool, projected: bool }

  var inp: Input
  var identified: bool
  var admitted: bool
  var denied: bool
  var granted: bool
  var reads: int
  var published: bool
  var failed: bool
  var finished: bool

  pure def mkInput(o: str, i: bool, p: bool, f: bool, n: bool, r: bool, pr: bool): Input =
    { op: o, identityOk: i, principalOk: p, fieldOk: f, noArgs: n, readOk: r, projected: pr }

  pure def bothTrue(x: bool, y: bool): bool = x and y
  pure def rootOk(p: bool, f: bool, n: bool): bool = p and f and n

  action init = all {
    inp' = mkInput("init", false, false, false, false, false, false),
    identified' = false,
    admitted' = false,
    denied' = false,
    granted' = false,
    reads' = 0,
    published' = false,
    failed' = false,
    finished' = false,
  }

  // The transport identifies the bearer. A foreign identity never identifies.
  action identify(i: bool): bool = all {
    not(finished), not(identified), not(granted),
    inp' = mkInput("identify", i, false, false, false, false, false),
    identified' = i,
    admitted' = admitted,
    denied' = denied,
    granted' = granted,
    reads' = reads,
    published' = published,
    failed' = failed,
    finished' = finished,
  }

  // The engine authorizes each planned root. A denial latches and closes the gate.
  action check(p: bool, f: bool, n: bool): bool = all {
    not(finished), identified, not(granted), not(published),
    inp' = mkInput("check", identified, p, f, n, false, false),
    denied' = if (denied) true else not(rootOk(p, f, n)),
    admitted' = if (denied) false else rootOk(p, f, n),
    identified' = identified,
    granted' = granted,
    reads' = reads,
    published' = published,
    failed' = failed,
    finished' = finished,
  }

  // The only read. Needs identity, an admitted gate and no earlier dispatch.
  action dispatch: bool = all {
    not(finished), identified, admitted, not(denied), not(granted), reads == 0,
    inp' = mkInput("dispatch", true, true, true, true, false, false),
    granted' = true,
    reads' = 1,
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    published' = published,
    failed' = failed,
    finished' = finished,
  }

  // Publication needs a successful read and a complete projection.
  action settle(r: bool, pr: bool): bool = all {
    granted, not(finished),
    inp' = mkInput("settle", true, true, true, true, r, pr),
    granted' = false,
    published' = bothTrue(r, pr),
    failed' = not(bothTrue(r, pr)),
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
    finished' = finished,
  }

  // Transport ended while the read was granted. Settles unavailable.
  action interrupt: bool = all {
    granted, not(finished),
    inp' = mkInput("interrupt", true, true, true, true, false, false),
    granted' = false,
    published' = false,
    failed' = true,
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
    finished' = finished,
  }

  action finish: bool = all {
    not(granted), not(finished),
    inp' = mkInput("finish", true, true, true, true, false, false),
    finished' = true,
    granted' = granted,
    published' = published,
    failed' = failed,
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
  }

  action step = any {
    all {
      nondet i = Set(true, false).oneOf()
      identify(i)
    },
    all {
      nondet p = Set(true, false).oneOf()
      nondet f = Set(true, false).oneOf()
      nondet n = Set(true, false).oneOf()
      check(p, f, n)
    },
    dispatch,
    all {
      nondet r = Set(true, false).oneOf()
      nondet pr = Set(true, false).oneOf()
      settle(r, pr)
    },
    interrupt,
    finish,
    all {
      finished,
      inp' = inp,
      identified' = identified,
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
  val publishNeedsRead = published implies (reads == 1 and not(failed) and not(granted) and identified)
  val grantNeedsRead = granted implies (reads == 1 and identified)
  val noPublishAndFail = not(published and failed)
  val inv = atMostOneRead and publishNeedsRead and grantNeedsRead and noPublishAndFail

  // Deterministic witnesses.
  run reachableFailedReadTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(false, false))
      .expect(not(published) and not(granted) and failed and reads == 1)
  run skippedTerminalRepeatTest =
    init.then(identify(true)).then(finish).then(step).then(step)
      .expect(finished and not(published) and not(failed) and reads == 0)
  run publishedTerminalRepeatTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(true, true)).then(finish).then(step).then(step)
      .expect(finished and published and not(failed) and reads == 1)
  run failedTerminalRepeatTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(false, false)).then(finish).then(step).then(step)
      .expect(finished and not(published) and failed and reads == 1)
  run successTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(true, true)).then(finish)
      .expect(published and not(failed) and reads == 1 and finished)
  run lateDenialTest =
    init.then(identify(true)).then(check(true, true, true)).then(check(false, true, true)).then(dispatch).fail()
  run skippedRootTest =
    init.then(identify(true)).then(finish).expect(reads == 0 and not(published) and finished)
  run foreignIdentityTest =
    init.then(identify(false)).then(finish).expect(not(identified) and reads == 0 and not(published) and finished)
  run foreignIdentityCheckRefusedTest =
    init.then(identify(false)).then(check(true, true, true)).fail()
  run failedReadTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(false, true))
      .expect(not(published) and failed and reads == 1)
  run projectionFailureTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(true, false))
      .expect(not(published) and failed and reads == 1)
  run interruptedGrantTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(interrupt).then(finish)
      .expect(not(published) and failed and reads == 1 and finished)
  run repeatedDispatchTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(true, true)).then(dispatch).fail()
  run repeatedSettleTest =
    init.then(identify(true)).then(check(true, true, true)).then(dispatch).then(settle(false, false)).then(settle(true, true)).fail()
  run deniedFieldTest =
    init.then(identify(true)).then(check(true, false, true)).expect(denied and not(admitted) and reads == 0)
  run argumentDeniedTest =
    init.then(identify(true)).then(check(true, true, false)).then(dispatch).fail()
}
