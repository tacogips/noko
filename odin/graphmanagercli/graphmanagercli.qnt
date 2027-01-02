// The dispatch decision of the historical manager commands, from
// docs/migration/noko-cli-graphql-session-manager-client.md. The expected
// values are written here from the design and do not call production.
// odin/graphmanagercli/replay applies every recorded input to the production
// decision and compares every observable.
module graphmanagercli {
  var op: str
  var spelled: str
  var route: str
  var issuedCall: str
  var parsedOk: bool
  var storeBound: bool
  var runId: int
  var fence: int
  var confirmedRun: int
  var confirmedFence: int
  var outcome: str
  var effects: int
  var consumed: bool

  pure def routeOf(word: str): str =
    if (word == "manager-session") "session"
    else if (word == "send-manager-message") "send"
    else if (word == "replay-communication") "replay"
    else "retry"

  pure def resultOf(used: bool, word: str, call: str, parsed: bool, bound: bool,
                    rid: int, fnc: int, crid: int, cfnc: int): str =
    if (used) "spent"
    else if (not(parsed) or routeOf(word) != call) "invalid"
    else if (not(bound)) "unbound"
    else if (call != "session" and (crid == 0 or rid != crid)) "wrongExecution"
    else if (call != "session" and (cfnc == 0 or fnc != cfnc)) "staleFence"
    else "dispatch"

  action init: bool = all {
    op' = "init",
    spelled' = "manager-session",
    route' = "session",
    issuedCall' = "session",
    parsedOk' = false,
    storeBound' = false,
    runId' = 0,
    fence' = 0,
    confirmedRun' = 0,
    confirmedFence' = 0,
    outcome' = "none",
    effects' = 0,
    consumed' = false,
  }

  action attemptCall(word: str, call: str, parsed: bool, bound: bool, rid: int, fnc: int, crid: int, cfnc: int): bool = {
    val decided = resultOf(consumed, word, call, parsed, bound, rid, fnc, crid, cfnc)
    val dispatched = decided == "dispatch"
    all {
      op' = "attempt",
      spelled' = word,
      route' = routeOf(word),
      issuedCall' = call,
      parsedOk' = parsed,
      storeBound' = bound,
      runId' = rid,
      fence' = fnc,
      confirmedRun' = crid,
      confirmedFence' = cfnc,
      outcome' = decided,
      effects' = (if (dispatched) effects + 1 else effects),
      consumed' = (consumed or dispatched),
    }
  }

  action step: bool = {
    nondet word = Set("manager-session", "send-manager-message", "replay-communication", "retry-communication",
                      "retry-communication-delivery").oneOf()
    nondet call = Set("session", "send", "replay", "retry").oneOf()
    nondet parsed = Set(true, false).oneOf()
    nondet bound = Set(true, false).oneOf()
    nondet rid = Set(0, 7, 8).oneOf()
    nondet fnc = Set(0, 2, 3).oneOf()
    nondet crid = Set(0, 7).oneOf()
    nondet cfnc = Set(0, 3).oneOf()
    attemptCall(word, call, parsed, bound, rid, fnc, crid, cfnc)
  }

  val safe = and {
    effects >= 0 and effects <= 1,
    consumed == (effects == 1),
    outcome == "dispatch" implies (parsedOk and storeBound and route == issuedCall),
    (outcome == "dispatch" and issuedCall != "session") implies
      (confirmedRun != 0 and runId == confirmedRun and confirmedFence != 0 and fence == confirmedFence),
  }

  run sessionSuccess_run = init
    .then(attemptCall("manager-session", "session", true, true, 0, 0, 0, 0))
    .expect(outcome == "dispatch" and effects == 1 and safe)

  run sendSuccess_run = init
    .then(attemptCall("send-manager-message", "send", true, true, 7, 3, 7, 3))
    .expect(outcome == "dispatch" and effects == 1 and safe)

  run replaySuccess_run = init
    .then(attemptCall("replay-communication", "replay", true, true, 7, 3, 7, 3))
    .expect(outcome == "dispatch" and safe)

  run retrySuccess_run = init
    .then(attemptCall("retry-communication", "retry", true, true, 7, 3, 7, 3))
    .expect(outcome == "dispatch" and safe)

  run deliveryRetrySuccess_run = init
    .then(attemptCall("retry-communication-delivery", "retry", true, true, 7, 3, 7, 3))
    .expect(outcome == "dispatch" and safe)

  run conflictingSources_run = init
    .then(attemptCall("replay-communication", "replay", false, true, 7, 3, 7, 3))
    .expect(outcome == "invalid" and effects == 0 and safe)

  run mismatchedCall_run = init
    .then(attemptCall("send-manager-message", "retry", true, true, 7, 3, 7, 3))
    .expect(outcome == "invalid" and effects == 0 and safe)

  run absentBinding_run = init
    .then(attemptCall("manager-session", "session", true, false, 0, 0, 0, 0))
    .expect(outcome == "unbound" and effects == 0 and safe)

  run wrongExecution_run = init
    .then(attemptCall("send-manager-message", "send", true, true, 8, 3, 7, 3))
    .expect(outcome == "wrongExecution" and effects == 0 and safe)

  run staleFence_run = init
    .then(attemptCall("send-manager-message", "send", true, true, 7, 2, 7, 3))
    .expect(outcome == "staleFence" and effects == 0 and safe)

  run repeatedDispatch_run = init
    .then(attemptCall("send-manager-message", "send", true, true, 7, 3, 7, 3))
    .then(attemptCall("send-manager-message", "send", true, true, 7, 3, 7, 3))
    .expect(outcome == "spent" and effects == 1 and safe)
}
