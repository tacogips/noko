// Quint model of one `noko workflow serve --loop-views` attempt
// (docs/migration/noko-graphql-loop-evidence.md).
//
// The grant map is fixed: run 1 at revision 5 and run 2 at revision 7. Run 3 is
// never granted. It extends the one-read session wrapper of odin/runtimesession
// with preflight authorization, admission, demand, replay outcome, loss,
// settlement, publication and release. Every action records its name and inputs
// and sets `accepted`. odin/loopviews/replay applies each step to the production
// loopviews decisions and the rs_* transitions and compares every observable.
// `safe` is written from the design text and does not call the transitions.
module loopviews {
  var op: str
  var inOk: bool
  var inClose: bool
  var inQuery: bool
  var inId: int
  var inRev: int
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
  var allowed: bool
  var opened: bool
  var dem1: bool
  var dem2: bool
  var conf1: bool
  var conf2: bool
  var loads: int
  var poisoned: bool
  var fenced: bool
  var settled: bool
  var published: bool

  pure def granted(id: int): bool = id == 1 or id == 2
  pure def grantedRev(id: int): int = if (id == 1) 5 else 7

  action session(ph: str, u: int, so: bool, lo: bool, bw: bool, au: bool, ad: bool, st: bool, ev: int, ds: int, rd: str): bool = all {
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

  action keepSession: bool =
    session(phase, used, serviceOwned, listenerOwned, borrow, authenticated, admitted, stop, releaseEvents, dispatches, readState)

  action batch(al: bool, opn: bool, d1: bool, d2: bool, c1: bool, c2: bool, ld: int, po: bool, fe: bool, se: bool, pu: bool): bool = all {
    allowed' = al,
    opened' = opn,
    dem1' = d1,
    dem2' = d2,
    conf1' = c1,
    conf2' = c2,
    loads' = ld,
    poisoned' = po,
    fenced' = fe,
    settled' = se,
    published' = pu,
  }

  action keepBatch: bool = batch(allowed, opened, dem1, dem2, conf1, conf2, loads, poisoned, fenced, settled, published)

  action poisonBatch: bool = batch(allowed, opened, dem1, dem2, conf1, conf2, loads, true, fenced, settled, published)

  action record(o: str, acc: bool, ok: bool, close: bool, q: bool, id: int, rev: int): bool = all {
    op' = o,
    accepted' = acc,
    inOk' = ok,
    inClose' = close,
    inQuery' = q,
    inId' = id,
    inRev' = rev,
  }

  action refuse(o: str, ok: bool): bool = all {
    record(o, false, ok, false, false, 0, 0), keepSession, keepBatch,
  }

  action init: bool = all {
    record("init", true, false, false, false, 0, 0),
    session("New", 0, false, false, false, false, false, false, 0, 0, "Idle"),
    batch(false, false, false, false, false, false, 0, false, false, false, false),
  }

  action prepare(ok: bool): bool =
    if (phase == "New") all {
      record("prepare", true, ok, false, false, 0, 0),
      session(if (ok) "Prepared" else "Draining", used, ok, listenerOwned, borrow, authenticated, admitted,
              if (ok) stop else true, releaseEvents, dispatches, readState),
      keepBatch,
    } else refuse("prepare", ok)

  action bind(ok: bool): bool =
    if (phase == "Prepared") all {
      record("bind", true, ok, false, false, 0, 0),
      session(if (ok) "Ready" else "Draining", used, serviceOwned, ok, borrow, authenticated, admitted,
              if (ok) stop else true, releaseEvents, dispatches, readState),
      keepBatch,
    } else refuse("bind", ok)

  action begin: bool =
    if (phase == "Ready" and not(stop) and serviceOwned and listenerOwned and used < 1) all {
      record("begin", true, false, false, false, 0, 0),
      session("Busy", used + 1, serviceOwned, listenerOwned, true, false, false, stop, releaseEvents, dispatches, "Idle"),
      keepBatch,
    } else refuse("begin", false)

  action identify(ok: bool): bool =
    if (phase == "Busy" and borrow and not(authenticated) and ok) all {
      record("identify", true, ok, false, false, 0, 0),
      session(phase, used, serviceOwned, listenerOwned, borrow, true, admitted, stop, releaseEvents, dispatches, readState),
      keepBatch,
    } else refuse("identify", ok)

  // Pure preflight of one operand: the principal, the query kind and membership.
  action authorize(p: bool, q: bool, id: int): bool = all {
    record("authorize", p and q and granted(id), p, false, q, id, 0),
    keepSession,
    batch(p and q and granted(id), opened, dem1, dem2, conf1, conf2, loads, poisoned, fenced, settled, published),
  }

  // The one aggregate check at the first resolver entry.
  action admit: bool =
    if (allowed and phase == "Busy" and authenticated and not(admitted)) all {
      record("admit", true, false, false, false, 0, 0),
      session(phase, used, serviceOwned, listenerOwned, borrow, authenticated, true, stop, releaseEvents, dispatches, readState),
      keepBatch,
    } else refuse("admit", false)

  // The single dispatch and the opening of the read interval.
  action dispatch(ok: bool): bool =
    if (phase == "Busy" and borrow and authenticated and admitted and dispatches == 0 and readState == "Idle") {
      val opens = ok and not(opened) and not(poisoned) and not(published)
      all {
        record("dispatch", opens, ok, false, false, 0, 0),
        session(phase, used, serviceOwned, listenerOwned, borrow, authenticated, admitted, stop, releaseEvents,
                dispatches + 1, if (opens) "Granted" else "Unavailable"),
        batch(allowed, opened or opens, dem1, dem2, conf1, conf2, loads, poisoned or not(opens), fenced, settled, published),
      }
    } else refuse("dispatch", ok)

  action demand(id: int): bool =
    if (readState == "Granted" and borrow) {
      val ok = granted(id) and opened and not(poisoned) and not(fenced) and not(published)
      val first = if (id == 1) not(conf1) else not(conf2)
      all {
        record("demand", ok, false, false, false, id, 0),
        keepSession,
        batch(allowed, opened, dem1 or (ok and id == 1), dem2 or (ok and id == 2), conf1, conf2,
              if (ok and first) loads + 1 else loads, poisoned or not(ok), fenced, settled, published),
      }
    } else all { record("demand", false, false, false, false, id, 0), keepSession, keepBatch }

  // The replayed revision of one demanded run.
  action replayed(id: int, rev: int): bool =
    if (readState == "Granted" and borrow and granted(id)) {
      val demanded = if (id == 1) dem1 else dem2
      val ok = not(poisoned) and not(fenced) and demanded and rev == grantedRev(id)
      all {
        record("replay", ok, false, false, false, id, rev),
        keepSession,
        batch(allowed, opened, dem1, dem2, conf1 or (ok and id == 1), conf2 or (ok and id == 2), loads,
              poisoned or not(ok), fenced, settled, published),
      }
    } else all { record("replay", false, false, false, false, id, rev), keepSession, keepBatch }

  // A failed read, allocation or ownership check.
  action loss: bool =
    if (readState == "Granted") all {
      record("loss", true, false, false, false, 0, 0), keepSession, poisonBatch,
    } else refuse("loss", false)

  // Final fence, cleanup and settlement.
  action complete(held: bool, closed: bool): bool =
    if (readState == "Granted" and borrow) {
      val fence = opened and not(poisoned) and not(fenced) and dem1 == conf1 and dem2 == conf2 and held
      val done = fence and closed
      all {
        record("complete", done, held, closed, false, 0, 0),
        session(phase, used, serviceOwned, listenerOwned, borrow, authenticated, admitted, stop, releaseEvents,
                dispatches, if (done) "Succeeded" else "Unavailable"),
        batch(allowed, opened, dem1, dem2, conf1, conf2, loads, poisoned or not(done), fenced or fence, settled or done, published),
      }
    } else all { record("complete", false, held, closed, false, 0, 0), keepSession, keepBatch }

  action publish: bool = {
    val ok = borrow and not(poisoned) and not(published) and
      (if (opened) fenced and settled and dem1 == conf1 and dem2 == conf2 else not(dem1) and not(dem2))
    all {
      record("publish", ok, false, false, false, 0, 0),
      keepSession,
      batch(allowed, opened, dem1, dem2, conf1, conf2, loads, poisoned, fenced, settled, published or ok),
    }
  }

  action finish(ok: bool): bool =
    if (phase == "Busy" and borrow and readState != "Granted") all {
      record("finish", true, ok, false, false, 0, 0),
      session(if (ok and not(stop) and used < 1) "Ready" else "Draining", used, serviceOwned, listenerOwned, false, false,
              false, stop, releaseEvents, dispatches, readState),
      keepBatch,
    } else refuse("finish", ok)

  action stopA: bool =
    if (not(stop) and phase != "Closed" and phase != "Dead") all {
      record("stop", true, false, false, false, 0, 0),
      session(if (phase == "Busy") "Busy" else "Draining", used, serviceOwned, listenerOwned, borrow, authenticated,
              admitted, true, releaseEvents, dispatches, readState),
      keepBatch,
    } else refuse("stop", false)

  action release: bool =
    if (phase == "Draining" and not(borrow) and readState != "Granted")
      if (listenerOwned and stop) all {
        record("release", true, false, false, false, 0, 0),
        session(phase, used, serviceOwned, false, borrow, authenticated, admitted, stop, releaseEvents + 1, dispatches, readState),
        keepBatch,
      } else if (not(listenerOwned) and serviceOwned and stop) all {
        record("release", true, false, false, false, 0, 0),
        session(phase, used, false, false, borrow, authenticated, admitted, stop, releaseEvents + 1, dispatches, readState),
        keepBatch,
      } else if (not(listenerOwned) and not(serviceOwned)) all {
        record("release", true, false, false, false, 0, 0),
        session("Closed", used, false, false, borrow, authenticated, admitted, stop, releaseEvents, dispatches, readState),
        keepBatch,
      } else refuse("release", false)
    else refuse("release", false)

  action hardExit: bool =
    if (phase != "Closed" and phase != "Dead") all {
      record("hardExit", true, false, false, false, 0, 0),
      session("Dead", used, false, false, false, false, false, true, releaseEvents, dispatches,
              if (readState == "Granted") "Unavailable" else readState),
      keepBatch,
    } else refuse("hardExit", false)

  action stepPrepare: bool = { nondet ok = Set(true, false).oneOf() prepare(ok) }
  action stepBind: bool = { nondet ok = Set(true, false).oneOf() bind(ok) }
  action stepIdentify: bool = { nondet ok = Set(true, false).oneOf() identify(ok) }
  action stepAuthorize: bool = {
    nondet p = Set(true, false).oneOf()
    nondet q = Set(true, false).oneOf()
    nondet id = 1.to(3).oneOf()
    authorize(p, q, id)
  }
  action stepDispatch: bool = { nondet ok = Set(true, false).oneOf() dispatch(ok) }
  action stepDemand: bool = { nondet id = 1.to(3).oneOf() demand(id) }
  action stepReplay: bool = {
    nondet id = 1.to(3).oneOf()
    nondet rev = Set(4, 5, 7).oneOf()
    replayed(id, rev)
  }
  action stepComplete: bool = {
    nondet held = Set(true, false).oneOf()
    nondet closed = Set(true, false).oneOf()
    complete(held, closed)
  }
  action stepFinish: bool = { nondet ok = Set(true, false).oneOf() finish(ok) }

  action step: bool = any {
    stepPrepare, stepBind, begin, stepIdentify, stepAuthorize, admit, stepDispatch, stepDemand, stepReplay, loss,
    stepComplete, publish, stepFinish, stopA, release, hardExit,
  }

  val safe = all {
    used >= 0 and used <= 1,
    dispatches >= 0 and dispatches <= 1,
    conf1 implies dem1,
    conf2 implies dem2,
    (dem1 or dem2) implies opened,
    loads >= 0,
    loads > 0 implies opened,
    opened implies dispatches == 1,
    fenced implies opened,
    settled implies fenced,
    readState == "Succeeded" implies (fenced and settled),
    readState == "Granted" implies (borrow and phase == "Busy"),
    readState != "Idle" implies dispatches == 1,
    (op == "publish" and accepted) implies (published and not(poisoned) and dem1 == conf1 and dem2 == conf2),
    (op == "publish" and accepted and opened) implies (fenced and settled and dispatches == 1),
    (op == "dispatch" and accepted) implies (admitted and authenticated and opened),
    (op == "release" and accepted) implies (not(borrow) and readState != "Granted"),
    admitted implies authenticated,
    listenerOwned implies serviceOwned,
    phase == "Dead" implies (not(serviceOwned) and not(listenerOwned) and readState != "Granted"),
    releaseEvents >= 0 and releaseEvents <= 2,
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  run ready = init.then(prepare(true)).then(bind(true)).then(begin).then(identify(true))

  run live = ready.then(authorize(true, true, 1)).then(admit).then(dispatch(true))

  run success_run = live
    .then(demand(2)).then(replayed(2, 7)).then(demand(1)).then(replayed(1, 5))
    .then(complete(true, true)).expect(readState == "Succeeded" and fenced and settled and safe)
    .then(publish).expect(accepted and published and loads == 2 and safe)
    .then(publish).expect(not(accepted) and safe)
    .then(finish(true)).then(stopA).then(release).then(release).then(release)
    .expect(phase == "Closed" and releaseEvents == 2 and safe)

  run alias_run = live
    .then(demand(1)).then(replayed(1, 5)).then(demand(1)).expect(accepted and loads == 1)
    .then(complete(true, true)).then(publish).expect(published and safe)

  run unknown_owner_run = ready
    .then(authorize(false, true, 1)).expect(not(accepted))
    .then(admit).expect(not(accepted) and not(admitted))
    .then(dispatch(true)).expect(not(accepted) and dispatches == 0 and safe)

  run mutation_kind_run = ready
    .then(authorize(true, false, 1)).then(admit)
    .expect(not(accepted) and not(admitted) and safe)

  run ungranted_baseline_run = ready
    .then(authorize(true, true, 3)).expect(not(accepted) and not(allowed))
    .then(admit).expect(not(accepted))
    .then(dispatch(true)).expect(not(accepted) and loads == 0 and safe)

  run stale_revision_run = live
    .then(demand(1)).then(replayed(1, 4)).expect(not(accepted) and poisoned and not(conf1))
    .then(complete(true, true)).expect(readState == "Unavailable")
    .then(publish).expect(not(accepted) and not(published) and safe)

  run poisoned_alias_run = live
    .then(demand(1)).then(loss).then(demand(2))
    .expect(not(accepted) and loads == 1 and not(dem2))
    .then(complete(true, true)).then(publish).expect(not(published) and safe)

  run fence_lost_run = live
    .then(demand(1)).then(replayed(1, 5))
    .then(complete(false, true)).expect(not(accepted) and not(fenced) and readState == "Unavailable")
    .then(publish).expect(not(published) and safe)

  run failed_close_run = live
    .then(demand(1)).then(replayed(1, 5))
    .then(complete(true, false)).expect(fenced and not(settled) and poisoned)
    .then(publish).expect(not(published) and safe)

  run unconfirmed_run = live
    .then(demand(1)).then(complete(true, true))
    .expect(not(fenced) and poisoned).then(publish).expect(not(published) and safe)

  run open_failure_run = ready
    .then(authorize(true, true, 1)).then(admit).then(dispatch(false))
    .expect(not(accepted) and dispatches == 1 and readState == "Unavailable")
    .then(demand(1)).expect(not(accepted) and loads == 0)
    .then(publish).expect(not(published) and safe)

  run second_dispatch_run = live
    .then(demand(1)).then(replayed(1, 5)).then(complete(true, true))
    .then(dispatch(true)).expect(not(accepted) and dispatches == 1 and safe)

  run duplicate_while_granted_run = live
    .then(dispatch(true)).expect(not(accepted) and dispatches == 1 and safe)

  run empty_selection_run = ready
    .then(authorize(true, true, 1)).then(publish)
    .expect(accepted and dispatches == 0 and loads == 0 and safe)

  run disconnect_run = live
    .then(demand(1)).then(finish(false)).expect(not(accepted) and phase == "Busy")
    .then(loss).then(complete(true, true)).then(finish(false))
    .expect(phase == "Draining" and not(published) and safe)

  run hard_exit_run = live
    .then(demand(1)).then(hardExit).expect(readState == "Unavailable")
    .then(replayed(1, 5)).expect(not(accepted))
    .then(publish).expect(not(accepted) and not(published) and safe)
}
