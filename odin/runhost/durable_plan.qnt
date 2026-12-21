// Quint model of the durable file plan lifecycle (docs/migration/noko-durable-plan.md,
// "Proof and integration gates"). One action per operation: create,
// reopen, replace, restore, reserve, dispatch and recover, plus init.
// The post-state records the operation and every input from init onward
// (`inp`), the previous state (`prev`), the decision (`acc`, `reason`) and
// every observable, so a separate consumer can replay each step from the
// decoded inputs alone and compare after each step.
//
// Digests are short data. The model compares revision and instance pairs
// as integers and never reasons about hashing. FILE, the frozen private
// source and the committed pin each carry a pair. Create freezes the
// source and commits the pin from FILE. Reopen and dispatch compare the
// pin with the frozen source and never read FILE again. Replace and
// restore model the filesystem and are not runhost writes.
//
// `writes` counts runhost writes. A create writes four (lock, source,
// instance, journal). Reserve writes one. Dispatch writes one for the
// committed reservation and one more when the result is confirmed.
// A refused operation never changes writes or launches.
//
// Out of scope: hash collision resistance, filesystem behavior, clocks as
// OS calls, allocation and the launcher itself. Those have native and
// process tests.
module durable_plan {
  type Inp = {
    op: str, adm: bool, why: str, target: str, rev: int, inst: int,
    projOk: bool, raw: str, proj: str,
    fresh: bool, ownerOk: bool, now: int, outcome: str
  }

  type St = {
    created: bool, opened: bool,
    fileOk: bool, fileRev: int, fileInst: int,
    srcRev: int, srcInst: int,
    pinHas: bool, pinRev: int, pinInst: int,
    oRev: int, oInst: int,
    phase: str, resvRaw: str, resvProj: str,
    writes: int, launches: int, limit: int, deadline: int,
    recovery: str,
    lBytes: str, lPinRev: int, lPinInst: int, lSrcRev: int, lSrcInst: int,
    lFresh: bool, lOwner: bool, lNow: int
  }

  type Res = { s: St, acc: bool, why: str }

  var inp: Inp
  var st: St
  var prev: St
  var acc: bool
  var reason: str
  var hist: List[str]

  pure val noInp: Inp = {
    op: "init", adm: true, why: "", target: "", rev: 0, inst: 0,
    projOk: true, raw: "in", proj: "ask-in",
    fresh: true, ownerOk: true, now: 50, outcome: "confirmed"
  }

  pure def initSt(lim: int, f: int): St = {
    created: false, opened: false,
    fileOk: true, fileRev: f, fileInst: f + 1,
    srcRev: 0, srcInst: 0,
    pinHas: false, pinRev: 0, pinInst: 0,
    oRev: 0, oInst: 0,
    phase: "none", resvRaw: "", resvProj: "",
    writes: 0, launches: 0, limit: lim, deadline: 100,
    recovery: "none",
    lBytes: "", lPinRev: 0, lPinInst: 0, lSrcRev: 0, lSrcInst: 0,
    lFresh: false, lOwner: false, lNow: 0
  }

  pure def no(s: St, r: str): Res = { s: s, acc: false, why: r }

  pure def yes(s: St): Res = { s: s, acc: true, why: "" }

  pure def sameDigest(s: St): bool = s.pinRev == s.srcRev and s.pinInst == s.srcInst

  // Create admits once. The failure reason is the recorded admission
  // result. A refused create writes nothing and starts nothing.
  pure def doCreate(s: St, i: Inp): Res =
    if (s.created) no(s, "exists")
    else if (not(s.fileOk)) no(s, "io")
    else if (not(i.adm)) no(s, i.why)
    else yes({ ...s, created: true, opened: true,
               srcRev: s.fileRev, srcInst: s.fileInst,
               pinHas: true, pinRev: s.fileRev, pinInst: s.fileInst,
               oRev: s.fileRev, oInst: s.fileInst,
               writes: s.writes + 4 })

