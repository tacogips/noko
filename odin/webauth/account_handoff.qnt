// Slice B worker custody. The reactor lends one selected physical slot.
// A loan reserves one completion credit through collection. Only the worker
// may touch a matching borrowed socket. Shutdown drains credits and joins
// before releasing owner storage. Accepted logout orders the next affected send.
module account_handoff {
  type Lease = { incarnation: int, slotIndex: int, generation: int, ticket: int }
  type Input = {
    op: str, lease: Lease, route: str, subject: str, pollKind: str,
    capacity: str, wake: str, schedule: str, returnKind: str,
    startup: str, stopCause: str, lockKind: str, clockKind: str,
  }
  type Custody = {
    phase: str, owner: str, socketOpen: bool, incarnation: int,
    generation: int, highTicket: int, loan: Lease, retired: Lease,
    credits: int, route: str, subject: str, pollKind: str, returnKind: str,
    workNotice: bool, returnNotice: bool, cancelled: bool,
    logoutPhase: str, logoutSubject: str,
  }
  type Prior = {
    phase: str, owner: str, lease: Lease, credits: int, socketOpen: bool,
    cancelled: bool, logoutPhase: str, logoutSubject: str, route: str, subject: str,
  }

  pure val noLease: Lease = { incarnation: 0, slotIndex: 0, generation: 0, ticket: 0 }
  pure val noInput: Input = {
    op: "init", lease: noLease, route: "na", subject: "na", pollKind: "na",
    capacity: "na", wake: "na", schedule: "na", returnKind: "na",
    startup: "na", stopCause: "na", lockKind: "na", clockKind: "na",
  }
  pure val cold: Custody = {
    phase: "cold", owner: "vacant", socketOpen: false, incarnation: 0,
    generation: 0, highTicket: 0, loan: noLease, retired: noLease, credits: 0,
    route: "na", subject: "na", pollKind: "na", returnKind: "na",
    workNotice: false, returnNotice: false, cancelled: false,
    logoutPhase: "none", logoutSubject: "na",
  }

  pure val routes = Set("registerOptions", "loginOptions", "registerFinish", "loginFinish", "status", "logout")
  pure val subjects = Set("U", "V")
  pure val startupInputs = Set("ready", "allocationFailure", "wakeFailure", "threadFailure", "serviceFailure")
  pure val wakeInputs = Set("sent", "saturated", "hardFailure")
  pure val schedules = Set("signal", "poll")
  pure val returnKinds = Set("body", "writable", "complete")
  pure val clocks = Set("before", "equal", "after", "failure")
  pure val mismatches = Set("missing", "incarnation", "slotIndex", "generation", "ticket")
  pure val leaseCases = mismatches.union(Set("exact"))
  pure val lastGeneration = 2
  pure val lastTicket = 4

  var s: Custody
  var inp: Input
  var prior: Prior
  var result: str
  var effect: str

  pure def preceding(c: Custody): Prior = {
    phase: c.phase, owner: c.owner, lease: c.loan, credits: c.credits,
    socketOpen: c.socketOpen, cancelled: c.cancelled, logoutPhase: c.logoutPhase,
    logoutSubject: c.logoutSubject, route: c.route, subject: c.subject,
  }

  action init = all {
    s' = cold, inp' = noInput, prior' = preceding(cold),
    result' = "initialized", effect' = "none",
  }

  action record(nextCustody: Custody, input: Input, previous: Prior, outcome: str, emitted: str): bool = all {
    s' = nextCustody, inp' = input, prior' = previous, result' = outcome, effect' = emitted,
  }

  pure def slotLease(c: Custody, ticketInput: int): Lease =
    { incarnation: c.incarnation, slotIndex: 1, generation: c.generation, ticket: ticketInput }

  // Use actual typed tuples on the wire, including the single-field probes.
  pure def nextLease(c: Custody): Lease =
    if (c.highTicket < lastTicket) slotLease(c, c.highTicket + 1) else noLease

  pure def alternate(value: int): int = if (value == 1) 2 else 1
  pure def observedLease(lease: Lease, changedField: str): Lease =
    if (changedField == "missing") noLease
    else if (changedField == "incarnation") lease.with("incarnation", alternate(lease.incarnation))
    else if (changedField == "slotIndex") lease.with("slotIndex", 2)
    else if (changedField == "generation") lease.with("generation", alternate(lease.generation))
    else if (changedField == "ticket") lease.with("ticket", alternate(lease.ticket))
    else lease

