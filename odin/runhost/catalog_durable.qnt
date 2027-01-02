// Quint model of durable catalog selection (docs/migration/noko-catalog-durable.md,
// "Proof and handoff"). One action per operation: select, race, stage,
// publish, lose_reply, release, crash, update, delete, tamper, reopen and
// issue, plus init. The post-state records the operation and every input
// from init onward (`inp`), the previous state (`prev`), the decision
// (`acc`, `reason`) and every observable, so a separate consumer can replay
// each step from the decoded inputs alone and compare after each step.
//
// Coordinates are short data. A catalog head is (authority, sequence,
// revision, instance) and the live flag. The model compares coordinates as
// integers and never reasons about hashing, SQLite or locks as kernel
// objects. The replay consumer maps them to real 16 byte authorities,
// real 32 byte digests and the production binding codec.
//
// Lifecycle
//   select      takes the catalog writer, checks the exact expected live key
//               and acquires the shared pin. It reads the catalog once.
//   race        a rival writer holds or leaves the catalog.
//   stage       writes the immutable host files (snapshot, instance, source,
//               binding) from the selected copy. A denied admission writes
//               nothing and leaves the catalog resources to release. It, and
//               publish and lose_reply, are refused with `no_catalog` once the
//               writer, pin and open handle are no longer all held.
//   publish     revalidates and renames the journal. `pre` fails before the
//               rename and commits nothing. `ok` commits.
//   lose_reply  commits durably but the acknowledgement is lost. The host
//               is poisoned and may not issue.
//   release     closes SQLite and the writer and root ownership once. A
//               failed release refuses launch and is never retried.
//   crash       process death. Kernel locks go, nothing is released cleanly.
//   update      CAS of the head to a new sequence. Delete leaves a tombstone.
//               Both are refused while the writer is held.
//   tamper      replaces one private file coordinate.
//   reopen      fresh process. It verifies the private files against the
//               journal and reads no catalog.
//   issue       the one-use launch decision.
//
// `writes` counts runstore writes. Staging writes four host files. Publish
// writes the journal rename. Issue writes one dispatch. A refused operation
// never changes writes or starts.
//
// Out of scope: hash collision resistance, filesystem and lock behavior,
// SQLite, allocation and the launcher. Those have native and process tests.
module catalog_durable {
  type Inp = {
    op: str, a: int, seq: int, rev: int, inst: int, target: str,
    adm: bool, rights: bool, fresh: bool, ownerOk: bool, outcome: str
  }

  type St = {
    // catalog
    auth: int, hSeq: int, hRev: int, hInst: int, live: bool, rival: bool,
    // catalog ownership held by this process
    writer: bool, pin: bool, open: bool,
    phase: str,
    // selected copy
    sAuth: int, sSeq: int, sRev: int, sInst: int,
    // private host files
    fOk: bool, fAuth: int, fSeq: int, fRev: int, fInst: int, fMagic: int,
    // journal tuple
    jHas: bool, jAuth: int, jSeq: int, jRev: int, jInst: int, jMagic: int,
    // release and process readiness
    relCalls: int, relBad: bool, opened: bool,
    // counters
    reads: int, opens: int, writes: int, starts: int, limit: int,
    // launch observations
    iHas: bool, iAuth: int, iSeq: int, iRev: int, iInst: int, lHeld: bool
  }

  type Res = { s: St, acc: bool, why: str }

  var inp: Inp
  var st: St
  var prev: St
  var acc: bool
  var reason: str
  var hist: List[str]

  pure val noInp: Inp = {
    op: "init", a: 1, seq: 1, rev: 10, inst: 20, target: "",
    adm: true, rights: true, fresh: true, ownerOk: true, outcome: "ok"
  }

