// Quint model of odin/runtimesession, the one-read wrapper over the flowapi
// run session (docs/migration/graphql-runtime.md, "Runtime session wrapper").
//
// It mirrors the wrapper, not bare flowapi: the capacity is fixed at one, the
// extra `readState` separates a granted read from a read that succeeded or was
// unavailable, and `dispatch` is accepted only with no prior dispatch and an
// Idle read. Every action records its name and input in the post-state and sets
// `accepted`; a refused action leaves every protected variable unchanged.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/runtimesession/replay applies each recorded step to
// the production rs_* procedures and compares every observable.
//
// The dispatch guard below is exactly the text that check.py mutates to
// `dispatches < 2` for the off-by-one control, which must break `safe`.
module runtimesession {
  var op: str
  var inOk: bool
  var accepted: bool
  var phase: str
  var used: int
  var serviceOwned: bool
  var listenerOwned: bool
  var borrow: bool
  var authenticated: bool
  var admitted: bool
  var stop: bool
  var releaseEvents: int
  var dispatches: int
  var readState: str

  action commit(o: str, ok: bool, acc: bool, ph: str, u: int,
                so: bool, lo: bool, bw: bool, au: bool, ad: bool, st: bool,
                ev: int, ds: int, rd: str): bool = all {
    op' = o,
    inOk' = ok,
    accepted' = acc,
    phase' = ph,
    used' = u,
    serviceOwned' = so,
    listenerOwned' = lo,
    borrow' = bw,
    authenticated' = au,
    admitted' = ad,
    stop' = st,
    releaseEvents' = ev,
    dispatches' = ds,
    readState' = rd,
  }

  // A refused action: only the record of the attempt changes.
  action rej(o: str, ok: bool): bool =
    commit(o, ok, false, phase, used, serviceOwned, listenerOwned, borrow,
           authenticated, admitted, stop, releaseEvents, dispatches, readState)

  action init: bool =
    commit("init", false, true, "New", 0, false, false, false, false, false, false, 0, 0, "Idle")

  action prepare(ok: bool): bool =
    if (phase == "New")
      commit("prepare", ok, true, if (ok) "Prepared" else "Draining", used,
             ok, listenerOwned, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches, readState)
    else rej("prepare", ok)

  action bind(ok: bool): bool =
    if (phase == "Prepared")
      commit("bind", ok, true, if (ok) "Ready" else "Draining", used,
             serviceOwned, ok, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches, readState)
    else rej("bind", ok)

  // Reserve the one attempt; a fresh request has granted no read.
  action begin: bool =
    if (phase == "Ready" and not(stop) and serviceOwned and listenerOwned and used < 1)
      commit("begin", false, true, "Busy", used + 1, serviceOwned, listenerOwned, true,
             false, false, stop, releaseEvents, dispatches, "Idle")
    else rej("begin", false)

  action identify(ok: bool): bool =
    if (phase == "Busy" and borrow and not(authenticated) and ok)
      commit("identify", ok, true, phase, used, serviceOwned, listenerOwned, borrow,
             true, admitted, stop, releaseEvents, dispatches, readState)
    else rej("identify", ok)

  action check(ok: bool): bool =
    if (phase == "Busy" and authenticated and not(admitted) and ok)
      commit("check", ok, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, true, stop, releaseEvents, dispatches, readState)
    else rej("check", ok)

  // The single read: no earlier dispatch, an Idle read, identity, admission and
  // a live borrow. The accepted action grants the read.
  action dispatch: bool =
    if (phase == "Busy" and borrow and authenticated and admitted and dispatches == 0 and readState == "Idle")
      commit("dispatch", false, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches + 1, "Granted")
    else rej("dispatch", false)

  // How the granted read ended. Success and unavailable are distinct.
  action settle(ok: bool): bool =
    if (readState == "Granted" and borrow)
      commit("settle", ok, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches,
             if (ok) "Succeeded" else "Unavailable")
    else rej("settle", ok)

  // The transport call returned. A granted read must be settled first.
  action finish(ok: bool): bool =
    if (phase == "Busy" and borrow and readState != "Granted")
      commit("finish", ok, true,
             if (ok and not(stop) and used < 1) "Ready" else "Draining",
             used, serviceOwned, listenerOwned, false, false, false, stop,
             releaseEvents, dispatches, readState)
    else rej("finish", ok)

  action stopA: bool =
    if (not(stop) and phase != "Closed" and phase != "Dead")
      commit("stop", false, true, if (phase == "Busy") "Busy" else "Draining", used,
             serviceOwned, listenerOwned, borrow, authenticated, admitted, true,
             releaseEvents, dispatches, readState)
    else rej("stop", false)

  // One orderly step: the listener, then the service, then Closed. Refused
  // while a transport call or a granted read is live.
  action release: bool =
    if (phase == "Draining" and not(borrow) and readState != "Granted")
      if (listenerOwned and stop)
        commit("release", false, true, phase, used, serviceOwned, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches, readState)
      else if (not(listenerOwned) and serviceOwned and stop)
        commit("release", false, true, phase, used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches, readState)
      else if (not(listenerOwned) and not(serviceOwned))
        commit("release", false, true, "Closed", used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents, dispatches, readState)
      else rej("release", false)
    else rej("release", false)