  pure def wakeResult(wakeInput: str): str =
    if (wakeInput == "hardFailure") "wakeFailed"
    else if (wakeInput == "saturated") "wakeCoalesced"
    else "notified"

  action start(inc: int, startupInput: str): bool = {
    val old = s
    val nextPhase = if (startupInput == "ready") "live"
      else if (startupInput == "serviceFailure") "stopping" else "neverStarted"
    all {
      old.phase == "cold",
      record({ ...old, phase: nextPhase, incarnation: inc },
        { ...noInput, op: "start", lease: { ...noLease, incarnation: inc }, startup: startupInput },
        preceding(old), if (nextPhase == "live") "ready" else "startupFailed",
        if (nextPhase == "live") "announce" else "none"),
    }
  }

  action openSocket: bool = {
    val old = s
    val available = old.owner == "vacant" and old.generation < lastGeneration
    val nextSocket = if (available) {
      ...old, owner: "reactor", socketOpen: true, generation: old.generation + 1, pollKind: "head",
    } else old
    all {
      old.phase == "live",
      record(nextSocket, { ...noInput, op: "openSocket" }, preceding(old),
        if (available) "opened" else if (old.owner == "vacant") "generationExhausted" else "occupied",
        if (available) "openSocket" else "none"),
    }
  }

  action submitDecision(leaseInput: Lease, routeInput: str, subjectInput: str,
    readiness: str, capacityInput: str, wakeInput: str, duplicate: bool): bool = {
    val old = s
    val fresh = nextLease(old)
    val occupied = old.owner != "reactor" or old.credits != 0
    val continuing = Set("body", "writable").contains(old.pollKind)
    val outcome =
      if (occupied and not(duplicate)) "occupied"
      else if (old.highTicket == lastTicket) "ticketExhausted"
      else if (leaseInput != fresh) "stale"
      else if (readiness != old.pollKind or not(Set("head", "body", "writable").contains(readiness))) "notReady"
      else if (continuing and (routeInput != old.route or subjectInput != old.subject)) "stale"
      else if (capacityInput == "full") "queueFull"
      else wakeResult(wakeInput)
    val granted = Set("notified", "wakeCoalesced", "wakeFailed").contains(outcome)
    val nextCustody = if (granted) {
      ...old, owner: "queued", loan: leaseInput, credits: old.credits + 1,
      highTicket: leaseInput.ticket, route: routeInput, subject: subjectInput,
      cancelled: wakeInput == "hardFailure", workNotice: wakeInput != "hardFailure",
      phase: if (wakeInput == "hardFailure") "stopping" else old.phase,
    } else old
    all {
      old.phase == "live", old.socketOpen,
      record(nextCustody, { ...noInput, op: "submit", lease: leaseInput, route: routeInput,
        subject: subjectInput, pollKind: readiness, capacity: capacityInput, wake: wakeInput },
        preceding(old), outcome, if (granted) "loan" else "none"),
    }
  }

  action submit(leaseInput: Lease, routeInput: str, subjectInput: str,
    readiness: str, capacityInput: str, wakeInput: str): bool =
    submitDecision(leaseInput, routeInput, subjectInput, readiness, capacityInput, wakeInput, false)

  action take(leaseInput: Lease, scheduling: str): bool = {
    val old = s
    val matches = leaseInput == old.loan
    val nextCustody = if (matches) { ...old, owner: "worker", workNotice: false } else old
    all {
      old.owner == "queued", scheduling == "poll" or old.workNotice,
      record(nextCustody, { ...noInput, op: "take", lease: leaseInput, schedule: scheduling },
        preceding(old), if (matches) "taken" else "stale", if (matches) "take" else "none"),
    }
  }

  action attemptDecision(leaseInput: Lease, operation: str, lockInput: str, timeInput: str,
    allowReturned: bool, bypassLogout: bool): bool = {
    val old = s
    val borrowed = old.owner == "worker" or (allowReturned and old.owner == "returned")
    val affected = old.logoutSubject == old.subject
    val outcome =
      if (not(borrowed) or not(old.socketOpen)) "notWorker"
      else if (leaseInput != old.loan) "stale"
      else if (old.phase != "live" or old.cancelled) "cancelled"
      else if (affected and old.logoutPhase == "applied") "retired"
      else if (affected and old.logoutPhase == "pending" and not(bypassLogout)) "logoutFirst"
      else if (operation == "access") "accessed"
      else if (lockInput == "busy") "busy"
      else if (timeInput != "before") "deadline"
      else "sent"
    all {
      Set("worker", "returned").contains(old.owner),
      record(old, { ...noInput, op: operation, lease: leaseInput, lockKind: lockInput, clockKind: timeInput },
        preceding(old), outcome,
        if (outcome == "accessed") "workerAccess" else if (outcome == "sent") "protectedAttempt" else "none"),
    }
  }

