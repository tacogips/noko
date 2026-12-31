// One launcher ticket and one lock-local review. Binding tags stand for full
// equality at the adapter boundary; the clock values are raw nanoseconds.
module approval {
  type Binding = { argv: int, caller: int, runID: int, nonce: int, verified: bool,
                   root: int, verb: str, sequence: int, source: int, desired: int,
                   transaction: int, review: int }
  type Event = { op: str, grant: Binding, fault: str, time: int, result: str, argv: List[List[int]], actor: str,
                 primary: str, cleanup: str, publication: str }
  pure val WINDOW = 600000000000
  pure val DEADLINE = 800000000000
  pure val base: Binding = { argv: 1, caller: 1, runID: 1, nonce: 1, verified: true,
                            root: 1, verb: "Upgrade", sequence: 1, source: 1, desired: 3,
                            transaction: 1, review: 1 }
  pure def expected(verb: str): Binding = base.with("verb", verb)
    .with("desired", if (verb == "Recover" or verb == "Complete") 1 else if (verb == "Rollback") 2 else 3)
  pure def edit(g: Binding, fault: str): Binding =
    if (fault == "argv") g.with("argv", 2)
    else if (fault == "caller") g.with("caller", 2)
    else if (fault == "run") g.with("runID", 2)
    else if (fault == "nonce") g.with("nonce", 0)
    else if (fault == "unverified") g.with("verified", false)
    else if (fault == "root") g.with("root", 2)
    else if (fault == "verb") g.with("verb", "Install")
    else if (fault == "sequence") g.with("sequence", 2)
    else if (fault == "source") g.with("source", 2)
    else if (fault == "pin") g.with("desired", 4)
    else if (fault == "desired") g.with("desired", 0)
    else if (fault == "transaction") g.with("transaction", 2)
    else if (fault == "review") g.with("review", 2)
    else g
  pure def event(op: str, grant: Binding, fault: str, time: int, result: str): Event =
    { op: op, grant: grant, fault: fault, time: time, result: result, argv: [], actor: "Holder",
      primary: "None", cleanup: "None", publication: "Unchanged" }
  pure def ticketLive(t: int): bool = t > 0 and t < DEADLINE and DEADLINE - t <= WINDOW
  pure def decision(want: Binding, g: Binding, layout: str, time: int): str =
    if (layout == "conflict") "Busy"
    else if (Set("interrupted", "fenced", "aliased", "foreign").contains(layout)) "Recovery_Required"
    else if (g.root != want.root or g.review != want.review or g.sequence != want.sequence) "Stale"
    else if (layout == "incompatible" and want.verb == "Upgrade") "Unauthorized"
    else if (g.desired != want.desired and want.verb == "Rollback") "Mismatch"
    else if (g != want or not(ticketLive(time))) "Unauthorized"
    else if (want.verb == "Complete") "Complete"
    else "Allow"

  // The digest class denotes the exact length-framed, ordered byte vector.
  pure val originalArgv = [[117, 112], [65], [66]]
  pure val changedArgv = [[117, 112], [66], [65]]
  pure def argvMatches(argv: List[List[int]], digestClass: int): bool =
    digestClass == 1 and argv == originalArgv
  pure def acceptedClock(previous: int, sample: int): bool =
    ticketLive(sample) and sample >= previous

  type Session = { phase: str, review: Binding, grant: Binding, held: bool, layout: str, now: int,
           spent: bool, reply: bool, effects: int, lost: bool, approvedRecovery: bool, physical: bool, outer: bool, checked: bool,
           acceptedAt: int, snapshotAt: int, grantAt: int, attempts: int, acquisitions: int, releases: int,
           journal: int, receipt: int, inodeChanges: int }
  var s: Session
  var last: Event
  var dispatched: bool