  // Abstract process death: terminal, no release event; a granted read settles
  // to Unavailable in the same step.
  action hardExit: bool =
    if (phase != "Closed" and phase != "Dead")
      commit("hardExit", false, true, "Dead", used, false, false, false, false, false, true,
             releaseEvents, dispatches, if (readState == "Granted") "Unavailable" else readState)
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
  action stepSettle: bool = {
    nondet ok = Set(true, false).oneOf()
    settle(ok)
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
    stepSettle,
    stepFinish,
    stopA,
    release,
    hardExit,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val safe = all {
    used >= 0 and used <= 1,
    // the one-read bound
    dispatches >= 0 and dispatches <= 1,
    readState != "Idle" implies dispatches == 1,
    readState == "Granted" implies (borrow and phase == "Busy"),
    (op == "dispatch" and accepted) implies (authenticated and admitted and borrow and dispatches == 1 and readState == "Granted"),
    (op == "settle" and accepted) implies readState != "Granted",
    // no orderly release while borrowed or granted
    (op == "release" and accepted) implies (not(borrow) and readState != "Granted"),
    phase == "Busy" implies (serviceOwned and listenerOwned and borrow),
    borrow implies phase == "Busy",
    listenerOwned implies serviceOwned,
    admitted implies authenticated,
    authenticated implies borrow,
    (op == "begin" and accepted) implies (not(stop) and phase == "Busy"),
    (phase == "Draining" or phase == "Closed") implies not(borrow),
    phase == "Closed" implies (not(serviceOwned) and not(listenerOwned) and readState != "Granted"),
    phase == "Dead" implies (not(serviceOwned) and not(listenerOwned) and stop and readState != "Granted"),
    (op == "hardExit" and accepted) implies phase == "Dead",
    releaseEvents >= 0 and releaseEvents <= 2,
    phase == "New" implies (not(serviceOwned) and not(listenerOwned) and used == 0 and not(stop) and readState == "Idle"),
    op == "init" implies (phase == "New" and accepted),
  }

  // ---------------------------------------------------------------------
  // Named traces: success, unavailable, denied before dispatch, second
  // dispatch refused, disconnect and timeout while Granted, stop while Busy,
  // release refused while borrowed, hard exit.
  // ---------------------------------------------------------------------

  run success_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .expect(readState == "Granted" and dispatches == 1 and safe)
    .then(settle(true)).expect(readState == "Succeeded" and safe)
    .then(finish(true)).expect(phase == "Draining" and used == 1 and readState == "Succeeded" and safe)
    .then(begin).expect(not(accepted) and used == 1)
    .then(stopA).then(release).then(release).then(release)
    .expect(phase == "Closed" and releaseEvents == 2 and not(serviceOwned) and not(listenerOwned) and safe)

  run unavailable_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .then(settle(false)).expect(readState == "Unavailable" and safe)
    .then(settle(true)).expect(not(accepted) and readState == "Unavailable")
    .then(finish(true)).expect(phase == "Draining" and readState == "Unavailable" and safe)

  run denied_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(dispatch).expect(not(accepted) and dispatches == 0 and readState == "Idle")
    .then(identify(false)).expect(not(accepted) and not(authenticated))
    .then(check(true)).expect(not(accepted) and not(admitted))
    .then(dispatch).expect(not(accepted) and dispatches == 0)
    .then(identify(true)).then(check(false)).expect(not(accepted) and not(admitted))
    .then(dispatch).expect(not(accepted) and dispatches == 0 and readState == "Idle")
    .then(finish(true)).expect(phase == "Draining" and dispatches == 0 and readState == "Idle" and safe)

  run second_dispatch_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .then(dispatch).expect(not(accepted) and dispatches == 1 and readState == "Granted")
    .then(settle(true)).then(dispatch).expect(not(accepted) and dispatches == 1 and readState == "Succeeded")
    .then(finish(true)).then(dispatch).expect(not(accepted) and dispatches == 1 and safe)

  run disconnect_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .then(finish(false)).expect(not(accepted) and readState == "Granted" and phase == "Busy")
    .then(settle(false)).then(finish(false))
    .expect(phase == "Draining" and readState == "Unavailable" and dispatches == 1 and safe)
    .then(dispatch).expect(not(accepted) and dispatches == 1)

  run timeout_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .then(hardExit)
    .expect(phase == "Dead" and readState == "Unavailable" and releaseEvents == 0 and not(borrow) and safe)
    .then(dispatch).expect(not(accepted) and dispatches == 1)
    .then(release).expect(not(accepted) and releaseEvents == 0)

  run stop_busy_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true)).then(dispatch)
    .then(stopA).expect(phase == "Busy" and stop and readState == "Granted")
    .then(release).expect(not(accepted) and phase == "Busy")
    .then(settle(true)).then(release).expect(not(accepted) and phase == "Busy")
    .then(finish(true)).expect(phase == "Draining" and used == 1)
    .then(begin).expect(not(accepted))
    .then(release).then(release).then(release).expect(phase == "Closed" and releaseEvents == 2 and safe)

  run stop_ready_run = init
    .then(prepare(true)).then(bind(true)).then(stopA).then(begin).expect(not(accepted))
    .then(release).expect(accepted and releaseEvents == 1)
    .then(release).then(release).expect(phase == "Closed" and releaseEvents == 2 and safe)

  run hard_exit_run = init
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(hardExit).expect(phase == "Dead" and releaseEvents == 0 and not(serviceOwned) and not(listenerOwned) and readState == "Idle" and safe)
    .then(begin).expect(not(accepted))
    .then(stopA).expect(not(accepted))
    .then(release).expect(not(accepted))
    .then(hardExit).expect(not(accepted) and phase == "Dead" and safe)

  run failed_mount_run = init
    .then(prepare(true)).then(bind(false))
    .expect(phase == "Draining" and serviceOwned and not(listenerOwned) and stop)
    .then(release).expect(not(serviceOwned) and releaseEvents == 1)
    .then(release).expect(phase == "Closed" and releaseEvents == 1 and safe)

  run failed_prepare_run = init
    .then(prepare(false)).expect(phase == "Draining" and not(serviceOwned))
    .then(release).expect(phase == "Closed" and releaseEvents == 0 and safe)
}