  action accessSocket(leaseInput: Lease): bool =
    attemptDecision(leaseInput, "access", "na", "na", false, false)

  action sendAttempt(leaseInput: Lease, lockInput: str, timeInput: str): bool =
    attemptDecision(leaseInput, "sendAttempt", lockInput, timeInput, false, false)

  action handback(leaseInput: Lease, disposition: str, wakeInput: str): bool = {
    val old = s
    val matches = leaseInput == old.loan
    val invalidated = old.logoutPhase != "none" and old.logoutSubject == old.subject
    val stopped = old.phase == "stopping" or old.cancelled or wakeInput == "hardFailure"
    val nextCustody = if (matches) {
      ...old, owner: "returned", returnKind: if (stopped or invalidated) "cancelled" else disposition,
      returnNotice: wakeInput != "hardFailure",
      phase: if (wakeInput == "hardFailure") "stopping" else old.phase,
      cancelled: stopped,
    } else old
    all {
      old.owner == "worker",
      record(nextCustody, { ...noInput, op: "handback", lease: leaseInput,
        returnKind: disposition, wake: wakeInput }, preceding(old),
        if (matches) wakeResult(wakeInput) else "stale", if (matches) "handback" else "none"),
    }
  }

  action collectDecision(leaseInput: Lease, scheduling: str, usePhysicalSlot: bool): bool = {
    val old = s
    val matches = if (usePhysicalSlot)
      leaseInput.incarnation == old.loan.incarnation and leaseInput.slotIndex == old.loan.slotIndex
      else leaseInput == old.loan
    val collected = old.owner == "returned" and matches
    val invalidated = old.logoutPhase != "none" and old.logoutSubject == old.subject
    val disposition =
      if (old.phase == "stopping" or old.cancelled or invalidated) "cancelled" else old.returnKind
    val continuing = Set("body", "writable").contains(disposition)
    val nextCustody = if (collected) {
      ...old, owner: "reactor", loan: noLease, retired: old.loan, credits: old.credits - 1,
      route: if (continuing) old.route else "na",
      subject: if (continuing) old.subject else "na",
      pollKind: disposition, returnKind: "na",
      returnNotice: false, cancelled: false,
    } else old
    all {
      old.owner == "returned" or (old.owner == "reactor" and old.retired != noLease),
      scheduling == "poll" or old.returnNotice,
      record(nextCustody, { ...noInput, op: "collect", lease: leaseInput, schedule: scheduling },
        preceding(old), if (collected) disposition else "stale", if (collected) "collect" else "none"),
    }
  }

  action collect(leaseInput: Lease, scheduling: str): bool = collectDecision(leaseInput, scheduling, false)

  action cancelLoan(leaseInput: Lease): bool = {
    val old = s
    val matches = leaseInput == old.loan
    val nextCustody = if (matches) old.with("cancelled", true) else old
    all {
      old.phase == "live", old.credits != 0,
      record(nextCustody, { ...noInput, op: "cancel", lease: leaseInput }, preceding(old),
        if (matches) "cancelled" else "stale", if (matches) "cancel" else "none"),
    }
  }

  action acceptLogout(subjectInput: str, lockInput: str): bool = {
    val old = s
    val accepted = lockInput == "acquired" and old.logoutPhase == "none"
    val nextCustody = if (accepted) { ...old, logoutPhase: "pending", logoutSubject: subjectInput } else old
    all {
      old.phase == "live",
      record(nextCustody, { ...noInput, op: "acceptLogout", subject: subjectInput, lockKind: lockInput },
        preceding(old), if (accepted) "logoutAccepted" else if (lockInput == "busy") "busy" else "alreadyAccepted",
        if (accepted) "queueLogout" else "none"),
    }
  }

  action applyLogout: bool = {
    val old = s
    all {
      old.logoutPhase == "pending",
      record(old.with("logoutPhase", "applied"),
        { ...noInput, op: "applyLogout" }, preceding(old), "logoutApplied", "retireSubject"),
    }
  }

  action health: bool = {
    val old = s
    all {
      old.phase == "live",
      record(old, { ...noInput, op: "health" }, preceding(old), "publicHealth", "healthBytes"),
    }
  }

