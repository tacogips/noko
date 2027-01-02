// Quint model of one `noko workflow serve --session-diff` attempt
// (docs/migration/noko-graphql-diff.md).
//
// It extends the one-read session wrapper of odin/runtimesession with the
// comparison facts. The ordered pair boundL and boundR is frozen by init. The
// authorize action needs the exact principal, query kind and root. The dispatch
// action also needs a valid launch scope. The read action is the one confirmed
// comparison of the granted request. It records whether the owner was successful
// and whether the ordered IDs and revisions match the bound pair, and whether the
// projection was complete. The settle action succeeds only for a confirmed and
// complete read. The publish action needs a successful settlement of exactly one
// read and happens once. Every action records its name and inputs in the post
// state and sets `accepted`. A refused action leaves every protected variable
// unchanged.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/diffgraph/replay applies each step to the
// production diffgraph predicates and the rs_* transitions and compares every
// observable.
module diffgraph {
  var op: str
  var inOk: bool
  var inQuery: bool
  var inRoot: bool
  var inComplete: bool
  var inOwnL: int
  var inOwnR: int
  var inRevL: int
  var inRevR: int
  var boundL: int
  var boundR: int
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
  var confirmed: bool
  var projected: bool
  var published: bool

  action commit(o: str, acc: bool, ph: str, u: int,
                so: bool, lo: bool, bw: bool, au: bool, ad: bool, st: bool,
                ev: int, ds: int, rd: str): bool = all {
    op' = o,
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

  // The inputs of one step.
  action ins(ok: bool, q: bool, r: bool, comp: bool, ol: int, orr: int, rl: int, rr: int): bool = all {
    inOk' = ok,
    inQuery' = q,
    inRoot' = r,
    inComplete' = comp,
    inOwnL' = ol,
    inOwnR' = orr,
    inRevL' = rl,
    inRevR' = rr,
  }

  action insOk(ok: bool): bool = ins(ok, false, false, false, 0, 0, 0, 0)

  action keepCtx: bool = all {
    boundL' = boundL,
    boundR' = boundR,
  }

  // The results of the read and the publication.
  action res(cf: bool, pj: bool, pb: bool, rds: int): bool = all {
    confirmed' = cf,
    projected' = pj,
    published' = pb,
    reads' = rds,
  }

  action keepRes: bool = res(confirmed, projected, published, reads)

  action rej(o: str, ok: bool, q: bool, r: bool, comp: bool, ol: int, orr: int, rl: int, rr: int): bool = all {
    commit(o, false, phase, used, serviceOwned, listenerOwned, borrow,
           authenticated, admitted, stop, releaseEvents, dispatches, readState),
    ins(ok, q, r, comp, ol, orr, rl, rr),
    keepCtx,
    keepRes,
  }

  action rejOk(o: str, ok: bool): bool = rej(o, ok, false, false, false, 0, 0, 0, 0)

  action initWith(l: int, r: int): bool = all {
    boundL' = l,
    boundR' = r,
    commit("init", true, "New", 0, false, false, false, false, false, false, 0, 0, "Idle"),
    ins(false, false, false, false, 0, 0, 0, 0),
    res(false, false, false, 0),
  }

  action init: bool = {
    nondet l = 1.to(3).oneOf()
    nondet r = 1.to(3).oneOf()
    initWith(l, r)
  }

  action prepare(ok: bool): bool =
    if (phase == "New") all {
      commit("prepare", true, if (ok) "Prepared" else "Draining", used,
             ok, listenerOwned, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches, readState),
      insOk(ok), keepCtx, keepRes,
    } else rejOk("prepare", ok)

  action bind(ok: bool): bool =
    if (phase == "Prepared") all {
      commit("bind", true, if (ok) "Ready" else "Draining", used,
             serviceOwned, ok, borrow, authenticated, admitted, if (ok) stop else true,
             releaseEvents, dispatches, readState),
      insOk(ok), keepCtx, keepRes,
    } else rejOk("bind", ok)

  action begin: bool =
    if (phase == "Ready" and not(stop) and serviceOwned and listenerOwned and used < 1) all {
      commit("begin", true, "Busy", used + 1, serviceOwned, listenerOwned, true,
             false, false, stop, releaseEvents, dispatches, "Idle"),
      insOk(false), keepCtx, keepRes,
    } else rejOk("begin", false)

  action identify(ok: bool): bool =
    if (phase == "Busy" and borrow and not(authenticated) and ok) all {
      commit("identify", true, phase, used, serviceOwned, listenerOwned, borrow,
             true, admitted, stop, releaseEvents, dispatches, readState),
      insOk(ok), keepCtx, keepRes,
    } else rejOk("identify", ok)

  // Admission needs the exact principal, the query kind and the comparison root.
  action authorize(p: bool, q: bool, r: bool): bool =
    if (phase == "Busy" and authenticated and not(admitted) and p and q and r) all {
      commit("authorize", true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, true, stop, releaseEvents, dispatches, readState),
      ins(p, q, r, false, 0, 0, 0, 0), keepCtx, keepRes,
    } else rej("authorize", p, q, r, false, 0, 0, 0, 0)

  // The single read grant. The launch scope must also be valid.
  action dispatch(scope: bool): bool =
    if (phase == "Busy" and borrow and authenticated and admitted and dispatches == 0 and readState == "Idle" and scope) all {
      commit("dispatch", true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches + 1, "Granted"),
      insOk(scope), keepCtx, keepRes,
    } else rejOk("dispatch", scope)

  // The one confirmed comparison of the granted request. The owner must be
  // successful and the ordered IDs must equal the bound pair with nonzero
  // revisions. The projection must also be complete.
  action readDiff(ok: bool, ol: int, orr: int, rl: int, rr: int, comp: bool): bool =
    if (readState == "Granted" and borrow and reads == 0) all {
      commit("read", true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches, readState),
      ins(ok, false, false, comp, ol, orr, rl, rr),
      keepCtx,
      res(ok and ol == boundL and orr == boundR and boundL > 0 and boundR > 0 and rl > 0 and rr > 0,
          comp, published, reads + 1),
    } else rej("read", ok, false, false, comp, ol, orr, rl, rr)

  // Settlement is a success only for a confirmed and complete read.
  action settle: bool =
    if (readState == "Granted" and borrow) all {
      commit("settle", true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches,
             if (confirmed and projected) "Succeeded" else "Unavailable"),
      insOk(false), keepCtx, keepRes,
    } else rejOk("settle", false)

  // The one publication, after a successful settlement.
  action publish: bool =
    if (readState == "Succeeded" and borrow and confirmed and projected and reads == 1 and not(published)) all {
      commit("publish", true, phase, used, serviceOwned, listenerOwned, borrow,
             authenticated, admitted, stop, releaseEvents, dispatches, readState),
      insOk(false), keepCtx,
      res(confirmed, projected, true, reads),
    } else rejOk("publish", false)

  action finish(ok: bool): bool =
    if (phase == "Busy" and borrow and readState != "Granted") all {
      commit("finish", true,
             if (ok and not(stop) and used < 1) "Ready" else "Draining",
             used, serviceOwned, listenerOwned, false, false, false, stop,
             releaseEvents, dispatches, readState),
      insOk(ok), keepCtx, keepRes,
    } else rejOk("finish", ok)

  action stopA: bool =
    if (not(stop) and phase != "Closed" and phase != "Dead") all {
      commit("stop", true, if (phase == "Busy") "Busy" else "Draining", used,
             serviceOwned, listenerOwned, borrow, authenticated, admitted, true,
             releaseEvents, dispatches, readState),
      insOk(false), keepCtx, keepRes,
    } else rejOk("stop", false)

  action release: bool =
    if (phase == "Draining" and not(borrow) and readState != "Granted")
      if (listenerOwned and stop) all {
        commit("release", true, phase, used, serviceOwned, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches, readState),
        insOk(false), keepCtx, keepRes,
      } else if (not(listenerOwned) and serviceOwned and stop) all {
        commit("release", true, phase, used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents + 1, dispatches, readState),
        insOk(false), keepCtx, keepRes,
      } else if (not(listenerOwned) and not(serviceOwned)) all {
        commit("release", true, "Closed", used, false, false, borrow,
               authenticated, admitted, stop, releaseEvents, dispatches, readState),
        insOk(false), keepCtx, keepRes,
      } else rejOk("release", false)
    else rejOk("release", false)

  action hardExit: bool =
    if (phase != "Closed" and phase != "Dead") all {
      commit("hardExit", true, "Dead", used, false, false, false, false, false, true,
             releaseEvents, dispatches, if (readState == "Granted") "Unavailable" else readState),
      insOk(false), keepCtx, keepRes,
    } else rejOk("hardExit", false)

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
    nondet ok = Set(true, false).oneOf()
    nondet ol = 1.to(3).oneOf()
    nondet orr = 1.to(3).oneOf()
    nondet rl = 0.to(2).oneOf()
    nondet rr = 0.to(2).oneOf()
    nondet comp = Set(true, false).oneOf()
    readDiff(ok, ol, orr, rl, rr, comp)
  }