  // Reopen reads only the frozen source and the pin. It writes nothing. A
  // refused reopen drops the handle.
  pure def doReopen(s: St, i: Inp): Res =
    if (not(s.created)) no(s, "no_store")
    else if (not(i.adm)) { s: { ...s, opened: false }, acc: false, why: i.why }
    else if (not(s.pinHas)) { s: { ...s, opened: false }, acc: false, why: "pin_missing" }
    else if (not(sameDigest(s))) { s: { ...s, opened: false }, acc: false, why: "pin_mismatch" }
    else yes({ ...s, opened: true })

  // Environment changes. They are never runhost writes.
  pure def doReplace(s: St, i: Inp): Res =
    if (i.target == "file") yes({ ...s, fileOk: true, fileRev: i.rev, fileInst: i.inst })
    else if (i.target == "absent") yes({ ...s, fileOk: false })
    else if (not(s.created)) no(s, "no_store")
    else if (i.target == "source") yes({ ...s, srcRev: i.rev, srcInst: i.inst })
    else if (i.target == "pin") yes({ ...s, pinHas: true, pinRev: i.rev, pinInst: i.inst })
    else if (i.target == "nopin") yes({ ...s, pinHas: false })
    else no(s, "target")

  // Restore puts the original bytes back.
  pure def doRestore(s: St, i: Inp): Res =
    if (not(s.created)) no(s, "no_store")
    else if (i.target == "file") yes({ ...s, fileOk: true, fileRev: s.oRev, fileInst: s.oInst })
    else if (i.target == "source") yes({ ...s, srcRev: s.oRev, srcInst: s.oInst })
    else if (i.target == "pin") yes({ ...s, pinHas: true, pinRev: s.oRev, pinInst: s.oInst })
    else no(s, "target")

  // Reserve commits the projected bytes once. A bad projection writes
  // nothing.
  pure def doReserve(s: St, i: Inp): Res =
    if (not(s.created)) no(s, "no_store")
    else if (not(s.opened)) no(s, "not_opened")
    else if (s.phase != "none" and s.phase != "confirmed") no(s, "busy")
    else if (not(i.projOk)) no(s, "projection")
    else yes({ ...s, phase: "reserved", resvRaw: i.raw, resvProj: i.proj,
               writes: s.writes + 1, recovery: "none" })

  // Dispatch launches the stored projected bytes only when every
  // condition holds. The pin must equal the frozen source in both revision
  // and instance. FILE is never consulted.
  pure def doDispatch(s: St, i: Inp): Res =
    if (not(s.created)) no(s, "no_store")
    else if (s.phase != "reserved") no(s, "not_reserved")
    else if (not(s.opened)) no(s, "not_opened")
    else if (not(s.pinHas)) no(s, "pin_missing")
    else if (not(sameDigest(s))) no(s, "pin_mismatch")
    else if (not(i.fresh)) no(s, "stale_authority")
    else if (not(i.ownerOk)) no(s, "stale_owner")
    else if (s.launches >= s.limit) no(s, "budget")
    else if (i.now < 0 or i.now >= s.deadline) no(s, "deadline")
    else yes({ ...s,
               launches: s.launches + 1,
               writes: s.writes + (if (i.outcome == "confirmed") 2 else 1),
               phase: (if (i.outcome == "confirmed") "confirmed" else "dispatched"),
               recovery: "none",
               lBytes: s.resvProj,
               lPinRev: s.pinRev, lPinInst: s.pinInst,
               lSrcRev: s.srcRev, lSrcInst: s.srcInst,
               lFresh: i.fresh, lOwner: i.ownerOk, lNow: i.now })

  // Recovery needs no fresh authority and never launches. Confirmed work
  // replays its result. Dispatched work freezes uncertain. Every outcome
  // drops the handle.
  pure def doRecover(s: St): Res =
    if (not(s.created)) no(s, "no_store")
    else if (s.phase == "confirmed") yes({ ...s, opened: false, recovery: "replayed" })
    else if (s.phase == "dispatched" or s.phase == "uncertain")
      yes({ ...s, opened: false, phase: "uncertain", recovery: "uncertain" })
    else if (s.phase == "reserved") yes({ ...s, opened: false, recovery: "reserved" })
    else yes({ ...s, opened: false, recovery: "none" })