  action stopWorker(cause: str, wakeInput: str, lockInput: str): bool = {
    val old = s
    val nextCustody = { ...old, phase: "stopping", cancelled: old.credits != 0 }
    all {
      old.phase == "live",
      record(nextCustody, { ...noInput, op: "stop", stopCause: cause, wake: wakeInput, lockKind: lockInput },
        preceding(old), wakeResult(wakeInput), "stop"),
    }
  }

  // A timeout is a reactor close cut. The checked probe can refuse while the
  // primitive is disabled. A mutant changes only the custody check.
  action closeDecision(operation: str, timeInput: str, allowBorrowed: bool, checkedProbe: bool): bool = {
    val old = s
    val owns = old.owner == "reactor" or allowBorrowed
    val due = operation == "closeSocket" or Set("equal", "after").contains(timeInput)
    val closed = owns and due
    val nextCustody = if (closed) {
      ...old, owner: "vacant", socketOpen: false, pollKind: "na", route: "na", subject: "na",
    } else old
    all {
      old.socketOpen, Set("live", "joined").contains(old.phase),
      closed or checkedProbe,
      record(nextCustody, { ...noInput, op: operation, clockKind: timeInput }, preceding(old),
        if (closed) "closed" else if (not(owns)) "borrowed" else "notExpired",
        if (closed) "closeSocket" else "none"),
    }
  }

  action closeSocket: bool = closeDecision("closeSocket", "na", false, false)
  action checkClose: bool = closeDecision("closeSocket", "na", false, true)
  action expireSocket(timeInput: str): bool = closeDecision("expireSocket", timeInput, false, true)

  action drain: bool = {
    val old = s
    all {
      old.phase == "stopping", old.credits == 0, old.logoutPhase != "pending",
      record(old.with("phase", "drained"), { ...noInput, op: "drain" },
        preceding(old), "drained", "drainCleanup"),
    }
  }

  action joinWorker: bool = {
    val old = s
    all {
      old.phase == "drained",
      record(old.with("phase", "joined"), { ...noInput, op: "join" },
        preceding(old), "joined", "join"),
    }
  }

  action releaseDecision(allowUnjoined: bool, checkedProbe: bool): bool = {
    val old = s
    val ready = Set("joined", "neverStarted").contains(old.phase) or allowUnjoined
    val released = ready and not(old.socketOpen) and old.credits == 0
    val nextCustody = if (released) old.with("phase", "done") else old
    all {
      Set("stopping", "drained", "joined", "neverStarted").contains(old.phase),
      released or checkedProbe,
      record(nextCustody, { ...noInput, op: "release" }, preceding(old),
        if (released) "released" else "held", if (released) "release" else "none"),
    }
  }

  action releaseOwner: bool = releaseDecision(false, false)
  action checkRelease: bool = releaseDecision(false, true)

  action terminal: bool = {
    val old = s
    all {
      old.phase == "done",
      record(old, { ...noInput, op: "terminal" }, preceding(old), "done", "none"),
    }
  }

  // One differing field at a time, plus absence and a real delayed handback.
  pure def leaseObservations(lease: Lease): Set[Lease] =
    if (lease == noLease) Set(noLease) else leaseCases.map(changedField => observedLease(lease, changedField))

  action step = {
    val old = s
    val exactNext = nextLease(old)
    val selectedRoute = if (old.route == "na") "status" else old.route
    val selectedSubject = if (old.subject == "na") "U" else old.subject
    any {
      nondet inc = Set(1, 2).oneOf()
      nondet startupInput = startupInputs.oneOf()
      start(inc, startupInput),
      openSocket,
      nondet routeInput = routes.oneOf()
      nondet subjectInput = subjects.oneOf()
      nondet wakeInput = wakeInputs.oneOf()
      submit(exactNext, routeInput, subjectInput, old.pollKind, "room", wakeInput),
      submit(exactNext, selectedRoute, selectedSubject, old.pollKind, "full", "na"),
      nondet seen = leaseObservations(exactNext).oneOf()
      submit(seen, selectedRoute, selectedSubject, old.pollKind, "room", "sent"),
      submit(exactNext, "status", "U", "head", "room", "sent"),
      submit(exactNext, old.route, old.subject, "na", "room", "sent"),
      nondet seen = leaseObservations(old.loan).oneOf()
      nondet scheduling = schedules.oneOf()
      take(seen, scheduling),
      nondet seen = leaseObservations(old.loan).oneOf()
      accessSocket(seen),
      nondet seen = leaseObservations(old.loan).oneOf()
      sendAttempt(seen, "acquired", "before"),
      nondet timeInput = clocks.oneOf()
      sendAttempt(old.loan, "acquired", timeInput),
      sendAttempt(old.loan, "busy", "before"),
      nondet disposition = returnKinds.oneOf()
      nondet wakeInput = wakeInputs.oneOf()
      handback(old.loan, disposition, wakeInput),
      nondet changedField = mismatches.oneOf()
      handback(observedLease(old.loan, changedField), "complete", "na"),
      nondet seen = leaseObservations(old.loan).union(Set(old.retired)).oneOf()
      nondet scheduling = schedules.oneOf()
      collect(seen, scheduling),
      nondet seen = leaseObservations(old.loan).oneOf()
      cancelLoan(seen),
      nondet subjectInput = subjects.oneOf()
      nondet lockInput = Set("acquired", "busy").oneOf()
      acceptLogout(subjectInput, lockInput),
      applyLogout,
      health,
      nondet cause = Set("requested", "fatalListener").oneOf()
      nondet wakeInput = wakeInputs.oneOf()
      stopWorker(cause, wakeInput, "na"),
      nondet lockInput = Set("acquired", "busy").oneOf()
      nondet wakeInput = wakeInputs.oneOf()
      stopWorker("ownerLoss", wakeInput, lockInput),
      closeSocket, checkClose,
      nondet timeInput = clocks.oneOf()
      expireSocket(timeInput),
      drain, joinWorker, releaseOwner, checkRelease, terminal,
    }
  }

