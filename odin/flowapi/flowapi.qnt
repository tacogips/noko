// Quint model of the flowapi run session (design.md "Q, session").
//
// A finite pure transition system with no effect: phase, slot capacity and use,
// resource ownership, the request borrow and identity/admission flags, the stop
// latch, release events and the last decision. Every action records its name and
// its input in the post-state and sets `accepted`. A refused action leaves every
// protected variable unchanged. Capacities 1 and 2 are modeled.
//
// `safe` is written from the design text over the recorded state and does not
// call the transition definitions. The production replay in replay/main.odin
// applies each recorded operation to session.odin using inputs only and
// compares every observable at init and after every step.
//
// Out of model scope: the engine's per-root admission (observed with real
// resolver counts in the package tests), the byte-level transport, timers,
// signals and kernel teardown. A hard exit abstracts process death: it is
// terminal, clears ownership without an orderly release event and nothing
// reopens the run.
module flowapi {
  var op: str
  var inOk: bool
  var accepted: bool
  var phase: str
  var cap: int
  var used: int
  var serviceOwned: bool
  var listenerOwned: bool
  var borrow: bool
  var authenticated: bool
  var admitted: bool
  var stop: bool
  var releaseEvents: int
  var dispatches: int

  pure def canReserve(c: int, u: int): bool = c >= 1 and c <= 64 and u < c

  action commit(o: str, ok: bool, acc: bool, ph: str, c: int, u: int,
                so: bool, lo: bool, bw: bool, au: bool, ad: bool, st: bool,
                ev: int, ds: int): bool = all {
    op' = o,
    inOk' = ok,
    accepted' = acc,
    phase' = ph,
    cap' = c,
    used' = u,
    serviceOwned' = so,
    listenerOwned' = lo,
    borrow' = bw,
    authenticated' = au,
    admitted' = ad,
    stop' = st,
    releaseEvents' = ev,
    dispatches' = ds,
  }

  // A refused action: only the record of the attempt changes.
  action rej(o: str, ok: bool): bool =
    commit(o, ok, false, phase, cap, used, serviceOwned, listenerOwned, borrow,
           authenticated, admitted, stop, releaseEvents, dispatches)

  action initWith(c: int): bool =
    commit("init", false, true, "New", c, 0, false, false, false, false, false, false, 0, 0)

  action init: bool = {
    nondet c = 1.to(2).oneOf()
    initWith(c)
  }

  // New -> Prepared on a validated mount; failure latches stop and drains.
  action prepare(ok: bool): bool =
    if (phase == "New")
      commit("prepare", ok, true, if (ok) "Prepared" else "Draining", cap, used,
             ok, listenerOwned, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches)
    else rej("prepare", ok)

  // Prepared -> Ready on a listener; failure keeps only the service.
  action bind(ok: bool): bool =
    if (phase == "Prepared")
      commit("bind", ok, true, if (ok) "Ready" else "Draining", cap, used,
             serviceOwned, ok, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches)
    else rej("bind", ok)

  // Reserve a slot, charge once, clear request flags, enter Busy.
  action begin: bool =
    if (phase == "Ready" and not(stop) and serviceOwned and listenerOwned and canReserve(cap, used))
      commit("begin", false, true, "Busy", cap, used + 1, serviceOwned, listenerOwned, true,
             false, false, stop, releaseEvents, dispatches)
    else rej("begin", false)

  // Identity succeeds only inside Busy. A failure leaves the request unauthenticated.
  action identify(ok: bool): bool =
    if (phase == "Busy" and borrow and not(authenticated) and ok)
      commit("identify", ok, true, phase, cap, used, serviceOwned, listenerOwned, borrow,
             true, admitted, stop, releaseEvents, dispatches)
    else rej("identify", ok)

  // The aggregate all-root gate: identity first.
  action check(ok: bool): bool =
    if (phase == "Busy" and authenticated and not(admitted) and ok)
      commit("check", ok, true, phase, cap, used, serviceOwned, listenerOwned, borrow,
             authenticated, true, stop, releaseEvents, dispatches)
    else rej("check", ok)

  action dispatch: bool =
    if (phase == "Busy" and borrow and authenticated and admitted)
      commit("dispatch", false, true, phase, cap, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches + 1)
    else rej("dispatch", false)

  // The transport call returned. Resume only for a nonfatal result with spare
  // capacity and no pending stop; otherwise drain.
  action finish(ok: bool): bool =
    if (phase == "Busy" and borrow)
      commit("finish", ok, true,
             if (ok and not(stop) and canReserve(cap, used)) "Ready" else "Draining",
             cap, used, serviceOwned, listenerOwned, false, false, false, stop,
             releaseEvents, dispatches)
    else rej("finish", ok)

  // Stop latches even while Busy; a repeat has no second effect.
  action stopA: bool =
    if (not(stop) and phase != "Closed" and phase != "Dead")
      commit("stop", false, true, if (phase == "Busy") "Busy" else "Draining", cap, used,
             serviceOwned, listenerOwned, borrow, authenticated, admitted, true,
             releaseEvents, dispatches)
    else rej("stop", false)

  // One orderly step: the listener, then the service, then Closed.
  action release: bool =
    if (phase == "Draining" and not(borrow))
      if (listenerOwned and stop)
        commit("release", false, true, phase, cap, used, serviceOwned, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches)
      else if (not(listenerOwned) and serviceOwned and stop)
        commit("release", false, true, phase, cap, used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches)
      else if (not(listenerOwned) and not(serviceOwned))
        commit("release", false, true, "Closed", cap, used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents, dispatches)
      else rej("release", false)
    else rej("release", false)

