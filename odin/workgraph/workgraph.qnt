// Quint model of one `noko work serve` attempt (docs/migration/noko-graphql-work.md).
//
// It extends the one-read session wrapper of odin/runtimesession with the
// work-specific facts. The authorize action needs the exact principal, query
// kind and root. The dispatch action also needs a valid launch scope. The read
// action is the one list read of the granted request and records the prefix of
// the full row count. Every action records its name and inputs in the post
// state and sets `accepted`. A refused action leaves every protected variable
// unchanged.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/workgraph/replay applies each step to the
// production workgraph predicates and the rs_* transitions and compares every
// observable.
module workgraph {
  var op: str
  var inOk: bool
  var inQ: bool
  var inR: bool
  var inTotal: int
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
  var reads: int
  var total: int
  var shown: int
  var truncated: bool

  def minSix(n: int): int = if (n < 6) n else 6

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

  // The inputs and the read results of one step.
  action extras(q: bool, r: bool, tin: int, rd: int, tot: int, sh: int, tr: bool): bool = all {
    inQ' = q,
    inR' = r,
    inTotal' = tin,
    reads' = rd,
    total' = tot,
    shown' = sh,
    truncated' = tr,
  }

  action keep(q: bool, r: bool, tin: int): bool = extras(q, r, tin, reads, total, shown, truncated)

  action rej(o: str, ok: bool, q: bool, r: bool, tin: int): bool = all {
    commit(o, ok, false, phase, used, serviceOwned, listenerOwned, borrow,
           authenticated, admitted, stop, releaseEvents, dispatches, readState),
    keep(q, r, tin),
  }

  action init: bool = all {
    commit("init", false, true, "New", 0, false, false, false, false, false, false, 0, 0, "Idle"),
    extras(false, false, 0, 0, 0, 0, false),
  }

  action prepare(ok: bool): bool =
    if (phase == "New") all {
      commit("prepare", ok, true, if (ok) "Prepared" else "Draining", used,
             ok, listenerOwned, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches, readState),
      keep(false, false, 0),
    } else rej("prepare", ok, false, false, 0)

  action bind(ok: bool): bool =
    if (phase == "Prepared") all {
      commit("bind", ok, true, if (ok) "Ready" else "Draining", used,
             serviceOwned, ok, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches, readState),
      keep(false, false, 0),
    } else rej("bind", ok, false, false, 0)

  action begin: bool =
    if (phase == "Ready" and not(stop) and serviceOwned and listenerOwned and used < 1) all {
      commit("begin", false, true, "Busy", used + 1, serviceOwned, listenerOwned, true,
             false, false, stop, releaseEvents, dispatches, "Idle"),
      keep(false, false, 0),
    } else rej("begin", false, false, false, 0)

  action identify(ok: bool): bool =
    if (phase == "Busy" and borrow and not(authenticated) and ok) all {
      commit("identify", ok, true, phase, used, serviceOwned, listenerOwned, borrow,
             true, admitted, stop, releaseEvents, dispatches, readState),
      keep(false, false, 0),
    } else rej("identify", ok, false, false, 0)

  // Admission needs the exact principal, the query kind and the work root.
  action authorize(p: bool, q: bool, r: bool): bool =
    if (phase == "Busy" and authenticated and not(admitted) and p and q and r) all {
      commit("authorize", p, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, true, stop, releaseEvents, dispatches, readState),
      keep(q, r, 0),
    } else rej("authorize", p, q, r, 0)

  // The single read grant. The launch scope must also be valid.
  action dispatch(scope: bool): bool =
    if (phase == "Busy" and borrow and authenticated and admitted and dispatches == 0 and readState == "Idle" and scope) all {
      commit("dispatch", scope, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches + 1, "Granted"),
      keep(false, false, 0),
    } else rej("dispatch", scope, false, false, 0)

  // The one list read of the granted request: the full count and its prefix.
  action read(n: int): bool =
    if (readState == "Granted" and borrow and reads == 0) all {
      commit("read", false, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches, readState),
      extras(false, false, n, reads + 1, n, minSix(n), n > 6),
    } else rej("read", false, false, false, n)

  action settle(ok: bool): bool =
    if (readState == "Granted" and borrow) all {
      commit("settle", ok, true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches,
             if (ok) "Succeeded" else "Unavailable"),
      keep(false, false, 0),
    } else rej("settle", ok, false, false, 0)

  action finish(ok: bool): bool =
    if (phase == "Busy" and borrow and readState != "Granted") all {
      commit("finish", ok, true,
             if (ok and not(stop) and used < 1) "Ready" else "Draining",
             used, serviceOwned, listenerOwned, false, false, false, stop,
             releaseEvents, dispatches, readState),
      keep(false, false, 0),
    } else rej("finish", ok, false, false, 0)

  action stopA: bool =
    if (not(stop) and phase != "Closed" and phase != "Dead") all {
      commit("stop", false, true, if (phase == "Busy") "Busy" else "Draining", used,
             serviceOwned, listenerOwned, borrow, authenticated, admitted, true,
             releaseEvents, dispatches, readState),
      keep(false, false, 0),
    } else rej("stop", false, false, false, 0)

  action release: bool =
    if (phase == "Draining" and not(borrow) and readState != "Granted")
      if (listenerOwned and stop) all {
        commit("release", false, true, phase, used, serviceOwned, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches, readState),
        keep(false, false, 0),
      } else if (not(listenerOwned) and serviceOwned and stop) all {
        commit("release", false, true, phase, used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches, readState),
        keep(false, false, 0),
      } else if (not(listenerOwned) and not(serviceOwned)) all {
        commit("release", false, true, "Closed", used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents, dispatches, readState),
        keep(false, false, 0),
      } else rej("release", false, false, false, 0)
    else rej("release", false, false, false, 0)