  pure def doStep(s: St, i: Inp): Res =
    if (i.op == "create") doCreate(s, i)
    else if (i.op == "reopen") doReopen(s, i)
    else if (i.op == "replace") doReplace(s, i)
    else if (i.op == "restore") doRestore(s, i)
    else if (i.op == "reserve") doReserve(s, i)
    else if (i.op == "dispatch") doDispatch(s, i)
    else if (i.op == "recover") doRecover(s)
    else no(s, "op")

  pure def histOf(h: List[str], i: Inp, r: Res): List[str] =
    if (not(r.acc)) h
    else if (i.op == "create") h.append("create")
    else if (i.op == "reserve") h.append("reserve")
    else if (i.op == "dispatch" and i.outcome == "confirmed") h.append("dispatch").append("confirm")
    else if (i.op == "dispatch") h.append("dispatch")
    else h

  action initWith(lim: int, f: int): bool = all {
    inp' = noInp,
    st' = initSt(lim, f),
    prev' = initSt(lim, f),
    acc' = true,
    reason' = "",
    hist' = List(),
  }

  action init = {
    nondet lim = oneOf(Set(1, 2))
    nondet f = oneOf(Set(3, 5))
    initWith(lim, f)
  }

  action act(i: Inp): bool = all {
    inp' = i,
    st' = doStep(st, i).s,
    prev' = st,
    acc' = doStep(st, i).acc,
    reason' = doStep(st, i).why,
    hist' = histOf(hist, i, doStep(st, i)),
  }

  pure def mk(o: str): Inp = { ...noInp, op: o }

  action step = {
    nondet i = oneOf(Set(
      { ...noInp, op: "create" },
      { ...noInp, op: "create", adm: false, why: "invalid_json" },
      { ...noInp, op: "create", adm: false, why: "invalid_plan" },
      { ...noInp, op: "create", adm: false, why: "unsupported" },
      { ...noInp, op: "create", adm: false, why: "denied" },
      { ...noInp, op: "reopen" },
      { ...noInp, op: "reopen", adm: false, why: "invalid_plan" },
      // FILE replacements derive from the real file pair, which is positive
      // before and after create. The original pair is unset before create.
      { ...noInp, op: "replace", target: "file", rev: st.fileRev + 1, inst: st.fileInst },
      { ...noInp, op: "replace", target: "file", rev: st.fileRev, inst: st.fileInst + 1 },
      { ...noInp, op: "replace", target: "absent" },
      { ...noInp, op: "replace", target: "source", rev: st.oRev + 1, inst: st.oInst },
      { ...noInp, op: "replace", target: "source", rev: st.oRev, inst: st.oInst + 1 },
      { ...noInp, op: "replace", target: "pin", rev: st.oRev + 1, inst: st.oInst },
      { ...noInp, op: "replace", target: "pin", rev: st.oRev, inst: st.oInst + 1 },
      { ...noInp, op: "replace", target: "nopin" },
      { ...noInp, op: "restore", target: "file" },
      { ...noInp, op: "restore", target: "source" },
      { ...noInp, op: "restore", target: "pin" },
      { ...noInp, op: "reserve" },
      { ...noInp, op: "reserve", projOk: false },
      { ...noInp, op: "dispatch" },
      { ...noInp, op: "dispatch", outcome: "pending" },
      { ...noInp, op: "dispatch", fresh: false },
      { ...noInp, op: "dispatch", ownerOk: false },
      { ...noInp, op: "dispatch", now: 99 },
      { ...noInp, op: "dispatch", now: 100 },
      { ...noInp, op: "recover" }
    ))
    act(i)
  }

  // ---------------------------------------------------------------------
  // Independent safety predicate. It counts accepted operations in the
  // recorded history and checks observations taken at launch time. It
  // never calls the guards above.
  // ---------------------------------------------------------------------

  pure def cnt(h: List[str], e: str): int =
    h.indices().filter(j => h[j] == e).size()

