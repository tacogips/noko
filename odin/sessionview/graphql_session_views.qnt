// One-shot session view request of `noko workflow serve --session-views`
// (docs/migration/noko-graphql-session-views.md). The model covers
// identification, preflight, skip, the single dispatch, the typed read
// outcome, projection, interruption, settlement and finish. Grants are 1
// family, 2 result and 3 progress, and the field of each grant has the same
// number. Codes are 0 for OK and 1 to 9 for the typed refusals. Every state
// keeps the decoded input of the action that produced it, so a replay can
// drive the production sessionview decisions and the runtimesession wrapper
// from inputs alone.
module graphql_session_views {
  type Input = {
    op: str, grant: int, field: int, identityOk: bool, principalOk: bool, tupleOk: bool,
    isQuery: bool, argsEmpty: bool, code: int, projected: bool
  }

  var inp: Input
  var grant: int
  var identified: bool
  var admitted: bool
  var denied: bool
  var granted: bool
  var reads: int
  var viewed: bool
  var refused: bool
  var failed: bool
  var finished: bool

  pure def mkInput(o: str, g: int, f: int, i: bool, p: bool, t: bool, q: bool, a: bool, c: int, pr: bool): Input =
    { op: o, grant: g, field: f, identityOk: i, principalOk: p, tupleOk: t, isQuery: q, argsEmpty: a, code: c, projected: pr }

  pure def bothTrue(x: bool, y: bool): bool = x and y
  pure def rootOk(g: int, f: int, p: bool, t: bool, q: bool, a: bool): bool =
    p and t and q and a and g >= 1 and g <= 3 and f == g
  pure def viewOf(c: int, pr: bool): bool = pr and c == 0
  pure def refusalOf(c: int, pr: bool): bool = pr and c != 0

  action initWith(g: int): bool = all {
    inp' = mkInput("init", g, 0, false, false, false, false, false, 0, false),
    grant' = g,
    identified' = false,
    admitted' = false,
    denied' = false,
    granted' = false,
    reads' = 0,
    viewed' = false,
    refused' = false,
    failed' = false,
    finished' = false,
  }

  action init = all {
    nondet g = Set(1, 2, 3).oneOf()
    initWith(g)
  }

  // The transport identifies the bearer. A foreign identity never identifies.
  action identify(i: bool): bool = all {
    not(finished), not(identified), not(granted),
    inp' = mkInput("identify", grant, 0, i, false, false, false, false, 0, false),
    grant' = grant,
    identified' = i,
    admitted' = admitted,
    denied' = denied,
    granted' = granted,
    reads' = reads,
    viewed' = viewed,
    refused' = refused,
    failed' = failed,
    finished' = finished,
  }

  // The engine authorizes each planned root. A denial latches and closes the gate.
  action check(f: int, p: bool, t: bool, q: bool, a: bool): bool = all {
    not(finished), identified, not(granted), not(viewed), not(refused),
    inp' = mkInput("check", grant, f, identified, p, t, q, a, 0, false),
    denied' = if (denied) true else not(rootOk(grant, f, p, t, q, a)),
    admitted' = if (denied) false else rootOk(grant, f, p, t, q, a),
    grant' = grant,
    identified' = identified,
    granted' = granted,
    reads' = reads,
    viewed' = viewed,
    refused' = refused,
    failed' = failed,
    finished' = finished,
  }

  // The only read. Needs identity, an admitted gate and no earlier dispatch.
  action dispatch: bool = all {
    not(finished), identified, admitted, not(denied), not(granted), reads == 0,
    inp' = mkInput("dispatch", grant, grant, true, true, true, true, true, 0, false),
    granted' = true,
    reads' = 1,
    grant' = grant,
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    viewed' = viewed,
    refused' = refused,
    failed' = failed,
    finished' = finished,
  }

  // A view needs code OK, a complete projection and a live settlement. A typed
  // refusal publishes only its code. An incomplete projection publishes nothing.
  action settle(c: int, pr: bool): bool = all {
    granted, not(finished),
    inp' = mkInput("settle", grant, grant, true, true, true, true, true, c, pr),
    granted' = false,
    viewed' = viewOf(c, pr),
    refused' = refusalOf(c, pr),
    failed' = not(pr),
    grant' = grant,
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
    finished' = finished,
  }

  // Transport ended while the read was granted. Settles unavailable.
  action interrupt: bool = all {
    granted, not(finished),
    inp' = mkInput("interrupt", grant, grant, true, true, true, true, true, 0, false),
    granted' = false,
    viewed' = false,
    refused' = false,
    failed' = true,
    grant' = grant,
    identified' = identified,
    admitted' = admitted,
    denied' = denied,
    reads' = reads,
    finished' = finished,
  }