  action hardExit: bool =
    if (phase != "Closed" and phase != "Dead") all {
      commit("hardExit", false, true, "Dead", used, false, false, false, false, false, true,
             releaseEvents, dispatches, if (readState == "Granted") "Unavailable" else readState),
      keep(false, false, 0),
    } else rej("hardExit", false, false, false, 0)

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
  action stepDispatch: bool = {
    nondet ok = Set(true, false).oneOf()
    dispatch(ok)
  }
  action stepSettle: bool = {
    nondet ok = Set(true, false).oneOf()
    settle(ok)
  }
  action stepFinish: bool = {
    nondet ok = Set(true, false).oneOf()
    finish(ok)
  }
  action stepAuthorize: bool = {
    nondet p = Set(true, false).oneOf()
    nondet q = Set(true, false).oneOf()
    nondet r = Set(true, false).oneOf()
    authorize(p, q, r)
  }
  action stepRead: bool = {
    nondet n = Set(0, 1, 5, 6, 7, 100).oneOf()
    read(n)
  }

  action step: bool = any {
    stepPrepare,
    stepBind,
    begin,
    stepIdentify,
    stepAuthorize,
    stepDispatch,
    stepRead,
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
    dispatches >= 0 and dispatches <= 1,
    // zero reads before admission, at most one afterwards
    reads >= 0 and reads <= 1,
    reads == 1 implies dispatches == 1,
    (op == "dispatch" and accepted) implies (authenticated and admitted and borrow and dispatches == 1 and readState == "Granted"),
    (op == "read" and accepted) implies (readState == "Granted" and borrow and reads == 1),
    // the prefix bound
    reads == 0 implies (shown == 0 and total == 0 and not(truncated)),
    reads == 1 implies (shown <= 6 and shown <= total and (truncated == (total > 6)) and (total <= 6 implies shown == total)),
    readState != "Idle" implies dispatches == 1,
    readState == "Granted" implies (borrow and phase == "Busy"),
    (op == "release" and accepted) implies (not(borrow) and readState != "Granted"),
    phase == "Busy" implies (serviceOwned and listenerOwned and borrow),
    borrow implies phase == "Busy",
    listenerOwned implies serviceOwned,
    admitted implies authenticated,
    authenticated implies borrow,
    (op == "authorize" and accepted) implies (inOk and inQ and inR and admitted),
    (phase == "Draining" or phase == "Closed") implies not(borrow),
    phase == "Closed" implies (not(serviceOwned) and not(listenerOwned) and readState != "Granted"),
    phase == "Dead" implies (not(serviceOwned) and not(listenerOwned) and stop and readState != "Granted"),
    releaseEvents >= 0 and releaseEvents <= 2,
    phase == "New" implies (not(serviceOwned) and not(listenerOwned) and used == 0 and not(stop) and readState == "Idle" and reads == 0),
    op == "init" implies (phase == "New" and accepted),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses. Each denied guard, success, unavailable, repeat
  // dispatch, disconnect, timeout, release refused while borrowed, orderly
  // close and hard exit.
  // ---------------------------------------------------------------------

  run success_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(authorize(true, true, true)).then(dispatch(true))
    .then(read(7)).expect(reads == 1 and shown == 6 and total == 7 and truncated and safe)
    .then(settle(true)).then(finish(true))
    .expect(phase == "Draining" and used == 1 and readState == "Succeeded" and safe)
    .then(stopA).then(release).then(release).then(release)
    .expect(phase == "Closed" and releaseEvents == 2 and not(serviceOwned) and not(listenerOwned) and safe)

  run exact_six_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true)).then(read(6))
    .expect(shown == 6 and total == 6 and not(truncated) and safe)

  run empty_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true)).then(read(0))
    .expect(shown == 0 and total == 0 and not(truncated) and safe)

  run foreign_principal_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(false, true, true)).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0 and dispatches == 0)
    .then(read(3)).expect(not(accepted) and reads == 0)

  run wrong_root_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, false)).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0)

  run mutation_kind_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, false, true)).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0)

  run invalid_scope_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(false))
    .expect(not(accepted) and dispatches == 0 and reads == 0 and safe)

  run before_identity_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(authorize(true, true, true)).expect(not(accepted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0)

  run second_read_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true)).then(read(2))
    .then(read(2)).expect(not(accepted) and reads == 1)
    .then(dispatch(true)).expect(not(accepted) and dispatches == 1 and reads == 1 and safe)

  run unavailable_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(settle(false)).expect(readState == "Unavailable" and reads == 0 and safe)
    .then(read(1)).expect(not(accepted) and reads == 0)
    .then(finish(true)).expect(phase == "Draining" and safe)

  run disconnect_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(finish(false)).expect(not(accepted) and readState == "Granted" and phase == "Busy")
    .then(release).expect(not(accepted) and phase == "Busy")
    .then(settle(false)).then(finish(false))
    .expect(phase == "Draining" and readState == "Unavailable" and safe)

  run timeout_run = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(hardExit)
    .expect(phase == "Dead" and readState == "Unavailable" and releaseEvents == 0 and reads == 0 and safe)
    .then(read(1)).expect(not(accepted) and reads == 0)

  run hard_exit_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(hardExit).expect(phase == "Dead" and releaseEvents == 0 and reads == 0 and safe)
    .then(begin).expect(not(accepted))
}
