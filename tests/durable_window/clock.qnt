// Clock priority of one window boundary sample, the expectations of
// runstate.decide_priority without stall. Cancellation precedes timeout and
// timeout precedes recovery ambiguity. Loss, regression and an instant at or
// after start plus duration are timeouts.
module clock {
  pure val START = 10
  pure val DURATION = 1000
  pure val LAST = 100
  pure val EXPIRY = START + DURATION

  type Sample = { now: int, cancel: bool, lost: bool, recovering: bool, dispatched: bool }

  pure val QUIET: Sample = { now: LAST, cancel: false, lost: false, recovering: false, dispatched: false }

  var inp: Sample
  var priority: str

  pure def decide(s: Sample): str =
    if (s.cancel) "Cancelled"
    else if (s.lost or s.now < LAST or s.now >= EXPIRY) "Timeout"
    else if (s.recovering and s.dispatched) "Ambiguous"
    else "Proceed"

  action init = all {
    inp' = QUIET,
    priority' = "Proceed",
  }

  action takeSample(s: Sample): bool = all {
    inp' = s,
    priority' = decide(s),
  }

  action step = {
    nondet now = Set(LAST - 1, LAST, EXPIRY - 1, EXPIRY, EXPIRY + 1).oneOf()
    nondet cancel = Bool.oneOf()
    nondet lost = Bool.oneOf()
    nondet recovering = Bool.oneOf()
    nondet dispatched = Bool.oneOf()
    takeSample({ now: now, cancel: cancel, lost: lost, recovering: recovering, dispatched: dispatched })
  }

  val safe = and {
    inp.cancel implies priority == "Cancelled",
    (not(inp.cancel) and (inp.lost or inp.now < LAST or inp.now >= EXPIRY)) implies priority == "Timeout",
    priority == "Ambiguous" implies (inp.recovering and inp.dispatched),
  }

  run justBeforeTest =
    init.then(takeSample(QUIET.with("now", EXPIRY - 1))).expect(priority == "Proceed")

  run equalityTest =
    init.then(takeSample(QUIET.with("now", EXPIRY))).expect(priority == "Timeout")

  run regressionTest =
    init.then(takeSample(QUIET.with("now", LAST - 1))).expect(priority == "Timeout")

  run lossTest =
    init.then(takeSample(QUIET.with("lost", true))).expect(priority == "Timeout")

  run cancelTieTest =
    init.then(takeSample(QUIET.with("now", EXPIRY).with("cancel", true))).expect(priority == "Cancelled")

  run recoveryTest =
    init
      .then(takeSample(QUIET.with("recovering", true).with("dispatched", true)))
      .expect(priority == "Ambiguous")
      .then(takeSample(QUIET.with("recovering", true).with("dispatched", true).with("now", EXPIRY)))
      .expect(priority == "Timeout")
}
