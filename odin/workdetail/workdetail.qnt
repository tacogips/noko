// Quint model of the detail and lanes read session (docs/migration/noko-work-graphql-detail.md).
//
// It joins two parts. The pure decision `decide` records the profile, root,
// scope, page, guard and row count of one request and its outcome. The session
// actions mirror odin/runtimesession over flowapi: prepare, bind, begin,
// identify, check, finish, stop, release and hardExit. `read` is the host's
// resolver entry. It asks the grant with the live session (identity, admission,
// borrow and dispatch count) and, if granted, takes the one dispatch and stages
// the page. `settle` ends the granted read. `settleRead` succeeds exactly when
// the guard passed and `settleFail` is a store failure such as a foreign row or
// topic. A page is exposed only after a successful settle. Nothing else shows
// rows, a count, a flag or the version. `reads` counts store read callbacks.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/workdetail/replay applies every recorded step to
// the production workdetail decisions and the runtimesession wrapper, counts
// its own read callbacks, and compares every observable at every step.
module workdetail {
  // The confirmed board version a matching guard equals.
  val CURRENT = 7

  var op: str
  var inShow: bool
  var inRoot: bool
  var inScope: bool
  var inOffset: int
  var inLimit: int
  var inGuard: bool
  var inGuardEq: bool
  var inTotal: int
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
  var granted: bool
  var served: bool
  var start: int
  var shown: int
  var total: int
  var truncated: bool
  var version: int
  var reads: int

  def minI(a: int, b: int): int = if (a < b) a else b

  def pageOk(o: int, l: int): bool = o >= 0 and l >= 1 and l <= 6

  def guardPass(hg: bool, geq: bool): bool = not(hg) or geq

  // The read inputs of the last request.
  action setIn(sh: bool, root: bool, scope: bool, o: int, l: int,
               hg: bool, geq: bool, n: int): bool = all {
    inShow' = sh,
    inRoot' = root,
    inScope' = scope,
    inOffset' = o,
    inLimit' = l,
    inGuard' = hg,
    inGuardEq' = geq,
    inTotal' = n,
  }

  action keepIn: bool = setIn(inShow, inRoot, inScope, inOffset, inLimit, inGuard, inGuardEq, inTotal)

  // The read outcome.
  action setOut(g: bool, sv: bool, st: int, sw: int, tt: int, tr: bool, ve: int, rc: int): bool = all {
    granted' = g,
    served' = sv,
    start' = st,
    shown' = sw,
    total' = tt,
    truncated' = tr,
    version' = ve,
    reads' = rc,
  }

  action keepOut: bool = setOut(granted, served, start, shown, total, truncated, version, reads)

  // A new request: nothing is granted or exposed. The read count stays.
  action clearOut: bool = setOut(false, false, 0, 0, 0, false, 0, reads)

  // The grant stays and nothing is exposed.
  action clearPage: bool = setOut(granted, false, 0, 0, 0, false, 0, reads)