  val safe = and {
    st.launches == cnt(hist, "dispatch"),
    st.writes == 4 * cnt(hist, "create") + cnt(hist, "reserve") +
                 cnt(hist, "dispatch") + cnt(hist, "confirm"),
    st.launches <= st.limit,
    st.launches >= 0 and st.writes >= 0,
    // A refused operation never writes or launches.
    (not(acc) and inp.op != "init") implies
      (st.writes == prev.writes and st.launches == prev.launches),
    // A mismatched or refused reopen leaves no handle.
    (inp.op == "reopen" and not(acc)) implies not(st.opened),
    // Recovery and the environment never launch.
    (inp.op == "recover" or inp.op == "replace" or inp.op == "restore" or inp.op == "reopen")
      implies (st.launches == prev.launches and st.writes == prev.writes),
    // Every launch saw equal pins, fresh authority, a live owner, an
    // unexpired deadline and the committed projected bytes.
    (st.launches > 0) implies
      (st.lPinRev == st.lSrcRev and st.lPinInst == st.lSrcInst and
       st.lFresh and st.lOwner and st.lNow >= 0 and st.lNow < st.deadline and
       st.created),
    (st.phase == "dispatched" or st.phase == "confirmed") implies
      (st.launches >= 1 and st.lBytes == st.resvProj and st.lBytes != st.resvRaw),
    st.recovery == "replayed" implies (st.phase == "confirmed" and st.launches >= 1),
    st.recovery == "uncertain" implies st.phase == "uncertain",
    // Uncertain work is never retried.
    (prev.phase == "uncertain") implies
      (st.phase == "uncertain" and st.launches == prev.launches),
    // Confirmed work is never reissued by recovery.
    (inp.op == "recover" and prev.phase == "confirmed") implies
      (st.launches == prev.launches and st.phase == "confirmed"),
    // The original pair is positive once created.
    st.created implies st.oRev > 0,
    st.created implies st.oInst > 0,
    // The original pair is unset before create, is taken exactly from the
    // previous file pair on creation and never changes afterwards.
    (not(st.created)) implies (st.oRev == 0 and st.oInst == 0),
    (not(prev.created) and st.created) implies
      (prev.fileOk and inp.op == "create" and
       st.oRev == prev.fileRev and st.oInst == prev.fileInst),
    prev.created implies (st.oRev == prev.oRev and st.oInst == prev.oInst),
  }

  // ---------------------------------------------------------------------
  // Directed runs. Each is a deterministic witness with recorded inputs.
  // ---------------------------------------------------------------------