  pure def initSt(lim: int): St = {
    auth: 1, hSeq: 1, hRev: 10, hInst: 20, live: true, rival: false,
    writer: false, pin: false, open: false,
    phase: "none",
    sAuth: 0, sSeq: 0, sRev: 0, sInst: 0,
    fOk: false, fAuth: 0, fSeq: 0, fRev: 0, fInst: 0, fMagic: 0,
    jHas: false, jAuth: 0, jSeq: 0, jRev: 0, jInst: 0, jMagic: 0,
    relCalls: 0, relBad: false, opened: false,
    reads: 0, opens: 0, writes: 0, starts: 0, limit: lim,
    iHas: false, iAuth: 0, iSeq: 0, iRev: 0, iInst: 0, lHeld: false
  }

  pure def no(s: St, r: str): Res = { s: s, acc: false, why: r }

  pure def yes(s: St): Res = { s: s, acc: true, why: "" }

  pure def held(s: St): bool = s.writer or s.pin or s.open

  // The private files equal the journal tuple in every coordinate.
  pure def filesMatch(s: St): bool =
    s.fOk and s.fAuth == s.jAuth and s.fSeq == s.jSeq and
    s.fRev == s.jRev and s.fInst == s.jInst and s.fMagic == s.jMagic

  // Exact expected live key, then writer exclusion, in the adapter order.
  pure def doSelect(s: St, i: Inp): Res =
    if (s.phase != "none") no(s, "exists")
    else if (not(i.rights)) no(s, "unauthorized")
    else if (s.rival) no(s, "busy")
    else if (not(s.live)) no(s, "missing")
    else if (i.a != s.auth) no(s, "missing")
    else if (i.seq < s.hSeq) no(s, "conflict")
    else if (i.seq > s.hSeq) no(s, "missing")
    else yes({ ...s, writer: true, pin: true, open: true, phase: "selected",
               sAuth: s.auth, sSeq: s.hSeq, sRev: s.hRev, sInst: s.hInst,
               reads: s.reads + 1, opens: s.opens + 1 })

  // A rival writer comes and goes. It cannot appear while this process
  // holds the writer.
  pure def doRace(s: St, i: Inp): Res =
    if (i.target == "on") (if (s.writer) no(s, "busy") else yes({ ...s, rival: true }))
    else if (i.target == "off") yes({ ...s, rival: false })
    else no(s, "target")

  // Writer, shared pin and open handle are all still owned. A release, even
  // a failed one, ends them and ends every later write of this selection.
  pure def owns(s: St): bool = s.writer and s.pin and s.open

  pure def doStage(s: St, i: Inp): Res =
    if (s.phase != "selected") no(s, "order")
    else if (not(owns(s))) no(s, "no_catalog")
    else if (not(i.adm)) { s: { ...s, phase: "refused" }, acc: false, why: "denied" }
    else yes({ ...s, phase: "staged", writes: s.writes + 4,
               fOk: true, fAuth: s.sAuth, fSeq: s.sSeq, fRev: s.sRev,
               fInst: s.sInst, fMagic: 1 })

  // The expected live head is rechecked under the writer lock.
  pure def headIsSelected(s: St): bool =
    s.live and s.auth == s.sAuth and s.hSeq == s.sSeq

  pure def commit(s: St, ph: str): St =
    { ...s, phase: ph, writes: s.writes + 1,
      jHas: true, jAuth: s.fAuth, jSeq: s.fSeq, jRev: s.fRev,
      jInst: s.fInst, jMagic: s.fMagic, opened: ph == "committed" }

  pure def doPublish(s: St, i: Inp): Res =
    if (s.phase != "staged") no(s, "order")
    else if (not(owns(s))) no(s, "no_catalog")
    else if (not(i.ownerOk)) { s: { ...s, phase: "refused" }, acc: false, why: "stale_owner" }
    else if (not(headIsSelected(s))) { s: { ...s, phase: "refused" }, acc: false, why: "conflict" }
    else if (i.outcome == "pre") { s: { ...s, phase: "refused" }, acc: false, why: "io" }
    else yes(commit(s, "committed"))