  action step: bool = any {
    stepPrepare,
    stepBind,
    begin,
    stepIdentify,
    stepAuthorize,
    stepDispatch,
    stepRead,
    settle,
    publish,
    stepFinish,
    stopA,
    release,
    hardExit,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val safe = all {
    boundL >= 1 and boundR >= 1,
    used >= 0 and used <= 1,
    dispatches >= 0 and dispatches <= 1,
    // zero reads before admission, at most one afterwards
    reads >= 0 and reads <= 1,
    reads == 1 implies dispatches == 1,
    reads == 0 implies (not(confirmed) and not(projected) and not(published)),
    // a confirmation exists only for the bound ordered pair of the one read
    confirmed implies (reads == 1 and boundL >= 1 and boundR >= 1),
    // a successful publication implies one granted read, confirmation and a complete projection
    published implies (reads == 1 and dispatches == 1 and confirmed and projected and readState != "Idle"),
    (op == "publish" and accepted) implies (published and confirmed and projected and reads == 1 and readState == "Succeeded"),
    readState == "Succeeded" implies (confirmed and projected and reads == 1),
    (op == "dispatch" and accepted) implies (authenticated and admitted and borrow and dispatches == 1 and readState == "Granted"),
    (op == "read" and accepted) implies (readState == "Granted" and borrow and reads == 1),
    readState != "Idle" implies dispatches == 1,
    readState == "Granted" implies (borrow and phase == "Busy"),
    (op == "release" and accepted) implies (not(borrow) and readState != "Granted"),
    phase == "Busy" implies (serviceOwned and listenerOwned and borrow),
    borrow implies phase == "Busy",
    listenerOwned implies serviceOwned,
    admitted implies authenticated,
    authenticated implies borrow,
    (op == "authorize" and accepted) implies (inOk and inQuery and inRoot and admitted),
    (phase == "Draining" or phase == "Closed") implies not(borrow),
    phase == "Closed" implies (not(serviceOwned) and not(listenerOwned) and readState != "Granted"),
    phase == "Dead" implies (not(serviceOwned) and not(listenerOwned) and stop and readState != "Granted"),
    releaseEvents >= 0 and releaseEvents <= 2,
    phase == "New" implies (not(serviceOwned) and not(listenerOwned) and used == 0 and not(stop) and readState == "Idle" and reads == 0),
    op == "init" implies (phase == "New" and accepted),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  run unequal_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 1, 2, 5, 6, true))
    .expect(reads == 1 and confirmed and projected and not(published) and safe)
    .then(settle).expect(readState == "Succeeded" and safe)
    .then(publish).expect(published and accepted and safe)
    .then(publish).expect(not(accepted) and published and reads == 1)
    .then(finish(true))
    .expect(phase == "Draining" and used == 1 and readState == "Succeeded" and safe)
    .then(stopA).then(release).then(release).then(release)
    .expect(phase == "Closed" and releaseEvents == 2 and not(serviceOwned) and not(listenerOwned) and safe)