  pure def initial(physical: bool): Session =
    { phase: "Initial", review: base, grant: base, held: false, layout: "exact", now: 0,
      spent: false, reply: false, effects: 0, lost: false, approvedRecovery: false,
      physical: physical, outer: false, checked: false, acceptedAt: 0, attempts: 0,
      acquisitions: 0, releases: 0, snapshotAt: 0, grantAt: 0, journal: 0, receipt: 0, inodeChanges: 0 }
  action init = all { s' = initial(false), last' = event("init", base, "exact", 0, "None"), dispatched' = true }
  action physicalInit = all { s' = initial(true), last' = event("init", base, "exact", 0, "None"), dispatched' = true }

  action outerAcquire: bool = all {
    s.physical, s.phase == "Preview", not(s.outer), not(s.checked),
    s' = s.with("outer", true),
    dispatched' = true,
    last' = event("outerAcquire", s.review, "exact", s.now, "Held"),
  }

  action validateWire(fault: str, argv: List[List[int]], sample: int): bool = {
    val g = edit(s.review, fault)
    val ok = argvMatches(argv, g.argv) and ticketLive(sample) and fault != "peer" and fault != "wire"
      and g.caller == s.review.caller and g.runID == s.review.runID
    all {
      s.physical, s.phase == "Preview", s.outer, not(s.checked),
      s' = if (ok) s.with("checked", true).with("acceptedAt", sample).with("now", sample)
        else s.with("phase", "Done"),
      dispatched' = true,
      last' = event("validateWire", g, fault, sample, if (ok) "Validated" else "Unauthorized").with("argv", argv),
    }
  }

  action compete(kind: str): bool = all {
    s.physical, s.outer, s.held,
    s' = s,
    dispatched' = true,
    last' = event(kind, s.grant, "conflict", s.now, "Busy")
      .with("actor", "Competitor").with("primary", "Busy"),
  }

  action outerRelease: bool = all {
    s.physical, s.outer, not(s.held), s.phase == "Done",
    s' = s.with("outer", false),
    dispatched' = true,
    last' = event("outerRelease", s.grant, "exact", s.now, "Released"),
  }

  action preview(verb: str): bool = all {
    s.phase == "Initial",
    s' = s.with("phase", "Preview").with("review", expected(verb)),
    dispatched' = true,
    last' = event("preview", expected(verb), "exact", s.now, if (verb == "Complete") "Complete" else "Preview"),
  }

  action acquire(fault: str, time: int): bool = {
    val g = edit(s.review, fault)
    val verdict = decision(s.review, g, fault, time)
    val clockOK = acceptedClock(s.acceptedAt, time)
    val result = if (s.physical and not(clockOK) and Set("Allow", "Complete").contains(verdict))
      "Unauthorized" else verdict
    val held = result != "Busy"
    all {
      s.phase == "Preview", not(s.physical) or (s.outer and s.checked),
      s.physical or time >= s.now,
      s' = s.with("phase", if (result == "Allow") "Lease"
        else if (result == "Complete") "ReadOnly" else if (result == "Busy") "Done" else "Denied")
                .with("held", held).with("grant", g).with("layout", fault).with("now", time)
        .with("acceptedAt", if (clockOK and (result == "Allow" or result == "Complete")) time else s.acceptedAt)
        .with("acquisitions", if (held) s.acquisitions + 1 else s.acquisitions)
        .with("snapshotAt", if (held) time else 0),
      dispatched' = true,
      last' = event("acquire", g, fault, time, result),
    }
  }

  // The installer grant sample follows the snapshot sample, before launcher send.
  action sampleGrant(time: int): bool = {
    val ok = acceptedClock(s.acceptedAt, time)
    all {
      s.physical, s.phase == "Lease", s.held, s.grantAt == 0,
      s' = if (ok) s.with("grantAt", time).with("acceptedAt", time).with("now", time)
        else s.with("phase", "Denied").with("now", time),
      dispatched' = true,
      last' = event("sampleGrant", s.grant, "exact", time, if (ok) "Validated" else "Unauthorized")
        .with("primary", if (ok) "None" else "Authority"),
    }
  }

  action consume(time: int, fault: str): bool = {
    val g = edit(s.grant, fault)
    val verdict = decision(s.review, g, fault, time)
    val result = if (s.physical and not(acceptedClock(s.acceptedAt, time)) and verdict == "Allow")
      "Unauthorized" else verdict
    val ok = s.phase == "Lease" and s.held and not(s.spent) and result == "Allow"
    all {
      s.held, s.physical or time >= s.now, s.phase == "Lease" or s.spent,
      not(s.physical) or s.grantAt != 0,
      s' = if (ok) s.with("phase", "Attempt").with("spent", true).with("now", time)
        .with("attempts", s.attempts + 1).with("acceptedAt", time)
        else if (s.spent) s.with("now", time)
        else s.with("phase", "Denied").with("now", time),
      dispatched' = true,
      last' = event("consume", g, fault, time, if (ok) "Attempted" else if (s.spent) "Spent" else result),
    }
  }

  action response(answer: str, time: int): bool = {
    val positive = answer == "positive" and ticketLive(time)
      and (not(s.physical) or acceptedClock(s.acceptedAt, time))
    all {
      s.phase == "Attempt", s.physical or time >= s.now,
      s' = s.with("phase", if (positive) "Positive" else "Denied").with("reply", positive).with("now", time)
        .with("lost", answer == "lost").with("acceptedAt", if (positive) time else s.acceptedAt),
      dispatched' = true,
      last' = event("reply", s.grant, answer, time, if (positive) "Positive" else "Unauthorized")
        .with("primary", if (positive) "None" else "Authority")
        .with("publication", if (positive) "Unchanged" else "Recovery_Required"),
    }
  }

  action effect(fault: str, time: int): bool = {
    val g = edit(s.grant, fault)
    val verdict = decision(s.review, g, fault, time)
    val result = if (s.physical and not(acceptedClock(s.acceptedAt, time)) and verdict == "Allow")
      "Unauthorized" else verdict
    val ok = s.held and s.spent and s.reply and result == "Allow"
    all {
      s.phase == "Positive", s.physical or time >= s.now,
      s' = s.with("phase", if (ok) "Applied" else "Denied").with("now", time)
        .with("effects", if (ok) 1 else 0).with("acceptedAt", if (ok) time else s.acceptedAt)
        .with("journal", if (ok) 1 else s.journal).with("inodeChanges", if (ok) 1 else s.inodeChanges)
        .with("approvedRecovery", ok and s.review.verb == "Recover" and s.review.source == 1),
      dispatched' = true,
      last' = event("effect", g, fault, time, if (ok) "Applied" else result)
        .with("primary", if (ok) "None" else if (result == "Unauthorized") "Authority" else result)
        .with("publication", "Recovery_Required"),
    }
  }

  action regressedClock(time: int): bool = all {
    s.held, time < s.now,
    s' = s,
    dispatched' = true,
    last' = event("clock", s.grant, "regressed", time, "Unauthorized"),
  }

  action publishReceipt: bool = all {
    s.physical, s.phase == "Applied", s.held, s.journal == 1, s.receipt == 0,
    s' = s.with("receipt", 1).with("journal", 0),
    dispatched' = true,
    last' = event("publishReceipt", s.grant, "exact", s.now, "Published").with("publication", "Committed"),
  }

  action release: bool = all {
    s.held,
    s' = s.with("phase", "Done").with("held", false).with("releases", s.releases + 1),
    dispatched' = true,
    last' = event("release", s.grant, "exact", s.now, "Released"),
  }

  pure val times = Set(0, DEADLINE - WINDOW - 1, DEADLINE - WINDOW, DEADLINE - WINDOW + 1,
    DEADLINE - 1, DEADLINE, DEADLINE + 1)
  pure val faults = Set("exact", "argv", "caller", "run", "nonce", "unverified", "root", "verb", "sequence",
    "source", "pin", "desired", "transaction", "review", "conflict", "incompatible", "interrupted",
    "fenced", "aliased", "foreign")

  action stutter: bool = all { s.phase == "Done", s' = s, last' = last, dispatched' = false }

  action step = any {
    outerAcquire, outerRelease, compete("acquireConflict"), compete("consumeConflict"), publishReceipt,
    {
      nondet t = times.oneOf()
      any {
        validateWire("exact", originalArgv, t), validateWire("exact", changedArgv, t),
        validateWire("peer", originalArgv, t), validateWire("wire", originalArgv, t)
      }
    },
    {
      nondet verb = Set("Upgrade", "Rollback", "Recover", "Complete").oneOf()
      preview(verb)
    },
    {
      nondet fault = faults.oneOf()
      nondet time = times.oneOf()
      acquire(fault, time)
    },
    {
      nondet t = times.oneOf()
      any { consume(t, "exact"), consume(t, "review"), consume(t, "conflict"),
            effect("exact", t), effect("root", t), effect("foreign", t), regressedClock(t), sampleGrant(t) }
    },
    {
      nondet answer = Set("positive", "negative", "lost").oneOf()
      nondet t = times.oneOf()
      response(answer, t)
    },
    release,
    stutter,
  }

  val safe = and {
    s.acquisitions == s.releases + (if (s.held) 1 else 0),
    s.attempts == (if (s.spent) 1 else 0),
    s.physical and s.held implies (s.outer and s.checked),
    s.acceptedAt == 0 or ticketLive(s.acceptedAt),
    s.physical and s.grantAt != 0 implies
      (ticketLive(s.snapshotAt) and ticketLive(s.grantAt) and s.snapshotAt <= s.grantAt and s.grantAt <= s.acceptedAt),
    s.effects == 0 implies (s.journal == 0 and s.receipt == 0 and s.inodeChanges == 0),
    s.receipt != 0 implies (s.effects == 1 and s.journal == 0),
    last.op == "validateWire" and last.result == "Unauthorized" implies
      (not(s.checked) and not(s.held) and s.acquisitions == 0 and s.attempts == 0),
    last.actor == "Competitor" implies s.held and last.result == "Busy",
    s.effects >= 0 and s.effects <= 1,
    s.reply implies s.spent,
    s.effects == 1 implies (s.reply and s.grant == s.review and s.review.verb != "Complete"),
    last.result == "Attempted" implies (s.held and s.spent and ticketLive(last.time) and last.grant == s.review),
    last.result == "Applied" implies (s.held and s.reply and s.spent and last.grant == s.review and ticketLive(last.time)),
    s.lost implies (s.spent and not(s.reply) and s.effects == 0),
    s.approvedRecovery implies (s.effects == 1 and s.grant.verb == "Recover"
      and s.grant.desired == s.grant.source and s.grant.source == 1),
    s.review.verb == "Complete" implies (not(s.spent) and s.effects == 0),
    not(s.held) implies s.phase == "Initial" or s.phase == "Preview" or s.phase == "Done",
  }
  val noSpentLoss = not(s.lost and last.result == "Spent")
  val noApprovedRecovery = not(s.approvedRecovery)

  pure val LIVE = DEADLINE - WINDOW
  action upgrade = init.then(preview("Upgrade"))
  action recovery = init.then(preview("Recover"))
  action leased = upgrade.then(acquire("exact", LIVE))
  action attempted = leased.then(consume(LIVE, "exact"))
  action positive = attempted.then(response("positive", LIVE))

  run approved_recovery_run = recovery.then(acquire("exact", LIVE)).then(consume(LIVE, "exact"))
    .then(response("positive", LIVE)).then(effect("exact", LIVE)).expect(safe and not(noApprovedRecovery))
    .then(release).expect(safe and not(s.held) and s.effects == 1)
  run lost_reply_run = attempted.then(response("lost", LIVE)).then(consume(LIVE, "exact"))
    .expect(safe and not(noSpentLoss)).then(release)
  run negative_reply_run = attempted.then(response("negative", LIVE)).then(consume(LIVE, "exact"))
    .expect(safe and last.result == "Spent" and s.effects == 0).then(release)
  run preview_complete_run = init.then(preview("Complete")).expect(not(s.spent))
    .then(acquire("exact", LIVE)).expect(safe and last.result == "Complete" and not(s.spent))
    .then(release).expect(safe and not(s.held) and s.effects == 0)
  run clock_zero_run = upgrade.then(acquire("exact", 0)).expect(safe and last.result == "Unauthorized")
  run ticket_window_run = upgrade.then(acquire("exact", LIVE - 1)).expect(safe and last.result == "Unauthorized")
  run monotonic_clock_run = attempted.then(regressedClock(LIVE - 1))
    .expect(safe and last.result == "Unauthorized" and s.now == LIVE and s.spent and s.effects == 0)
  run expiry_minus_one_run = positive.then(effect("exact", DEADLINE - 1)).expect(safe and s.effects == 1)
  run expiry_equal_run = positive.then(effect("exact", DEADLINE)).expect(safe and s.effects == 0 and last.result == "Unauthorized")
    .then(consume(DEADLINE, "exact")).expect(last.result == "Spent").then(release)
  run expiry_plus_one_run = attempted.then(response("positive", DEADLINE + 1)).expect(safe and not(s.reply))
  run expired_fresh_run = upgrade.then(acquire("exact", DEADLINE)).expect(safe and last.result == "Unauthorized")
  run expired_recovery_run = recovery.then(acquire("exact", DEADLINE)).expect(safe and last.result == "Unauthorized")
  run empty_recovery_desired_run = recovery.then(acquire("desired", LIVE)).expect(safe and last.result == "Unauthorized")
  run argv_binding_run = upgrade.then(acquire("argv", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run caller_binding_run = upgrade.then(acquire("caller", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run run_binding_run = upgrade.then(acquire("run", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run nonce_binding_run = upgrade.then(acquire("nonce", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run verified_binding_run = upgrade.then(acquire("unverified", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run verb_binding_run = upgrade.then(acquire("verb", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run source_binding_run = upgrade.then(acquire("source", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run transaction_binding_run = upgrade.then(acquire("transaction", LIVE))
    .expect(safe and last.result == "Unauthorized" and not(s.spent)).then(release)
  run incompatible_run = upgrade.then(acquire("incompatible", LIVE)).expect(safe and last.result == "Unauthorized")
  run rollback_pin_run = init.then(preview("Rollback")).then(acquire("pin", LIVE)).expect(safe and last.result == "Mismatch")
  run stale_root_run = positive.then(effect("root", LIVE)).expect(safe and last.result == "Stale" and s.effects == 0)
  run stale_review_run = leased.then(consume(LIVE, "review")).expect(safe and last.result == "Stale" and not(s.spent))
  run conflict_run = recovery.then(acquire("conflict", LIVE)).expect(safe and last.result == "Busy")
  run interrupted_run = upgrade.then(acquire("interrupted", LIVE)).expect(safe and last.result == "Recovery_Required")
  run fenced_run = recovery.then(acquire("fenced", LIVE)).expect(safe and last.result == "Recovery_Required")
  run aliased_run = recovery.then(acquire("aliased", LIVE)).expect(safe and last.result == "Recovery_Required")
  run foreign_run = positive.then(effect("foreign", LIVE)).expect(safe and last.result == "Recovery_Required" and s.effects == 0)
  action physicalUpgrade = physicalInit.then(preview("Upgrade")).then(outerAcquire)
  action physicalTicket = physicalUpgrade.then(validateWire("exact", originalArgv, LIVE))
  action physicalLease = physicalTicket.then(acquire("exact", LIVE + 1)).then(sampleGrant(LIVE + 1))
  run physical_argv_binding_run = physicalUpgrade.then(validateWire("exact", changedArgv, LIVE))
    .expect(safe and last.result == "Unauthorized" and s.outer and s.acquisitions == 0 and s.attempts == 0)
    .then(outerRelease).expect(safe and not(s.outer) and s.effects == 0)
  run physical_competing_lease_run = physicalLease.then(compete("acquireConflict"))
    .expect(safe and s.held and s.acquisitions == 1 and s.attempts == 0)
    .then(compete("consumeConflict")).expect(safe and s.held and s.attempts == 0)
    .then(consume(LIVE + 1, "exact")).then(response("positive", LIVE + 1)).then(effect("exact", LIVE + 1))
    .expect(safe and s.effects == 1 and s.attempts == 1).then(publishReceipt).then(release).then(outerRelease)
    .then(stutter).expect(safe and not(dispatched) and s.releases == 1)
  run physical_pre_attempt_regression_run = physicalLease.then(consume(LIVE, "exact"))
    .expect(safe and s.phase == "Denied" and s.attempts == 0 and s.acceptedAt == LIVE + 1)
  run physical_reply_regression_run = physicalLease.then(consume(LIVE + 1, "exact"))
    .then(response("positive", LIVE)).expect(safe and s.phase == "Denied" and s.spent and not(s.reply))
    .then(consume(LIVE + 1, "exact")).then(consume(LIVE + 1, "exact"))
    .expect(safe and dispatched and last.result == "Spent" and s.attempts == 1 and s.effects == 0)
  run physical_post_reply_regression_run = physicalLease.then(consume(LIVE + 1, "exact"))
    .then(response("positive", LIVE + 1)).then(regressedClock(LIVE))
    .expect(safe and s.phase == "Positive" and s.acceptedAt == LIVE + 1)
    .then(effect("exact", LIVE)).expect(safe and s.phase == "Denied" and s.spent and s.effects == 0)
  run physical_snapshot_regression_run = physicalUpgrade.then(validateWire("exact", originalArgv, LIVE + 1))
    .then(acquire("exact", LIVE)).expect(safe and last.result == "Unauthorized" and s.held and s.attempts == 0)

  run physical_grant_regression_run = physicalTicket.then(acquire("exact", LIVE + 1)).then(sampleGrant(LIVE))
    .expect(safe and s.phase == "Denied" and s.snapshotAt == LIVE + 1 and s.grantAt == 0 and not(s.spent))
  run physical_expiry_after_reply_run = physicalLease.then(consume(LIVE + 1, "exact"))
    .then(response("positive", DEADLINE - 1)).then(effect("exact", DEADLINE))
    .expect(safe and s.spent and s.effects == 0 and last.publication == "Recovery_Required")
  run physical_recover_complete_run = physicalInit.then(preview("Complete")).then(outerAcquire)
    .then(validateWire("exact", originalArgv, LIVE)).then(acquire("exact", LIVE))
    .expect(safe and last.result == "Complete" and s.attempts == 0 and s.effects == 0 and s.receipt == 0)
    .then(release).then(outerRelease).expect(safe and s.releases == 1 and not(s.outer))

}