  // These assertions use the pre-cut lease, credit, owner and logout marker.
  // They do not depend on an action's computed permission or mutant selector.
  val afterReturnSafe = Set("workerAccess", "protectedAttempt").contains(effect) implies and {
    prior.owner == "worker", prior.socketOpen, inp.lease == prior.lease,
    prior.phase == "live", not(prior.cancelled),
  }
  val staleGenerationSafe = effect == "collect" implies and {
    prior.owner == "returned", inp.lease == prior.lease,
    inp.lease.generation == s.generation, s.credits + 1 == prior.credits,
    s.owner == "reactor", s.retired == inp.lease,
  }
  val doubleLoanSafe = and {
    s.credits >= 0, s.credits <= 1,
    effect == "loan" implies and {
      prior.owner == "reactor", prior.credits == 0, prior.socketOpen,
      s.credits == 1, s.owner == "queued", s.loan == inp.lease,
    },
  }
  val prematureCloseSafe = effect == "closeSocket" implies and {
    prior.owner == "reactor", prior.credits == 0,
    Set("live", "joined").contains(prior.phase), not(s.socketOpen),
    inp.op == "expireSocket" implies Set("equal", "after").contains(inp.clockKind),
  }
  val earlyFreeSafe = effect == "release" implies and {
    Set("joined", "neverStarted").contains(prior.phase),
    not(prior.socketOpen), prior.credits == 0, s.phase == "done",
  }
  val skipLogoutSafe = effect == "protectedAttempt" implies and {
    prior.logoutPhase == "none" or prior.logoutSubject != prior.subject,
    inp.lockKind == "acquired", inp.clockKind == "before",
  }

  val safe = and {
    afterReturnSafe, staleGenerationSafe, doubleLoanSafe,
    prematureCloseSafe, earlyFreeSafe, skipLogoutSafe,
    Set("vacant", "reactor", "queued", "worker", "returned").contains(s.owner),
    s.socketOpen == (s.owner != "vacant"),
    Set("queued", "worker", "returned").contains(s.owner) == (s.credits == 1),
    (s.credits == 0) == (s.loan == noLease),
    s.credits == 1 implies and {
      s.socketOpen, s.loan == slotLease(s, s.highTicket),
      routes.contains(s.route), subjects.contains(s.subject),
    },
    s.workNotice implies s.owner == "queued",
    s.returnNotice implies s.owner == "returned",
    s.generation >= 0 and s.generation <= lastGeneration,
    s.highTicket >= 0 and s.highTicket <= lastTicket,
    s.retired != noLease implies and {
      s.retired.incarnation == s.incarnation, s.retired.slotIndex == 1,
      s.retired.generation <= s.generation, s.retired.ticket <= s.highTicket,
      s.credits == 1 implies s.retired.ticket < s.loan.ticket,
    },
    Set("drained", "joined", "neverStarted", "done").contains(s.phase) implies and {
      s.credits == 0, s.logoutPhase != "pending",
    },
    s.phase == "done" implies not(s.socketOpen),
    effect == "announce" implies and { prior.phase == "cold", inp.startup == "ready", s.phase == "live" },
    effect == "take" implies and { prior.owner == "queued", inp.lease == prior.lease, s.owner == "worker" },
    effect == "handback" implies and {
      prior.owner == "worker", inp.lease == prior.lease, s.owner == "returned",
      s.credits == prior.credits,
    },
    (effect == "collect" and prior.logoutPhase != "none" and prior.logoutSubject == prior.subject)
      implies s.pollKind == "cancelled",
    effect == "workerAccess" implies prior.logoutPhase == "none" or prior.logoutSubject != prior.subject,
    effect == "join" implies and { prior.phase == "drained", prior.credits == 0 },
    inp.op == "terminal" implies effect == "none",
  }