  run self_run = initWith(3, 3)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 3, 3, 4, 4, true)).then(settle).then(publish)
    .expect(published and confirmed and boundL == boundR and safe)

  run reversed_mismatch_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 2, 1, 5, 6, true))
    .expect(reads == 1 and not(confirmed) and projected and safe)
    .then(settle).expect(readState == "Unavailable" and safe)
    .then(publish).expect(not(accepted) and not(published) and safe)

  run foreign_side_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 1, 3, 5, 6, true))
    .expect(not(confirmed) and safe)
    .then(settle).then(publish).expect(not(accepted) and not(published) and safe)

  run stale_side_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(false, 1, 2, 5, 6, true))
    .expect(not(confirmed) and projected and safe)
    .then(settle).expect(readState == "Unavailable" and safe)
    .then(publish).expect(not(accepted) and not(published) and safe)

  run zero_revision_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 1, 2, 0, 6, true))
    .expect(not(confirmed) and safe)
    .then(settle).then(publish).expect(not(published) and safe)

  run mixed_document_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, false)).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0 and dispatches == 0)
    .then(readDiff(true, 1, 2, 5, 6, true)).expect(not(accepted) and reads == 0)
    .then(publish).expect(not(accepted) and not(published) and safe)

  run mutation_kind_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, false, true)).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0)

  run wrong_principal_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(false, true, true)).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0 and dispatches == 0)
    .then(readDiff(true, 1, 2, 5, 6, true)).expect(not(accepted) and reads == 0)

  run invalid_scope_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(false))
    .expect(not(accepted) and dispatches == 0 and reads == 0 and safe)

  run before_identity_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(authorize(true, true, true)).expect(not(accepted))
    .then(dispatch(true)).expect(not(accepted) and reads == 0)

  run duplicate_dispatch_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 1, 2, 5, 6, true))
    .then(readDiff(true, 1, 2, 5, 6, true)).expect(not(accepted) and reads == 1)
    .then(dispatch(true)).expect(not(accepted) and dispatches == 1 and reads == 1 and safe)

  run allocation_failure_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 1, 2, 5, 6, false))
    .expect(confirmed and not(projected) and safe)
    .then(settle).expect(readState == "Unavailable" and safe)
    .then(publish).expect(not(accepted) and not(published) and safe)

  run unavailable_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(settle).expect(readState == "Unavailable" and reads == 0 and safe)
    .then(readDiff(true, 1, 2, 5, 6, true)).expect(not(accepted) and reads == 0)
    .then(finish(true)).expect(phase == "Draining" and safe)

  run disconnect_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(finish(false)).expect(not(accepted) and readState == "Granted" and phase == "Busy")
    .then(release).expect(not(accepted) and phase == "Busy")
    .then(settle).then(finish(false))
    .expect(phase == "Draining" and readState == "Unavailable" and not(published) and safe)

  run abort_before_publication_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(readDiff(true, 1, 2, 5, 6, true)).then(settle)
    .then(hardExit)
    .expect(phase == "Dead" and readState == "Succeeded" and not(published) and releaseEvents == 0 and safe)
    .then(publish).expect(not(accepted) and not(published) and safe)

  run timeout_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin).then(identify(true))
    .then(authorize(true, true, true)).then(dispatch(true))
    .then(hardExit)
    .expect(phase == "Dead" and readState == "Unavailable" and releaseEvents == 0 and reads == 0 and safe)
    .then(readDiff(true, 1, 2, 5, 6, true)).expect(not(accepted) and reads == 0)

  run hard_exit_run = initWith(1, 2)
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(hardExit).expect(phase == "Dead" and releaseEvents == 0 and reads == 0 and safe)
    .then(begin).expect(not(accepted))
}