  pure def doLose(s: St, i: Inp): Res =
    if (s.phase != "staged") no(s, "order")
    else if (not(owns(s))) no(s, "no_catalog")
    else if (not(i.ownerOk)) { s: { ...s, phase: "refused" }, acc: false, why: "stale_owner" }
    else if (not(headIsSelected(s))) { s: { ...s, phase: "refused" }, acc: false, why: "conflict" }
    else yes(commit(s, "unknown"))

  // Close once. Failure keeps a committed run committed and refuses launch.
  pure def doRelease(s: St, i: Inp): Res =
    if (not(held(s))) no(s, "no_catalog")
    else if (i.outcome == "fail")
      { s: { ...s, writer: false, pin: false, open: false, relCalls: s.relCalls + 1,
             relBad: true, opened: false },
        acc: false, why: "release_failed" }
    else yes({ ...s, writer: false, pin: false, open: false, relCalls: s.relCalls + 1 })

  pure def doCrash(s: St): Res =
    yes({ ...s, writer: false, pin: false, open: false, rival: false, opened: false,
          phase: (if (s.phase == "none") "none" else "crashed") })

  pure def doUpdate(s: St, i: Inp): Res =
    if (s.writer or s.rival) no(s, "busy")
    else if (i.target == "authority")
      yes({ ...s, auth: i.a, hSeq: i.seq, hRev: i.rev, hInst: i.inst, live: true })
    else if (not(s.live)) no(s, "missing")
    else yes({ ...s, hSeq: s.hSeq + 1, hRev: i.rev, hInst: i.inst })

  pure def doDelete(s: St): Res =
    if (s.writer or s.rival) no(s, "busy")
    else if (not(s.live)) no(s, "missing")
    else yes({ ...s, live: false })

  // One private file coordinate at a time, or the original back.
  pure def doTamper(s: St, i: Inp): Res =
    if (not(s.jHas)) no(s, "no_run")
    else if (i.target == "auth") yes({ ...s, fAuth: i.a })
    else if (i.target == "seq") yes({ ...s, fSeq: i.seq })
    else if (i.target == "rev") yes({ ...s, fRev: i.rev })
    else if (i.target == "inst") yes({ ...s, fInst: i.inst })
    else if (i.target == "magic") yes({ ...s, fMagic: i.a })
    else if (i.target == "restore")
      yes({ ...s, fOk: true, fAuth: s.jAuth, fSeq: s.jSeq, fRev: s.jRev,
            fInst: s.jInst, fMagic: s.jMagic })
    else no(s, "target")

  // A fresh process verifies the private files against the journal and
  // never touches the catalog. Crash or an earlier release freed it.
  pure def doReopen(s: St, i: Inp): Res =
    if (not(s.jHas)) no(s, "no_run")
    else if (held(s)) no(s, "catalog_held")
    else if (not(i.adm)) { s: { ...s, opened: false }, acc: false, why: "denied" }
    else if (not(filesMatch(s))) { s: { ...s, opened: false }, acc: false, why: "pin_mismatch" }
    else yes({ ...s, opened: true, relBad: false,
               phase: (if (s.phase == "unknown") "committed" else s.phase) })

  // The one-use launch decision. It records the committed tuple, never the
  // head, and needs both catalog resources released.
  pure def doIssue(s: St, i: Inp): Res =
    if (not(s.jHas)) no(s, "no_run")
    else if (s.relBad) no(s, "release_failed")
    else if (held(s)) no(s, "catalog_held")
    else if (not(s.opened)) no(s, "not_opened")
    else if (not(filesMatch(s))) no(s, "pin_mismatch")
    else if (not(i.fresh)) no(s, "stale_authority")
    else if (not(i.ownerOk)) no(s, "stale_owner")
    else if (s.starts >= s.limit) no(s, "budget")
    else yes({ ...s, starts: s.starts + 1, writes: s.writes + 1,
               iHas: true, iAuth: s.jAuth, iSeq: s.jSeq, iRev: s.jRev, iInst: s.jInst,
               lHeld: held(s) })