  pure val first: Lease = { incarnation: 1, slotIndex: 1, generation: 1, ticket: 1 }
  pure val continued: Lease = { ...first, ticket: 2 }
  pure val reused: Lease = { ...continued, generation: 2 }
  pure val third: Lease = { ...first, ticket: 3 }
  pure val fourth: Lease = { ...first, ticket: 4 }

  action readyWorker: bool = start(1, "ready")
  action firstSubmit: bool = submit(first, "status", "U", "head", "room", "sent")
  action firstTake: bool = take(first, "signal")
  action firstReturn: bool = handback(first, "complete", "sent")
  action firstCollect: bool = collect(first, "signal")
  action requestedStop: bool = stopWorker("requested", "sent", "na")
  action firstSend: bool = sendAttempt(first, "acquired", "before")
  action sameLogout: bool = acceptLogout("U", "acquired")
  action secondSubmit: bool = submit(continued, "status", "U", "head", "room", "sent")

  run opened = init.then(readyWorker).expect(safe and effect == "announce")
    .then(openSocket).expect(safe and s.owner == "reactor" and s.generation == 1)
  run queued = opened.then(firstSubmit)
    .expect(safe and s.owner == "queued" and s.credits == 1 and s.loan == first)
  run borrowed = queued.then(firstTake)
    .expect(safe and s.owner == "worker" and s.credits == 1 and not(s.workNotice))
  run returned = borrowed.then(firstReturn)
    .expect(safe and s.owner == "returned" and s.credits == 1 and s.returnNotice)
  run drained = init.then(readyWorker).then(requestedStop).then(drain)
    .expect(safe and s.phase == "drained" and s.credits == 0)

  run reusedReturned = returned.then(firstCollect)
    .expect(safe and s.credits == 0 and s.retired == first)
    .then(closeSocket).expect(safe and s.owner == "vacant")
    .then(openSocket).expect(safe and s.generation == 2 and s.owner == "reactor")
    .then(submit(reused, "status", "U", "head", "room", "sent"))
    .then(take(reused, "signal"))
    .then(handback(reused, "complete", "sent"))
    .expect(safe and s.owner == "returned" and s.loan == reused and s.retired == first)

  run logoutPending = borrowed.then(sameLogout)
    .expect(safe and effect == "queueLogout" and s.logoutPhase == "pending" and s.logoutSubject == "U")

  run startFailure_run = init.then(start(1, "serviceFailure"))
    .expect(safe and result == "startupFailed" and effect == "none" and s.phase == "stopping")
    .then(drain).expect(safe and effect == "drainCleanup")
    .then(joinWorker).expect(safe and effect == "join")
    .then(releaseOwner).expect(safe and effect == "release")

  run parkReturn_run = borrowed.then(accessSocket(first))
    .expect(safe and effect == "workerAccess")
    .then(expireSocket("equal")).expect(safe and result == "borrowed" and s.socketOpen)
    .then(openSocket).expect(safe and result == "occupied" and s.generation == 1)
    .then(firstReturn).expect(safe and s.owner == "returned" and s.credits == 1)
    .then(firstCollect).expect(safe and s.owner == "reactor" and s.credits == 0)
    .then(closeSocket).expect(safe and effect == "closeSocket" and not(s.socketOpen))

  run bodyReturn_run = borrowed.then(handback(first, "body", "sent"))
    .expect(safe and s.returnKind == "body" and s.owner == "returned")
    .then(firstCollect).expect(safe and result == "body" and s.pollKind == "body")
    .then(submit(continued, "status", "U", "head", "room", "sent"))
    .expect(safe and result == "notReady" and s.credits == 0)
    .then(submit(continued, "status", "U", "body", "room", "sent"))
    .expect(safe and s.loan == continued and s.owner == "queued")
    .then(take(continued, "signal")).expect(safe and s.owner == "worker")