  action finish: bool = all {
    not(granted), not(finished),
    inp' = mkInput("finish", grant, grant, true, true, true, true, true, 0, false),
    finished' = true,
    grant' = grant,
    granted' = granted,
    viewed' = viewed,
    refused' = refused,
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
      nondet f = Set(0, 1, 2, 3).oneOf()
      nondet p = Set(true, false).oneOf()
      nondet t = Set(true, false).oneOf()
      nondet q = Set(true, false).oneOf()
      nondet a = Set(true, false).oneOf()
      check(f, p, t, q, a)
    },
    dispatch,
    all {
      nondet c = Set(0, 1, 2, 3, 4, 5, 6, 7, 8, 9).oneOf()
      nondet pr = Set(true, false).oneOf()
      settle(c, pr)
    },
    interrupt,
    finish,
    all {
      finished,
      inp' = inp,
      grant' = grant,
      identified' = identified,
      granted' = granted,
      viewed' = viewed,
      refused' = refused,
      failed' = failed,
      admitted' = admitted,
      denied' = denied,
      reads' = reads,
      finished' = finished,
    },
  }

  val atMostOneRead = reads <= 1
  val publishNeedsRead = (viewed or refused) implies (reads == 1 and not(failed) and not(granted) and identified)
  val grantNeedsRead = granted implies (reads == 1 and identified)
  val noPublishAndFail = not((viewed or refused) and failed)
  val exclusive = not(viewed and refused)
  val inv = atMostOneRead and publishNeedsRead and grantNeedsRead and noPublishAndFail and exclusive

  // Deterministic witnesses for each grant.
  run familySuccessTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(0, true)).then(finish)
      .expect(viewed and not(refused) and not(failed) and reads == 1 and finished)
  run resultSuccessTest =
    initWith(2).then(identify(true)).then(check(2, true, true, true, true)).then(dispatch).then(settle(0, true)).then(finish)
      .expect(viewed and not(failed) and reads == 1 and finished)
  run progressSuccessTest =
    initWith(3).then(identify(true)).then(check(3, true, true, true, true)).then(dispatch).then(settle(0, true)).then(finish)
      .expect(viewed and not(failed) and reads == 1 and finished)
  // Denials before any read.
  run foreignFieldTest =
    initWith(1).then(identify(true)).then(check(2, true, true, true, true)).expect(denied and not(admitted) and reads == 0)
  run foreignSubjectTest =
    initWith(1).then(identify(true)).then(check(1, false, true, true, true)).expect(denied and not(admitted) and reads == 0)
  run changedTupleTest =
    initWith(2).then(identify(true)).then(check(2, true, false, true, true)).expect(denied and not(admitted) and reads == 0)
  run mutationDeniedTest =
    initWith(3).then(identify(true)).then(check(3, true, true, false, true)).expect(denied and not(admitted) and reads == 0)
  run argumentDeniedTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, false)).then(dispatch).fail()
  run lateDenialTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(check(2, true, true, true, true)).then(dispatch).fail()
  run foreignIdentityTest =
    initWith(1).then(identify(false)).then(finish).expect(not(identified) and reads == 0 and not(viewed) and finished)
  run foreignIdentityCheckRefusedTest =
    initWith(1).then(identify(false)).then(check(1, true, true, true, true)).fail()
  run skippedRootTest =
    initWith(2).then(identify(true)).then(finish).expect(reads == 0 and not(viewed) and not(refused) and finished)
  // Each typed snapshot refusal publishes only its code.
  run missingRefusalTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(1, true))
      .expect(refused and not(viewed) and not(failed) and reads == 1)
  run corruptRefusalTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(2, true))
      .expect(refused and not(viewed) and not(failed))
  run mixedRefusalTest =
    initWith(3).then(identify(true)).then(check(3, true, true, true, true)).then(dispatch).then(settle(3, true))
      .expect(refused and not(viewed) and not(failed))
  run staleRefusalTest =
    initWith(2).then(identify(true)).then(check(2, true, true, true, true)).then(dispatch).then(settle(4, true))
      .expect(refused and not(viewed) and not(failed))
  run unmonitoredRefusalTest =
    initWith(3).then(identify(true)).then(check(3, true, true, true, true)).then(dispatch).then(settle(5, true))
      .expect(refused and not(viewed) and not(failed))
  run policyRefusalTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(6, true))
      .expect(refused and not(viewed) and not(failed))
  run unsupportedRefusalTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(7, true))
      .expect(refused and not(viewed) and not(failed))
  run limitRefusalTest =
    initWith(3).then(identify(true)).then(check(3, true, true, true, true)).then(dispatch).then(settle(8, true))
      .expect(refused and not(viewed) and not(failed))
  run ioRefusalTest =
    initWith(2).then(identify(true)).then(check(2, true, true, true, true)).then(dispatch).then(settle(9, true))
      .expect(refused and not(viewed) and not(failed))
  // Failure and interruption never publish.
  run failedSettlementTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(0, false))
      .expect(not(viewed) and not(refused) and failed and reads == 1)
  run interruptedGrantTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(interrupt).then(finish)
      .expect(not(viewed) and not(refused) and failed and reads == 1 and finished)
  run repeatedDispatchTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(0, true)).then(dispatch).fail()
  run repeatedSettleTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(settle(0, false)).then(settle(0, true)).fail()
  run finishWhileGrantedRefusedTest =
    initWith(1).then(identify(true)).then(check(1, true, true, true, true)).then(dispatch).then(finish).fail()
}