  action setSess(o: str, ok: bool, acc: bool, ph: str, u: int,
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

  action commit(o: str, ok: bool, acc: bool, ph: str, u: int,
                so: bool, lo: bool, bw: bool, au: bool, ad: bool, st: bool,
                ev: int, ds: int, rd: str): bool = all {
    setSess(o, ok, acc, ph, u, so, lo, bw, au, ad, st, ev, ds, rd),
    keepIn,
    keepOut,
  }

  // A refused action: only the record of the attempt changes.
  action rej(o: str, ok: bool): bool =
    commit(o, ok, false, phase, used, serviceOwned, listenerOwned, borrow,
           authenticated, admitted, stop, releaseEvents, dispatches, readState)

  action init: bool = all {
    setSess("init", false, true, "New", 0, false, false, false, false, false, false, 0, 0, "Idle"),
    setIn(true, false, false, 0, 0, false, false, 0),
    setOut(false, false, 0, 0, 0, false, 0, 0),
  }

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

  // Reserve the one attempt. A fresh request has granted and exposed nothing.
  action begin: bool =
    if (phase == "Ready" and not(stop) and serviceOwned and listenerOwned and used < 1)
      all {
        setSess("begin", false, true, "Busy", used + 1, serviceOwned, listenerOwned, true,
                false, false, stop, releaseEvents, dispatches, "Idle"),
        keepIn,
        clearOut,
      }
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

  // The resolver entry. The grant needs a valid scope, the profile root, a valid
  // page, a guard on continuation, and the live session: identity, admission,
  // borrow and no earlier dispatch. A granted read takes the one dispatch and
  // stages its page. It exposes nothing until it settles. While a read is
  // granted a further entry is refused and nothing is recorded.
  action read(sh: bool, root: bool, scope: bool, o: int, l: int,
              hg: bool, geq: bool, n: int): bool =
    if (readState == "Granted") rej("read", false)
    else {
      val g = scope and root and pageOk(o, l) and (o <= 0 or hg) and authenticated and admitted and borrow and dispatches == 0
      val pass = guardPass(hg, geq)
      val s = minI(o, n)
      val room = n - s
      val m = minI(l, room)
      all {
        setIn(sh, root, scope, o, l, hg, geq, n),
        if (g) setOut(true, false, if (pass) s else 0, if (pass) m else 0, if (pass) n else 0,
                      pass and m < room, 0, reads + 1)
        else setOut(false, false, 0, 0, 0, false, 0, reads),
        setSess("read", false, g, phase, used, serviceOwned, listenerOwned, borrow,
                authenticated, admitted, stop, releaseEvents,
                if (g) dispatches + 1 else dispatches, if (g) "Granted" else readState),
      }
    }

  // How the granted read ended. A success exposes the staged page and the version.
  action settle(ok: bool): bool =
    if (readState == "Granted" and borrow)
      all {
        setSess("settle", ok, true, phase, used, serviceOwned, listenerOwned, borrow,
                authenticated, admitted, stop, releaseEvents, dispatches,
                if (ok) "Succeeded" else "Unavailable"),
        keepIn,
        if (ok) setOut(granted, true, start, shown, total, truncated, CURRENT, reads)
        else clearPage,
      }
    else rej("settle", ok)

  // The host rule: the read succeeds exactly when its guard passed.
  action settleRead: bool = settle(guardPass(inGuard, inGuardEq))

  // The store failed or refused the read, a foreign row or topic for example.
  action settleFail: bool = settle(false)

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

  // Abstract process death: terminal, no release event. A granted read settles
  // to Unavailable in the same step and exposes nothing.
  action hardExit: bool =
    if (phase != "Closed" and phase != "Dead")
      all {
        setSess("hardExit", false, true, "Dead", used, false, false, false, false, false, true,
                releaseEvents, dispatches, if (readState == "Granted") "Unavailable" else readState),
        keepIn,
        if (readState == "Granted") clearPage else keepOut,
      }
    else rej("hardExit", false)

  // The pure decision of one request on its own. It leaves the session alone and
  // is refused while a read is granted.
  action decide(sh: bool, root: bool, scope: bool, o: int, l: int,
                hg: bool, geq: bool, n: int): bool =
    if (readState == "Granted") rej("decide", false)
    else {
      val g = scope and root and pageOk(o, l) and (o <= 0 or hg)
      val ok = g and guardPass(hg, geq)
      val s = minI(o, n)
      val room = n - s
      val m = minI(l, room)
      all {
        setIn(sh, root, scope, o, l, hg, geq, n),
        setOut(g, ok, if (ok) s else 0, if (ok) m else 0, if (ok) n else 0,
               ok and m < room, if (ok) CURRENT else 0, reads),
        setSess("decide", false, true, phase, used, serviceOwned, listenerOwned, borrow,
                authenticated, admitted, stop, releaseEvents, dispatches, readState),
      }
    }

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
  action stepRead: bool = {
    nondet sh = Set(true, false).oneOf()
    nondet root = Set(true, false).oneOf()
    nondet scope = Set(true, false).oneOf()
    nondet o = Set(-1, 0, 1, 3, 6, 9).oneOf()
    nondet l = Set(0, 1, 2, 6, 7).oneOf()
    nondet hg = Set(true, false).oneOf()
    nondet geq = Set(true, false).oneOf()
    nondet n = Set(0, 1, 3, 6, 7, 100).oneOf()
    read(sh, root, scope, o, l, hg, geq, n)
  }
  action stepDecide: bool = {
    nondet sh = Set(true, false).oneOf()
    nondet root = Set(true, false).oneOf()
    nondet scope = Set(true, false).oneOf()
    nondet o = Set(-1, 0, 1, 3, 6, 9).oneOf()
    nondet l = Set(0, 1, 2, 6, 7).oneOf()
    nondet hg = Set(true, false).oneOf()
    nondet geq = Set(true, false).oneOf()
    nondet n = Set(0, 1, 3, 6, 7, 100).oneOf()
    decide(sh, root, scope, o, l, hg, geq, n)
  }

  action step: bool = any {
    stepPrepare,
    stepBind,
    begin,
    stepIdentify,
    stepCheck,
    stepRead,
    settleRead,
    settleFail,
    stepFinish,
    stopA,
    release,
    hardExit,
    stepDecide,
  }

  // From the design text over the recorded state.
  val exposed = served or (readState == "Granted" and granted and guardPass(inGuard, inGuardEq))

  val safe = all {
    served implies granted,
    // a grant needs the profile root, a valid scope, a valid page and a guard on continuation
    granted implies (inRoot and inScope and inOffset >= 0 and inLimit >= 1 and inLimit <= 6),
    granted implies (inOffset == 0 or inGuard),
    // a sent guard must equal the confirmed version or nothing is served
    (served and inGuard) implies inGuardEq,
    // the bound and the exact remaining flag of a staged or served page
    exposed implies (shown <= 6 and shown <= inLimit and start + shown <= total and start <= total),
    exposed implies (truncated == (start + shown < total)),
    exposed implies (total == inTotal),
    exposed implies (start == (if (inOffset < inTotal) inOffset else inTotal)),
    // a denied, stale or failed request exposes no row, no count and no flag
    (not(served) and readState != "Granted") implies (shown == 0 and start == 0 and total == 0 and not(truncated)),
    // the version is the confirmed one exactly when the page is served
    served implies version == CURRENT,
    not(served) implies version == 0,
    op == "init" implies not(served),
    // the one-read bound, and the independent read callback count follows it
    dispatches >= 0 and dispatches <= 1,
    reads == dispatches,
    readState != "Idle" implies dispatches == 1,
    readState == "Granted" implies (borrow and phase == "Busy" and granted),
    (op == "read" and accepted) implies (authenticated and admitted and borrow and dispatches == 1 and readState == "Granted" and granted and not(served)),
    (op == "settle" and accepted) implies (readState != "Granted" and (served == inOk)),
    // no orderly release while borrowed or granted
    (op == "release" and accepted) implies (not(borrow) and readState != "Granted"),
    phase == "Busy" implies (serviceOwned and listenerOwned and borrow),
    borrow implies phase == "Busy",
    listenerOwned implies serviceOwned,
    admitted implies authenticated,
    authenticated implies borrow,
    used >= 0 and used <= 1,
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
  // Session witnesses
  // ---------------------------------------------------------------------

  // A mounted, begun, identified and admitted request.
  action opened: bool = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(identify(true)).then(check(true))

  action closeDown: bool = stopA.then(release).then(release).then(release)

  run show_read_run = opened
    .then(read(true, true, true, 0, 6, false, false, 7))
    .expect(accepted and granted and not(served) and readState == "Granted" and dispatches == 1 and reads == 1 and shown == 6 and version == 0 and safe)
    .then(settleRead)
    .expect(accepted and served and start == 0 and shown == 6 and total == 7 and truncated and version == 7 and readState == "Succeeded" and reads == 1 and safe)
    .then(finish(true)).expect(phase == "Draining" and used == 1 and served and safe)
    .then(closeDown)
    .expect(phase == "Closed" and releaseEvents == 2 and not(serviceOwned) and not(listenerOwned) and safe)

  run lanes_read_run = opened
    .then(read(false, true, true, 6, 6, true, true, 7))
    .then(settleRead)
    .expect(served and start == 6 and shown == 1 and total == 7 and not(truncated) and version == 7 and reads == 1 and safe)
    .then(finish(true)).then(closeDown).expect(phase == "Closed" and safe)

  run empty_read_run = opened
    .then(read(true, true, true, 0, 3, false, false, 0))
    .then(settleRead)
    .expect(served and shown == 0 and total == 0 and not(truncated) and version == 7 and safe)

  run final_page_read_run = opened
    .then(read(false, true, true, 9, 6, true, true, 3))
    .then(settleRead)
    .expect(served and start == 3 and shown == 0 and total == 3 and not(truncated) and safe)

  run missing_guard_read_run = opened
    .then(read(true, true, true, 3, 2, false, false, 7))
    .expect(not(accepted) and not(granted) and readState == "Idle" and dispatches == 0 and reads == 0 and shown == 0 and safe)
    .then(settleRead).expect(not(accepted) and readState == "Idle" and not(served) and safe)
    .then(finish(true)).expect(phase == "Draining" and dispatches == 0 and reads == 0 and safe)

  run stale_guard_read_run = opened
    .then(read(true, true, true, 3, 2, true, false, 7))
    .expect(accepted and granted and not(served) and readState == "Granted" and shown == 0 and total == 0 and reads == 1 and safe)
    .then(settleRead)
    .expect(accepted and granted and not(served) and readState == "Unavailable" and shown == 0 and total == 0 and not(truncated) and version == 0 and safe)

  run first_page_stale_guard_read_run = opened
    .then(read(false, true, true, 0, 2, true, false, 7))
    .then(settleRead)
    .expect(granted and not(served) and readState == "Unavailable" and version == 0 and reads == 1 and safe)

  run foreign_row_run = opened
    .then(read(true, true, true, 0, 6, false, false, 7))
    .then(settleFail)
    .expect(accepted and granted and not(served) and readState == "Unavailable" and shown == 0 and total == 0 and not(truncated) and version == 0 and reads == 1 and safe)

  run foreign_topic_run = opened
    .then(read(false, true, true, 6, 6, true, true, 7))
    .then(settleFail)
    .expect(not(served) and readState == "Unavailable" and shown == 0 and start == 0 and total == 0 and version == 0 and reads == 1 and safe)
    .then(finish(true)).expect(phase == "Draining" and readState == "Unavailable" and safe)

  run other_profile_root_read_run = opened
    .then(read(false, false, true, 0, 2, false, false, 7))
    .expect(not(accepted) and not(granted) and readState == "Idle" and reads == 0 and dispatches == 0 and safe)

  run invalid_scope_read_run = opened
    .then(read(true, true, false, 0, 2, false, false, 7))
    .expect(not(accepted) and not(granted) and reads == 0 and safe)

  run bad_page_read_run = opened
    .then(read(true, true, true, 0, 7, false, false, 7))
    .expect(not(accepted) and not(granted) and reads == 0 and safe)
    .then(read(true, true, true, -1, 2, true, true, 7))
    .expect(not(accepted) and not(granted) and reads == 0 and dispatches == 0 and readState == "Idle" and safe)

  run unadmitted_read_run = init
    .then(prepare(true)).then(bind(true)).then(begin)
    .then(read(true, true, true, 0, 6, false, false, 7))
    .expect(not(accepted) and not(granted) and reads == 0 and dispatches == 0 and safe)
    .then(identify(true))
    .then(read(true, true, true, 0, 6, false, false, 7))
    .expect(not(accepted) and not(granted) and reads == 0 and safe)
    .then(check(false)).expect(not(accepted) and not(admitted))
    .then(read(true, true, true, 0, 6, false, false, 7))
    .expect(not(accepted) and reads == 0 and dispatches == 0 and safe)

  run repeated_dispatch_run = opened
    .then(read(true, true, true, 0, 6, false, false, 7))
    .then(read(true, true, true, 0, 6, false, false, 7))
    .expect(not(accepted) and readState == "Granted" and dispatches == 1 and reads == 1 and granted and safe)
    .then(settleRead).expect(served and readState == "Succeeded" and reads == 1 and safe)
    .then(read(true, true, true, 0, 6, false, false, 7))
    .expect(not(accepted) and not(granted) and not(served) and dispatches == 1 and reads == 1 and readState == "Succeeded" and safe)
    .then(finish(true)).then(read(true, true, true, 0, 6, false, false, 7))
    .expect(not(accepted) and dispatches == 1 and reads == 1 and safe)

  run disconnect_run = opened
    .then(read(true, true, true, 0, 6, false, false, 7))
    .then(finish(false)).expect(not(accepted) and readState == "Granted" and phase == "Busy" and borrow)
    .then(settleFail).then(finish(false))
    .expect(phase == "Draining" and readState == "Unavailable" and dispatches == 1 and reads == 1 and not(served) and not(borrow) and safe)
    .then(read(true, true, true, 0, 6, false, false, 7)).expect(not(accepted) and reads == 1)

  run timeout_run = opened
    .then(read(true, true, true, 0, 6, false, false, 7))
    .then(hardExit)
    .expect(phase == "Dead" and readState == "Unavailable" and releaseEvents == 0 and not(borrow) and not(served) and shown == 0 and version == 0 and reads == 1 and safe)
    .then(read(true, true, true, 0, 6, false, false, 7)).expect(not(accepted) and dispatches == 1 and reads == 1)
    .then(release).expect(not(accepted) and releaseEvents == 0)

  run close_while_borrowed_run = opened
    .then(read(true, true, true, 0, 6, false, false, 7))
    .then(stopA).expect(phase == "Busy" and stop and readState == "Granted")
    .then(release).expect(not(accepted) and phase == "Busy" and releaseEvents == 0)
    .then(settleRead).then(release).expect(not(accepted) and phase == "Busy" and borrow and served)
    .then(finish(true)).expect(phase == "Draining" and not(borrow) and used == 1)
    .then(begin).expect(not(accepted))
    .then(release).then(release).then(release)
    .expect(phase == "Closed" and releaseEvents == 2 and reads == 1 and safe)

  // ---------------------------------------------------------------------
  // Pure decision witnesses, run from the initial state
  // ---------------------------------------------------------------------

  run first_page_run = init.then(decide(true, true, true, 0, 6, false, false, 7))
    .expect(served and start == 0 and shown == 6 and total == 7 and truncated and version == 7 and safe)

  run exact_end_run = init.then(decide(false, true, true, 0, 6, false, false, 6))
    .expect(served and shown == 6 and not(truncated) and safe)

  run empty_run = init.then(decide(true, true, true, 0, 3, false, false, 0))
    .expect(served and shown == 0 and total == 0 and not(truncated) and safe)

  run continuation_run = init.then(decide(true, true, true, 6, 6, true, true, 7))
    .expect(served and start == 6 and shown == 1 and not(truncated) and safe)

  run past_end_run = init.then(decide(false, true, true, 9, 6, true, true, 3))
    .expect(served and start == 3 and shown == 0 and not(truncated) and safe)

  run continuation_without_guard_run = init.then(decide(true, true, true, 3, 2, false, false, 7))
    .expect(not(granted) and not(served) and shown == 0 and safe)

  run stale_guard_run = init.then(decide(true, true, true, 3, 2, true, false, 7))
    .expect(granted and not(served) and shown == 0 and total == 0 and not(truncated) and safe)

  run first_page_stale_guard_run = init.then(decide(true, true, true, 0, 2, true, false, 7))
    .expect(granted and not(served) and safe)

  run other_profile_root_run = init.then(decide(false, false, true, 0, 2, false, false, 7))
    .expect(not(granted) and not(served) and safe)

  run invalid_scope_run = init.then(decide(true, true, false, 0, 2, false, false, 7))
    .expect(not(granted) and not(served) and safe)

  run oversized_limit_run = init.then(decide(true, true, true, 0, 7, false, false, 7))
    .expect(not(granted) and not(served) and safe)

  run zero_limit_run = init.then(decide(true, true, true, 0, 0, false, false, 7))
    .expect(not(granted) and not(served) and safe)

  run negative_offset_run = init.then(decide(true, true, true, -1, 2, true, true, 7))
    .expect(not(granted) and not(served) and safe)
}