  run writableReturn_run = borrowed.then(firstSend).expect(safe and effect == "protectedAttempt")
    .then(handback(first, "writable", "saturated"))
    .expect(safe and result == "wakeCoalesced" and s.returnNotice)
    .then(firstCollect).expect(safe and result == "writable" and s.pollKind == "writable")
    .then(submit(continued, "status", "U", "writable", "room", "sent"))
    .expect(safe and s.loan == continued and s.credits == 1)
    .then(take(continued, "signal")).then(sendAttempt(continued, "acquired", "before"))
    .expect(safe and effect == "protectedAttempt")
    .then(handback(continued, "writable", "sent")).then(collect(continued, "signal"))
    .then(submit(third, "status", "U", "writable", "room", "sent")).then(take(third, "signal"))
    .then(handback(third, "writable", "sent")).then(collect(third, "signal"))
    .then(submit(fourth, "status", "U", "writable", "room", "sent")).then(take(fourth, "signal"))
    .then(handback(fourth, "writable", "sent")).then(collect(fourth, "signal"))
    .expect(safe and s.highTicket == 4 and s.retired == fourth and s.credits == 0)
    .then(submit(noLease, "status", "U", "writable", "room", "sent"))
    .expect(safe and result == "ticketExhausted" and s.highTicket == 4 and s.credits == 0)

  run queueFull_run = opened.then(submit(first, "status", "U", "head", "full", "na"))
    .expect(safe and result == "queueFull" and s.owner == "reactor" and s.credits == 0 and s.highTicket == 0)
    .then(firstSubmit).expect(safe and effect == "loan" and s.loan == first)

  run lateReturn_run = borrowed.then(accessSocket(observedLease(first, "generation")))
    .expect(safe and result == "stale" and effect == "none")
    .then(cancelLoan(first))
    .expect(safe and s.cancelled and s.credits == 1)
    .then(firstSend).expect(safe and result == "cancelled" and effect == "none")
    .then(firstReturn).expect(safe and s.returnKind == "cancelled")
    .then(firstCollect).expect(safe and s.credits == 0 and result == "cancelled")
    .then(collect(first, "poll")).expect(safe and result == "stale" and effect == "none")

  run reuseGeneration_run = reusedReturned.then(collect(first, "signal"))
    .expect(safe and result == "stale" and s.owner == "returned" and s.loan == reused)
    .then(collect(reused, "signal")).expect(safe and s.retired == reused and s.credits == 0)
    .then(expireSocket("equal")).expect(safe and effect == "closeSocket")
    .then(openSocket).expect(safe and result == "generationExhausted" and s.generation == 2 and not(s.socketOpen))

  run logoutPriority_run = borrowed.then(firstSend).expect(safe and effect == "protectedAttempt")
    .then(sameLogout).expect(safe and s.logoutPhase == "pending")
    .then(firstSend).expect(safe and result == "logoutFirst" and effect == "none")
    .then(applyLogout).expect(safe and effect == "retireSubject")
    .then(firstSend).expect(safe and result == "retired" and effect == "none")
    .then(handback(first, "writable", "sent")).then(firstCollect)
    .expect(safe and result == "cancelled" and s.credits == 0)

  run healthBusy_run = borrowed.then(sendAttempt(first, "busy", "before"))
    .expect(safe and result == "busy" and effect == "none" and s.owner == "worker")
    .then(health).expect(safe and result == "publicHealth" and effect == "healthBytes" and s.loan == first)
    .then(acceptLogout("V", "acquired")).expect(safe and s.logoutPhase == "pending")
    .then(firstSend).expect(safe and effect == "protectedAttempt")

  run stopQueued_run = queued.then(requestedStop)
    .expect(safe and s.phase == "stopping" and s.cancelled and s.credits == 1)
    .then(firstTake).then(firstSend)
    .expect(safe and result == "cancelled" and effect == "none")
    .then(firstReturn).then(firstCollect)
    .expect(safe and result == "cancelled" and s.credits == 0 and s.socketOpen)
    .then(drain).then(joinWorker).expect(safe and s.phase == "joined")
    .then(closeSocket).then(releaseOwner).expect(safe and s.phase == "done")

  run fatalDrain_run = borrowed.then(sameLogout)
    .then(stopWorker("fatalListener", "sent", "na"))
    .expect(safe and s.phase == "stopping" and s.owner == "worker" and s.logoutPhase == "pending")
    .then(applyLogout).expect(safe and effect == "retireSubject")
    .then(firstReturn).then(firstCollect).expect(safe and s.credits == 0 and s.socketOpen)
    .then(drain).then(joinWorker).then(closeSocket).then(releaseOwner)
    .expect(safe and s.phase == "done")