  // create, reopen, reserve, dispatch with confirmed result, recovery
  run happy_run =
    initWith(2, 3).then(act(mk("create")))
      .expect(acc and st.created and st.writes == 4 and st.pinHas and
              st.pinRev == 3 and st.pinInst == 4 and st.srcRev == 3)
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.writes == 4)
      .then(act(mk("reserve")))
      .expect(acc and st.phase == "reserved" and st.writes == 5 and st.launches == 0)
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1 and st.lBytes == "ask-in" and
              st.phase == "confirmed" and st.writes == 7)
      .then(act(mk("recover")))
      .expect(acc and st.recovery == "replayed" and st.launches == 1 and st.writes == 7)

  // every create denial leaves writes and launches at zero
  run create_denied_run =
    initWith(2, 3)
      .then(act({ ...mk("create"), adm: false, why: "invalid_json" }))
      .expect(not(acc) and reason == "invalid_json" and not(st.created) and
              st.writes == 0 and st.launches == 0)
      .then(act({ ...mk("create"), adm: false, why: "invalid_plan" }))
      .expect(not(acc) and reason == "invalid_plan" and st.writes == 0)
      .then(act({ ...mk("create"), adm: false, why: "unsupported" }))
      .expect(not(acc) and reason == "unsupported" and st.writes == 0)
      .then(act({ ...mk("create"), adm: false, why: "denied" }))
      .expect(not(acc) and reason == "denied" and st.writes == 0)
      .then(act({ ...mk("replace"), target: "absent" }))
      .then(act(mk("create")))
      .expect(not(acc) and reason == "io" and st.writes == 0 and not(st.created))
      .then(act({ ...mk("replace"), target: "file", rev: 3, inst: 4 }))
      .then(act(mk("create")))
      .expect(acc and st.created and st.writes == 4)
      .then(act(mk("create")))
      .expect(not(acc) and reason == "exists" and st.writes == 4 and st.launches == 0)

  // a reopen with a replaced source is refused and nothing launches;
  // restoring the original source reopens the same run
  run reopen_mismatch_run =
    initWith(2, 3).then(act(mk("create")))
      .then(act({ ...mk("replace"), target: "source", rev: 3, inst: 9 }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_mismatch" and not(st.opened) and st.launches == 0)
      .then(act(mk("reserve")))
      .expect(not(acc) and reason == "not_opened" and st.writes == 4)
      .then(act(mk("dispatch")))
      .expect(not(acc) and st.launches == 0)
      .then(act({ ...mk("restore"), target: "source" }))
      .then(act(mk("reopen")))
      .expect(acc and st.opened)
      .then(act(mk("reserve")))
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1)

  // a reopen of source that no longer admits is refused
  run reopen_denied_run =
    initWith(2, 3).then(act(mk("create")))
      .then(act({ ...mk("reopen"), adm: false, why: "invalid_plan" }))
      .expect(not(acc) and reason == "invalid_plan" and not(st.opened) and st.launches == 0)
      .then(act({ ...mk("replace"), target: "nopin" }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_missing" and not(st.opened))
      .then(act({ ...mk("restore"), target: "pin" }))
      .then(act(mk("reopen")))
      .expect(acc and st.opened)

  // between hydration and launch a pin that differs only in instance, or
  // only in revision, or is missing, blocks launch. Restore launches once.
  run pin_change_run =
    initWith(2, 3).then(act(mk("create")))
      .then(act(mk("reserve")))
      .then(act({ ...mk("replace"), target: "pin", rev: 3, inst: 9 }))
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "pin_mismatch" and st.launches == 0 and st.writes == 5)
      .then(act({ ...mk("replace"), target: "pin", rev: 8, inst: 4 }))
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "pin_mismatch" and st.launches == 0)
      .then(act({ ...mk("replace"), target: "nopin" }))
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "pin_missing" and st.launches == 0)
      .then(act({ ...mk("replace"), target: "source", rev: 8, inst: 9 }))
      .then(act({ ...mk("restore"), target: "pin" }))
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "pin_mismatch" and st.launches == 0)
      .then(act({ ...mk("restore"), target: "source" }))
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1 and st.lPinRev == st.lSrcRev and
              st.lPinInst == st.lSrcInst)

  // FILE changed or absent after a committed reservation: the original
  // pair and the original projected bytes launch exactly once
  run file_replaced_run =
    initWith(2, 3).then(act(mk("create")))
      .then(act(mk("reserve")))
      .then(act({ ...mk("replace"), target: "file", rev: 9, inst: 9 }))
      .then(act(mk("recover")))
      .then(act(mk("reopen")))
      .expect(acc and st.opened)
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1 and st.lBytes == "ask-in" and
              st.lPinRev == 3 and st.lPinInst == 4 and st.fileRev == 9)
      .then(act({ ...mk("restore"), target: "file" }))
      .expect(acc and st.fileRev == 3 and st.fileInst == 4 and st.launches == 1)
      .then(act({ ...mk("replace"), target: "absent" }))
      .then(act(mk("recover")))
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.launches == 1)

  // FILE replaced before create, once in revision only and once in instance
  // only. Create takes the replaced pair as the original. Replacing FILE
  // again after create never moves the original and reopen still admits.
  run replace_before_create_run =
    initWith(2, 3)
      .then(act({ ...mk("replace"), target: "file", rev: 4, inst: 4 }))
      .expect(acc and st.fileRev == 4 and st.fileInst == 4 and not(st.created) and
              st.oRev == 0 and st.writes == 0)
      .then(act({ ...mk("replace"), target: "file", rev: 4, inst: 5 }))
      .expect(acc and st.fileRev == 4 and st.fileInst == 5 and not(st.created))
      .then(act(mk("create")))
      .expect(acc and st.created and st.oRev == 4 and st.oInst == 5 and
              st.pinRev == 4 and st.pinInst == 5 and st.srcRev == 4 and st.srcInst == 5 and
              st.writes == 4)
      .then(act({ ...mk("replace"), target: "file", rev: 9, inst: 9 }))
      .expect(acc and st.oRev == 4 and st.oInst == 5)
      .then(act(mk("recover")))
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.writes == 4)
      .then(act({ ...mk("restore"), target: "file" }))
      .expect(acc and st.fileRev == 4 and st.fileInst == 5)
      .then(act(mk("reserve")))
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1 and st.lPinRev == 4 and st.lPinInst == 5)

  // a projection that fails writes nothing
  run projection_denied_run =
    initWith(2, 3).then(act(mk("create")))
      .then(act({ ...mk("reserve"), projOk: false }))
      .expect(not(acc) and reason == "projection" and st.writes == 4 and st.phase == "none")
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "not_reserved" and st.launches == 0)

  // stale authority and stale owner never launch
  run stale_authority_run =
    initWith(2, 3).then(act(mk("create"))).then(act(mk("reserve")))
      .then(act({ ...mk("dispatch"), fresh: false }))
      .expect(not(acc) and reason == "stale_authority" and st.launches == 0 and st.writes == 5)
      .then(act({ ...mk("dispatch"), ownerOk: false }))
      .expect(not(acc) and reason == "stale_owner" and st.launches == 0 and st.writes == 5)
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1)

  // exact expiry already refuses, one tick before launches
  run deadline_run =
    initWith(2, 3).then(act(mk("create"))).then(act(mk("reserve")))
      .then(act({ ...mk("dispatch"), now: 100 }))
      .expect(not(acc) and reason == "deadline" and st.launches == 0)
      .then(act({ ...mk("dispatch"), now: 101 }))
      .expect(not(acc) and reason == "deadline" and st.launches == 0)
      .then(act({ ...mk("dispatch"), now: 99 }))
      .expect(acc and st.launches == 1 and st.lNow == 99)

  // bounded budget: the second step is refused
  run budget_run =
    initWith(1, 3).then(act(mk("create"))).then(act(mk("reserve")))
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1)
      .then(act(mk("reserve")))
      .expect(acc and st.phase == "reserved")
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "budget" and st.launches == 1)

  // work never confirmed freezes uncertain on recovery and never retries
  run uncertain_recover_run =
    initWith(2, 3).then(act(mk("create"))).then(act(mk("reserve")))
      .then(act({ ...mk("dispatch"), outcome: "pending" }))
      .expect(acc and st.phase == "dispatched" and st.launches == 1 and st.writes == 6)
      .then(act(mk("recover")))
      .expect(acc and st.recovery == "uncertain" and st.phase == "uncertain" and st.launches == 1)
      .then(act(mk("reopen")))
      .then(act(mk("reserve")))
      .expect(not(acc) and reason == "busy" and st.launches == 1)
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "not_reserved" and st.launches == 1)

  // confirmed work replays its result: recovery never reissues it
  run confirmed_recover_run =
    initWith(2, 3).then(act(mk("create"))).then(act(mk("reserve")))
      .then(act(mk("dispatch")))
      .expect(acc and st.phase == "confirmed" and st.launches == 1)
      .then(act(mk("recover")))
      .expect(acc and st.recovery == "replayed" and st.launches == 1 and st.writes == 7)
      .then(act(mk("recover")))
      .expect(acc and st.recovery == "replayed" and st.launches == 1)
      .then(act(mk("reopen")))
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "not_reserved" and st.launches == 1 and st.writes == 7)

  // recovery of an unlaunched reservation needs no authority and a later
  // dispatch needs fresh authority again
  run reserved_recover_run =
    initWith(2, 3).then(act(mk("create"))).then(act(mk("reserve")))
      .then(act(mk("recover")))
      .expect(acc and st.recovery == "reserved" and st.launches == 0 and not(st.opened))
      .then(act(mk("dispatch")))
      .expect(not(acc) and reason == "not_opened" and st.launches == 0)
      .then(act(mk("reopen")))
      .then(act({ ...mk("dispatch"), fresh: false }))
      .expect(not(acc) and reason == "stale_authority" and st.launches == 0)
      .then(act(mk("dispatch")))
      .expect(acc and st.launches == 1)
}