  // Abstract process death: terminal, no orderly release event.
  action hardExit: bool =
    if (phase != "Closed" and phase != "Dead")
      commit("hardExit", false, true, "Dead", cap, used, false, false, false, false, false, true,
             releaseEvents, dispatches)
    else rej("hardExit", false)

  action stepPrepare: bool = {
    nondet ok = Set(true, false).oneOf()
    prepare(ok)
  }
  action stepBind: bool = {
    nondet ok = Set(true, false).oneOf()
    bind(ok)
  }
  action stepIdentify: bool = {
    nondet ok = Set(true, false).oneOf()
    identify(ok)
  }
  action stepCheck: bool = {
    nondet ok = Set(true, false).oneOf()
    check(ok)
  }
  action stepFinish: bool = {
    nondet ok = Set(true, false).oneOf()
    finish(ok)
  }

  action step: bool = any {
    stepPrepare,
    stepBind,
    begin,
    stepIdentify,
    stepCheck,
    dispatch,
    stepFinish,
    stopA,
    release,
    hardExit,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val safe = all {
    used >= 0 and used <= cap,
    cap >= 1 and cap <= 2,
    // busy implies both resources owned and a live borrow; a live borrow
    // exists only while busy
    phase == "Busy" implies (serviceOwned and listenerOwned and borrow),
    borrow implies phase == "Busy",
    // listener implies service
    listenerOwned implies serviceOwned,
    // dispatch implies current identity and admission
    (op == "dispatch" and accepted) implies (authenticated and admitted and borrow),
    admitted implies authenticated,
    authenticated implies borrow,
    // stop forbids begin
    (op == "begin" and accepted) implies (not(stop) and phase == "Busy"),
    // release implies no borrow
    (phase == "Draining" or phase == "Closed") implies not(borrow),
    (op == "release" and accepted) implies not(borrow),
    // Closed and Dead own nothing; Dead is a latched stop
    phase == "Closed" implies (not(serviceOwned) and not(listenerOwned)),
    phase == "Dead" implies (not(serviceOwned) and not(listenerOwned) and stop),
    (op == "hardExit" and accepted) implies phase == "Dead",
    // at most one release event per owned resource
    releaseEvents >= 0 and releaseEvents <= 2,
    // New owns nothing and has made no attempts
    phase == "New" implies (not(serviceOwned) and not(listenerOwned) and used == 0 and not(stop)),
    // init records itself
    op == "init" implies (phase == "New" and accepted),
  }

  // ---------------------------------------------------------------------
  // Named traces (design.md: exhaustion at cap one, stop while busy, failed
  // bind, denied then allowed, abort, expiry, double close)
  // ---------------------------------------------------------------------

  run success_run = initWith(1)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .then(finish(true)).expect(phase == "Draining" and used == 1 and dispatches == 1 and safe)
    .then(begin).expect(not(accepted) and used == 1)
    .then(stopA).then(release).then(release).then(release)
    .expect(phase == "Closed" and releaseEvents == 2 and not(serviceOwned) and not(listenerOwned) and safe)

  run resume_run = initWith(2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(finish(true)).expect(phase == "Ready" and used == 1)
    .then(begin).then(finish(true)).expect(phase == "Draining" and used == 2 and safe)

  run denied_run = initWith(2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(false)).expect(not(accepted) and not(authenticated))
    .then(check(true)).expect(not(accepted) and not(admitted))
    .then(dispatch).expect(not(accepted) and dispatches == 0)
    .then(identify(true)).then(check(false)).expect(not(accepted) and not(admitted))
    .then(dispatch).expect(not(accepted) and dispatches == 0)
    .then(check(true)).then(dispatch).expect(accepted and dispatches == 1 and safe)

  run stop_busy_run = initWith(2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(stopA).expect(phase == "Busy" and stop)
    .then(release).expect(not(accepted) and phase == "Busy")
    .then(finish(true)).expect(phase == "Draining" and used == 1)
    .then(begin).expect(not(accepted))
    .then(release).then(release).then(release).expect(phase == "Closed" and safe)

  run failed_bind_run = initWith(1)
    .then(prepare(true)).then(bind(false))
    .expect(phase == "Draining" and serviceOwned and not(listenerOwned) and stop)
    .then(release).expect(not(serviceOwned) and releaseEvents == 1)
    .then(release).expect(phase == "Closed" and releaseEvents == 1 and safe)

  run failed_prepare_run = initWith(1)
    .then(prepare(false)).expect(phase == "Draining" and not(serviceOwned))
    .then(release).expect(phase == "Closed" and releaseEvents == 0 and safe)

  run abort_run = initWith(2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(finish(false)).expect(phase == "Draining" and used == 1)
    .then(begin).expect(not(accepted))
    .then(stopA).then(release).then(release).then(release).expect(phase == "Closed" and safe)

  run double_close_run = initWith(1)
    .then(prepare(true)).then(bind(true)).then(stopA)
    .then(release).then(release).then(release).expect(phase == "Closed" and releaseEvents == 2)
    .then(release).expect(not(accepted) and releaseEvents == 2)
    .then(stopA).expect(not(accepted))
    .then(release).expect(not(accepted) and releaseEvents == 2 and safe)

  run expiry_run = initWith(2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(hardExit).expect(phase == "Dead" and releaseEvents == 0 and not(serviceOwned) and not(listenerOwned) and safe)
    .then(begin).expect(not(accepted))
    .then(stopA).expect(not(accepted))
    .then(release).expect(not(accepted))
    .then(hardExit).expect(not(accepted) and phase == "Dead" and safe)
}