  run wakeFailure_run = opened.then(submit(first, "status", "U", "head", "room", "hardFailure"))
    .expect(safe and result == "wakeFailed" and s.phase == "stopping" and s.credits == 1 and not(s.workNotice))
    .then(take(first, "poll")).expect(safe and s.owner == "worker")
    .then(handback(first, "complete", "hardFailure"))
    .expect(safe and result == "wakeFailed" and s.owner == "returned" and not(s.returnNotice))
    .then(collect(first, "poll")).expect(safe and result == "cancelled" and s.credits == 0)
    .then(drain).then(joinWorker).then(closeSocket).then(releaseOwner)
    .expect(safe and s.phase == "done")

  run closeBorrowed_disabled = queued.then(closeSocket.fail())
  run freeBeforeJoin_disabled = drained.then(releaseOwner.fail())

  run controlafterReturn_run = returned.then(accessSocket(first))
    .expect(safe and result == "notWorker" and effect == "none" and s.owner == "returned")
  run controlstaleGeneration_run = reusedReturned.then(collect(first, "signal"))
    .expect(safe and result == "stale" and effect == "none" and s.loan == reused)
  run controldoubleLoan_run = borrowed.then(secondSubmit)
    .expect(safe and result == "occupied" and effect == "none" and s.credits == 1)
  run controlprematureClose_run = queued.then(checkClose)
    .expect(safe and result == "borrowed" and effect == "none" and s.socketOpen)
  run controlearlyFree_run = drained.then(checkRelease)
    .expect(safe and result == "held" and effect == "none" and s.phase == "drained")
  run controlskipLogout_run = logoutPending.then(firstSend)
    .expect(safe and result == "logoutFirst" and effect == "none" and s.logoutPhase == "pending")

  action accessAfterReturn: bool = attemptDecision(first, "access", "na", "na", true, false)
  action collectBySlot: bool = collectDecision(first, "signal", true)
  action submitDuplicate: bool = submitDecision(continued, "status", "U", "head", "room", "sent", true)
  action closeParked: bool = closeDecision("closeSocket", "na", true, true)
  action releaseUnjoined: bool = releaseDecision(true, true)
  action sendAheadOfLogout: bool = attemptDecision(first, "sendAttempt", "acquired", "before", false, true)

  run afterReturn_counterexample_run = returned.then(accessAfterReturn)
    .expect(effect == "workerAccess" and not(afterReturnSafe))
  run staleGeneration_counterexample_run = reusedReturned.then(collectBySlot)
    .expect(effect == "collect" and not(staleGenerationSafe))
  run doubleLoan_counterexample_run = borrowed.then(submitDuplicate)
    .expect(effect == "loan" and s.credits == 2 and not(doubleLoanSafe))
  run prematureClose_counterexample_run = queued.then(closeParked)
    .expect(effect == "closeSocket" and not(s.socketOpen) and not(prematureCloseSafe))
  run earlyFree_counterexample_run = drained.then(releaseUnjoined)
    .expect(effect == "release" and not(earlyFreeSafe))
  run skipLogout_counterexample_run = logoutPending.then(sendAheadOfLogout)
    .expect(effect == "protectedAttempt" and not(skipLogoutSafe))

  action loanPrefix: bool =
    if (s.phase == "cold") readyWorker
    else if (s.owner == "vacant") openSocket
    else if (s.owner == "reactor") firstSubmit
    else firstTake

  action afterReturnStep: bool =
    if (s.owner == "returned") accessAfterReturn
    else if (s.owner == "worker") firstReturn
    else loanPrefix

  action staleGenerationStep: bool =
    if (s.generation == 2) {
      if (s.owner == "reactor") submit(reused, "status", "U", "head", "room", "sent")
      else if (s.owner == "queued") take(reused, "signal")
      else if (s.owner == "worker") handback(reused, "complete", "sent")
      else collectBySlot
    } else if (s.retired == first) {
      if (s.owner == "reactor") closeSocket else openSocket
    } else if (s.owner == "returned") firstCollect
    else if (s.owner == "worker") firstReturn
    else loanPrefix

  action doubleLoanStep: bool = if (s.owner == "worker") submitDuplicate else loanPrefix
  action prematureCloseStep: bool = if (s.owner == "queued") closeParked else loanPrefix
  action earlyFreeStep: bool =
    if (s.phase == "cold") readyWorker
    else if (s.phase == "live") requestedStop
    else if (s.phase == "stopping") drain
    else releaseUnjoined

  action skipLogoutStep: bool =
    if (s.logoutPhase == "pending") sendAheadOfLogout
    else if (s.owner == "worker") sameLogout
    else loanPrefix
}