  pure def doStep(s: St, i: Inp): Res =
    if (i.op == "select") doSelect(s, i)
    else if (i.op == "race") doRace(s, i)
    else if (i.op == "stage") doStage(s, i)
    else if (i.op == "publish") doPublish(s, i)
    else if (i.op == "lose_reply") doLose(s, i)
    else if (i.op == "release") doRelease(s, i)
    else if (i.op == "crash") doCrash(s)
    else if (i.op == "update") doUpdate(s, i)
    else if (i.op == "delete") doDelete(s)
    else if (i.op == "tamper") doTamper(s, i)
    else if (i.op == "reopen") doReopen(s, i)
    else if (i.op == "issue") doIssue(s, i)
    else no(s, "op")

  pure def histOf(h: List[str], i: Inp, r: Res): List[str] =
    if (not(r.acc)) h
    else if (i.op == "select") h.append("select")
    else if (i.op == "stage") h.append("stage")
    else if (i.op == "publish" or i.op == "lose_reply") h.append("commit")
    else if (i.op == "issue") h.append("issue")
    else h

  action initWith(lim: int): bool = all {
    inp' = noInp,
    st' = initSt(lim),
    prev' = initSt(lim),
    acc' = true,
    reason' = "",
    hist' = List(),
  }

  action init = {
    nondet lim = oneOf(Set(1, 2))
    initWith(lim)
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
      { ...noInp, op: "select" },
      { ...noInp, op: "select", seq: 2 },
      { ...noInp, op: "select", a: 2 },
      { ...noInp, op: "select", rights: false },
      { ...noInp, op: "race", target: "on" },
      { ...noInp, op: "race", target: "off" },
      { ...noInp, op: "stage" },
      { ...noInp, op: "stage", adm: false },
      { ...noInp, op: "publish" },
      { ...noInp, op: "publish", outcome: "pre" },
      { ...noInp, op: "publish", ownerOk: false },
      { ...noInp, op: "lose_reply" },
      { ...noInp, op: "release" },
      { ...noInp, op: "release", outcome: "fail" },
      { ...noInp, op: "crash" },
      { ...noInp, op: "update", rev: st.hRev + 1, inst: st.hInst },
      { ...noInp, op: "update", rev: st.hRev, inst: st.hInst + 1 },
      { ...noInp, op: "update", target: "authority", a: 2, seq: st.hSeq, rev: st.hRev, inst: st.hInst },
      { ...noInp, op: "delete" },
      { ...noInp, op: "tamper", target: "auth", a: 2 },
      { ...noInp, op: "tamper", target: "seq", seq: st.jSeq + 1 },
      { ...noInp, op: "tamper", target: "rev", rev: st.jRev + 1 },
      { ...noInp, op: "tamper", target: "inst", inst: st.jInst + 1 },
      { ...noInp, op: "tamper", target: "magic", a: 2 },
      { ...noInp, op: "tamper", target: "restore" },
      { ...noInp, op: "reopen" },
      { ...noInp, op: "reopen", adm: false },
      { ...noInp, op: "issue" },
      { ...noInp, op: "issue", fresh: false },
      { ...noInp, op: "issue", ownerOk: false }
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
    st.starts == cnt(hist, "issue"),
    st.starts <= st.limit,
    st.reads == cnt(hist, "select") and st.opens == st.reads,
    st.reads <= 1,
    st.writes == 4 * cnt(hist, "stage") + cnt(hist, "commit") + cnt(hist, "issue"),
    // A refused operation never writes or starts, except a refusal that
    // keeps the already committed state or stops a resource.
    (not(acc) and inp.op != "init" and inp.op != "release") implies
      (st.writes == prev.writes and st.starts == prev.starts),
    // Held resources come together.
    st.writer implies (st.pin and st.open),
    held(st) implies
      (st.phase == "selected" or st.phase == "staged" or st.phase == "refused" or
       st.phase == "committed" or st.phase == "unknown"),
    // Release runs at most once and leaves nothing held.
    st.relCalls <= 1,
    st.relCalls == 1 implies not(held(st)),
    // Reopen, issue, tamper and crash never read or open the catalog.
    (inp.op == "reopen" or inp.op == "issue" or inp.op == "tamper" or inp.op == "crash")
      implies (st.reads == prev.reads and st.opens == prev.opens),
    // The environment never writes or starts.
    (inp.op == "update" or inp.op == "delete" or inp.op == "race" or inp.op == "tamper" or
     inp.op == "crash" or inp.op == "reopen" or inp.op == "release")
      implies (st.writes == prev.writes and st.starts == prev.starts),
    // Head changes and deletion are refused while the writer is held.
    (prev.writer and (inp.op == "update" or inp.op == "delete")) implies
      (not(acc) and st.hSeq == prev.hSeq and st.live == prev.live and st.auth == prev.auth),
    // The committed tuple is the selected copy and never changes.
    st.jHas implies
      (st.jAuth == st.sAuth and st.jSeq == st.sSeq and st.jRev == st.sRev and
       st.jInst == st.sInst and st.jMagic == 1),
    prev.jHas implies
      (st.jHas and st.jAuth == prev.jAuth and st.jSeq == prev.jSeq and
       st.jRev == prev.jRev and st.jInst == prev.jInst),
    // Commit needs a staged and selected tuple.
    st.jHas implies cnt(hist, "commit") == 1,
    // Staging and committing happen only while this process still owns the
    // writer, the shared pin and the open handle, so a release, failed or
    // not, ends the selection before any file or journal write.
    (acc and (inp.op == "stage" or inp.op == "publish" or inp.op == "lose_reply")) implies
      (prev.writer and prev.pin and prev.open and prev.relCalls == 0),
    // A failed release means the commit, if any, came first: no launch
    // readiness and no writer or pin remain.
    st.relBad implies (not(st.writer) and not(st.pin) and not(st.open)),
    // Every launch issued the committed tuple with nothing held.
    st.iHas implies
      (st.jHas and st.iAuth == st.jAuth and st.iSeq == st.jSeq and
       st.iRev == st.jRev and st.iInst == st.jInst),
    st.starts > 0 implies (st.iHas and not(st.lHeld)),
    // An accepted issue saw intact files and a ready process.
    (inp.op == "issue" and acc) implies
      (prev.opened and not(held(prev)) and not(prev.relBad) and filesMatch(prev)),
    // Launch readiness never survives a failed release or a lost reply.
    st.relBad implies not(st.opened),
    st.phase == "unknown" implies not(st.opened),
    // A tombstone or a newer head never moves the committed tuple.
    (st.jHas and st.starts > 0) implies (st.iSeq == st.jSeq and st.iRev == st.jRev),
  }

  // ---------------------------------------------------------------------
  // Directed runs. Each is a deterministic witness with recorded inputs.
  // ---------------------------------------------------------------------

  // select, stage, publish, release, issue, then a newer head cannot
  // redirect the second issue
  run happy_run =
    initWith(2).then(act(mk("select")))
      .expect(acc and st.writer and st.pin and st.open and st.reads == 1 and st.sSeq == 1)
      .then(act(mk("stage")))
      .expect(acc and st.phase == "staged" and st.writes == 4 and not(st.jHas))
      .then(act(mk("publish")))
      .expect(acc and st.jHas and st.jRev == 10 and st.jInst == 20 and st.writes == 5 and held(st))
      .then(act(mk("release")))
      .expect(acc and not(held(st)) and st.relCalls == 1 and st.opened)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and st.iSeq == 1 and st.iRev == 10 and not(st.lHeld))
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .expect(acc and st.hSeq == 2 and st.hRev == 11)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 2 and st.iSeq == 1 and st.iRev == 10 and st.iInst == 20 and st.reads == 1)

  // kill after the first step, update the head to v2, resume in a fresh
  // process from the journal without reading the catalog
  run v2_resume_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("release"))).then(act(mk("issue")))
      .then(act(mk("crash")))
      .expect(acc and st.phase == "crashed" and not(st.opened) and st.starts == 1)
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .expect(acc and st.hSeq == 2 and st.hRev == 11 and st.hInst == 21)
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.reads == 1 and st.opens == 1)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 2 and st.iSeq == 1 and st.iRev == 10 and st.iInst == 20 and st.reads == 1)

  // update, then delete the updated head to a tombstone, then resume v1
  run tombstone_resume_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("release"))).then(act(mk("issue"))).then(act(mk("crash")))
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .then(act(mk("delete")))
      .expect(acc and not(st.live) and st.hSeq == 2)
      .then(act(mk("delete")))
      .expect(not(acc) and reason == "missing")
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.reads == 1)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 2 and st.iSeq == 1 and st.iRev == 10 and st.reads == 1)

  // delete the pinned v1 head directly, then resume
  run delete_v1_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("release"))).then(act(mk("issue"))).then(act(mk("crash")))
      .then(act(mk("delete")))
      .expect(acc and not(st.live) and st.hSeq == 1)
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.reads == 1)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 2 and st.iSeq == 1 and st.iRev == 10)

  // stale, missing, tombstone, wrong authority, wrong rights and a rival
  // writer all refuse before any resource, file or write
  run stale_select_run =
    initWith(2)
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .expect(acc and st.hSeq == 2)
      .then(act(mk("select")))
      .expect(not(acc) and reason == "conflict" and not(held(st)) and st.reads == 0 and st.writes == 0)
      .then(act({ ...mk("select"), seq: 3 }))
      .expect(not(acc) and reason == "missing" and st.reads == 0)
      .then(act({ ...mk("select"), seq: 2, a: 2 }))
      .expect(not(acc) and reason == "missing" and st.reads == 0)
      .then(act({ ...mk("select"), seq: 2, rights: false }))
      .expect(not(acc) and reason == "unauthorized" and st.reads == 0)
      .then(act({ ...mk("race"), target: "on" }))
      .then(act({ ...mk("select"), seq: 2 }))
      .expect(not(acc) and reason == "busy" and not(held(st)) and st.reads == 0)
      .then(act({ ...mk("update"), rev: 12, inst: 22 }))
      .expect(not(acc) and reason == "busy" and st.hSeq == 2)
      .then(act({ ...mk("race"), target: "off" }))
      .then(act(mk("delete")))
      .then(act({ ...mk("select"), seq: 2 }))
      .expect(not(acc) and reason == "missing" and st.reads == 0 and st.writes == 0)
      .then(act({ ...mk("update"), rev: 13, inst: 23 }))
      .expect(not(acc) and reason == "missing")

  // the same bytes under another authority are another key
  run authority_run =
    initWith(2)
      .then(act({ ...mk("update"), target: "authority", a: 2, seq: 1, rev: 10, inst: 20 }))
      .expect(acc and st.auth == 2 and st.hSeq == 1 and st.hRev == 10)
      .then(act(mk("select")))
      .expect(not(acc) and reason == "missing" and st.reads == 0)
      .then(act({ ...mk("select"), a: 2 }))
      .expect(acc and st.sAuth == 2 and st.reads == 1)
      .then(act(mk("stage"))).then(act(mk("publish"))).then(act(mk("release")))
      .then(act(mk("issue")))
      .expect(acc and st.iAuth == 2 and st.starts == 1)

  // update and delete are busy while the writer is held and succeed after
  // release, without redirecting the committed tuple
  run race_run =
    initWith(2).then(act(mk("select")))
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .expect(not(acc) and reason == "busy" and st.hSeq == 1)
      .then(act(mk("delete")))
      .expect(not(acc) and reason == "busy" and st.live)
      .then(act({ ...mk("race"), target: "on" }))
      .expect(not(acc) and reason == "busy" and not(st.rival))
      .then(act(mk("stage"))).then(act(mk("publish")))
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .expect(not(acc) and reason == "busy" and st.hSeq == 1)
      .then(act(mk("release")))
      .then(act({ ...mk("update"), rev: 11, inst: 21 }))
      .expect(acc and st.hSeq == 2)
      .then(act(mk("delete")))
      .expect(acc and not(st.live))
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and st.iSeq == 1 and st.iRev == 10)

  // a denied admission stages nothing, commits nothing and still releases
  run denied_stage_run =
    initWith(2).then(act(mk("select")))
      .then(act({ ...mk("stage"), adm: false }))
      .expect(not(acc) and reason == "denied" and st.phase == "refused" and st.writes == 0 and held(st))
      .then(act(mk("publish")))
      .expect(not(acc) and reason == "order" and not(st.jHas))
      .then(act(mk("release")))
      .expect(acc and not(held(st)) and st.relCalls == 1 and not(st.opened))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "no_run" and st.starts == 0 and st.writes == 0)

  // failure before the rename leaves staged files and no committed tuple
  run publish_pre_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage")))
      .then(act({ ...mk("publish"), outcome: "pre" }))
      .expect(not(acc) and reason == "io" and not(st.jHas) and st.writes == 4 and held(st))
      .then(act(mk("release")))
      .expect(acc and st.relCalls == 1 and not(st.opened))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "no_run")
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "no_run" and st.starts == 0)

  // stale owner at the publication boundary commits nothing
  run publish_stale_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage")))
      .then(act({ ...mk("publish"), ownerOk: false }))
      .expect(not(acc) and reason == "stale_owner" and not(st.jHas) and st.writes == 4)
      .then(act(mk("release")))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "no_run" and st.starts == 0)

  // an acknowledgement lost after the durable commit poisons the host
  // process. Only a fresh reopen may continue, never a blind retry.
  run lose_reply_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage")))
      .then(act(mk("lose_reply")))
      .expect(acc and st.jHas and st.phase == "unknown" and not(st.opened) and st.writes == 5)
      .then(act(mk("publish")))
      .expect(not(acc) and reason == "order" and st.writes == 5)
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "catalog_held" and st.starts == 0)
      .then(act(mk("release")))
      .expect(acc and not(held(st)) and not(st.opened))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "not_opened" and st.starts == 0)
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.reads == 1 and st.writes == 5 and
              st.phase == "committed" and safe)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and st.iSeq == 1 and safe)

  // a cut after the commit and before release resumes from history only
  run crash_after_commit_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("crash")))
      .expect(acc and st.jHas and not(held(st)) and st.relCalls == 0 and not(st.opened))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "not_opened" and st.starts == 0)
      .then(act(mk("reopen")))
      .expect(acc and st.opened and st.reads == 1)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and st.writes == 6)

  // a cut before the rename leaves no run to resume
  run crash_before_publish_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage")))
      .then(act(mk("crash")))
      .expect(acc and not(st.jHas) and not(held(st)) and st.writes == 4)
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "no_run")
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "no_run" and st.starts == 0)

  // a failed release keeps the commit and refuses launch, never retries
  // and a fresh process still resumes the committed run
  run release_failure_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act({ ...mk("release"), outcome: "fail" }))
      .expect(not(acc) and reason == "release_failed" and st.relBad and st.jHas and
              not(held(st)) and not(st.opened) and st.relCalls == 1)
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "release_failed" and st.starts == 0)
      .then(act(mk("release")))
      .expect(not(acc) and reason == "no_catalog" and st.relCalls == 1)
      .then(act(mk("reopen")))
      .expect(acc and st.opened and not(st.relBad) and st.reads == 1)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and st.iSeq == 1)

  // Minimized form of the seed 0x4443 defect: after a failed release before
  // staging, neither stage nor publish may reach the files or the journal,
  // because the writer and the pin are gone.
  run release_before_stage_run =
    initWith(2).then(act(mk("select")))
      .then(act({ ...mk("release"), outcome: "fail" }))
      .expect(not(acc) and reason == "release_failed" and st.relBad and not(held(st)) and
              st.phase == "selected" and st.relCalls == 1)
      .then(act(mk("stage")))
      .expect(not(acc) and reason == "no_catalog" and st.phase == "selected" and not(st.fOk) and
              st.writes == 0 and not(held(st)))
      .then(act(mk("publish")))
      .expect(not(acc) and reason == "order" and not(st.jHas) and st.writes == 0)
      .then(act(mk("lose_reply")))
      .expect(not(acc) and reason == "order" and not(st.jHas) and st.writes == 0)
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "no_run" and st.starts == 0 and st.relBad)

  // A clean release after staging likewise ends the selection: the staged
  // files stay uncommitted and a commit is refused for the missing catalog.
  run release_after_stage_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage")))
      .then(act(mk("release")))
      .expect(acc and not(held(st)) and st.phase == "staged" and st.writes == 4 and st.relCalls == 1)
      .then(act(mk("publish")))
      .expect(not(acc) and reason == "no_catalog" and not(st.jHas) and st.writes == 4 and st.phase == "staged")
      .then(act(mk("lose_reply")))
      .expect(not(acc) and reason == "no_catalog" and not(st.jHas) and st.writes == 4)
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "no_run")
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "no_run" and st.starts == 0 and st.writes == 4)

  // issue before release is refused
  run issue_before_release_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "catalog_held" and st.starts == 0 and st.writes == 5)
      .then(act(mk("release")))
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and not(st.lHeld))

  // every retained private coordinate alone blocks reopen and, changed
  // between hydration and launch, blocks issue
  run tamper_run =
    initWith(2).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("release"))).then(act(mk("crash")))
      .then(act({ ...mk("tamper"), target: "auth", a: 2 }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_mismatch" and not(st.opened))
      .then(act({ ...mk("tamper"), target: "restore" }))
      .then(act({ ...mk("tamper"), target: "seq", seq: 2 }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_mismatch")
      .then(act({ ...mk("tamper"), target: "restore" }))
      .then(act({ ...mk("tamper"), target: "rev", rev: 11 }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_mismatch")
      .then(act({ ...mk("tamper"), target: "restore" }))
      .then(act({ ...mk("tamper"), target: "inst", inst: 21 }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_mismatch")
      .then(act({ ...mk("tamper"), target: "restore" }))
      .then(act({ ...mk("tamper"), target: "magic", a: 2 }))
      .then(act(mk("reopen")))
      .expect(not(acc) and reason == "pin_mismatch" and st.starts == 0)
      .then(act({ ...mk("tamper"), target: "restore" }))
      .then(act(mk("reopen")))
      .expect(acc and st.opened)
      .then(act({ ...mk("tamper"), target: "inst", inst: 21 }))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "pin_mismatch" and st.starts == 0)
      .then(act({ ...mk("tamper"), target: "restore" }))
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1 and st.reads == 1 and st.iInst == 20)

  // denied grant, stale authority, stale owner and an exhausted budget
  run denied_issue_run =
    initWith(1).then(act(mk("select"))).then(act(mk("stage"))).then(act(mk("publish")))
      .then(act(mk("release"))).then(act(mk("crash")))
      .then(act({ ...mk("reopen"), adm: false }))
      .expect(not(acc) and reason == "denied" and not(st.opened))
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "not_opened" and st.starts == 0)
      .then(act(mk("reopen")))
      .then(act({ ...mk("issue"), fresh: false }))
      .expect(not(acc) and reason == "stale_authority" and st.starts == 0)
      .then(act({ ...mk("issue"), ownerOk: false }))
      .expect(not(acc) and reason == "stale_owner" and st.starts == 0)
      .then(act(mk("issue")))
      .expect(acc and st.starts == 1)
      .then(act(mk("issue")))
      .expect(not(acc) and reason == "budget" and st.starts == 1)
}
