// Finite private return custody. E = L -> X (kind 2, slot 60, cap 5869).
// D = X -> Y (kind 1, slot 61, cap 4808). X has one birth in both roles.
// A and B are equality classes, with independent process, object, pipe
// and value coordinates. No numeric PID/fd or payload is an identity.
module delivery_custody {
  type Stimulus = {
    op: str, edge: str, actor: str, handle: str, source: str, cause: str,
    shape: str, site: str, selection: str, progress: str, target: str
  }
  type Tag = (str, str, str)
  type Cell = (str, str, str)
  type Store = Tag -> Cell
  type Test = { tag: Tag, values: Set[str], positive: bool }
  type Edit = { tag: Tag, mode: str, value: Cell }
  type Case = {
    votes: List[Test], edits: List[Edit], audit: List[Test], post: List[Test], result: str
  }
  type Request = { input: Stimulus, offered: List[Test], cases: List[Case] }
  type Lane = { edge: str, parent: str, child: str, slot: str, occupied: str }
  type Proof = { tag: Tag, row: Cell, error: bool }

  pure val n = "none"
  pure val yes = "yes"
  pure val skipped = "skipped"
  pure val ok = "ok"
  pure val absent = "absent"
  pure val refused = "refused"
  pure val unavailable = "unavailable"
  pure val E = { edge: "E", parent: "L", child: "X", slot: "slot60", occupied: "occupied60" }
  pure val D = { edge: "D", parent: "X", child: "Y", slot: "slot61", occupied: "occupied61" }
  pure val lanes = [E, D]
  pure val owners = ["L", "X", "Y"]
  pure val handles = ["R", "W", "T", "C"]
  pure val generations = ["A", "B"]
  pure val statuses = ["zero", "nonzero", "signal"]
  pure val shapes = ["one", "maximum", "prefix", "extra", "malformed", "other-kind", "foreign-valid"]
  pure val bounds = { E: { kind: 2, slot: 60, cap: 5869 }, D: { kind: 1, slot: 61, cap: 4808 },
    log: 67108864, line: 4194304, candidate: 16384, ioSeconds: 1 }
  pure def g(tagField: str): Tag = ("global", n, tagField)
  pure def own(actor: str, tagField: str): Tag = (actor, n, tagField)
  pure def ed(e: Lane, tagField: str): Tag = (e.edge, n, tagField)
  pure def h(e: Lane, handle: str, tagField: str): Tag = (e.edge, handle, tagField)
  pure def cell(value: str): Cell = (value, n, n)
  pure def stim(op: str, e: str, actor: str, site: str): Stimulus = {
    op: op, edge: e, actor: actor, handle: n, source: n, cause: n,
    shape: n, site: site, selection: n, progress: n, target: n
  }
  pure def cut(op: str, e: Lane, actor: str): Stimulus = stim(op, e.edge, actor, op)
  pure def lone(op: str, actor: str): Stimulus = stim(op, n, actor, op)
  pure def inValues(k: Tag, values: Set[str]): Test = { tag: k, values: values, positive: true }
  pure def is(k: Tag, v: str): Test = inValues(k, Set(v))
  pure def isnt(k: Tag, v: str): Test = { tag: k, values: Set(v), positive: false }
  pure def neg(p: Test): Test = p.with("positive", not(p.positive))
  pure def holds(row: Cell, p: Test): bool = p.values.contains(row._1) == p.positive
  pure def tests(s: Store, ps: List[Test]): bool =
    ps.indices().forall(i => holds(s.get(ps[i].tag), ps[i]))
  pure def writeEdit(k: Tag, v: str): Edit = { tag: k, mode: "put", value: cell(v) }
  pure def bump(k: Tag): Edit = { tag: k, mode: "bump", value: cell(n) }
  pure def tick(v: str): str = if (v == "0") "1" else "2"
  pure def update(old: Cell, a: Edit): Cell =
    if (a.mode == "first" and old._1 != n) old
    else if (a.mode == "bump") cell(tick(old._1))
    else a.value
  pure def applyEdits(s: Store, es: List[Edit]): Store =
    es.foldl(s, (old, a) => old.put(a.tag, update(old.get(a.tag), a)))
  pure def at(actor: str, site: str): List[Test] =
    [is(own(actor, "cut"), site), is(own(actor, "failed"), n), is(own(actor, "stopping"), n)]
  pure def advance(actor: str, nextCut: str): Edit = writeEdit(own(actor, "cut"), nextCut)
  pure def markFailure(i: Stimulus, cause: str): List[Edit] = [
    writeEdit(g("veto"), yes), writeEdit(own(i.actor, "failed"), yes),
    { tag: g("firstFailure"), mode: "first", value: ("failed", i.site, cause) }
  ]
  pure def branch(votes: List[Test], edits: List[Edit], audit: List[Test], result: str): Case =
    { votes: votes, edits: edits, audit: audit, post: [], result: result }
  pure def fixed(i: Stimulus, offered: List[Test], edits: List[Edit], outcome: str): Request =
    { input: i, offered: offered, cases: [branch([], edits, [], outcome)] }
  pure def failureRequest(i: Stimulus, offered: List[Test], edits: List[Edit], outcome: str): Request =
    fixed(i, offered, edits.concat(markFailure(i, i.cause))
      .concat(if (outcome == unavailable) [writeEdit(g("unavailable"), yes)] else [])
      .concat(if (i.cause == "cleanupError" or i.cause == "closeError" or i.cause == "closeInterrupted")
        [writeEdit(g("cleanupError"), yes)] else []), outcome)

  // The complement is partitioned by the first false vote in declaration order.
  // Instrument only after resolving the effect vocabulary, including errors.
  pure def guarded(i: Stimulus, offered: List[Test], votes: List[(str, Test)],
                   edits: List[Edit], deletion: str): Request = {
    val active = votes.select(pair => pair._1 == n or pair._1 != deletion)
    val checks = active.foldl([], (ps, pair) => ps.append(pair._2))
    val alternatives = checks.foldl({ prefix: [], rows: [] }, (out, check) => {
      val denial = branch(out.prefix.append(neg(check)),
        markFailure(i, if (i.cause == n) "checkError" else i.cause), [], refused)
      { prefix: out.prefix.append(check), rows: out.rows.append(denial) }
    }).rows
    // Build in index order: the ordering of a set cannot be used as a priority.
    { input: i, offered: offered,
      cases: [branch(checks, edits, [], ok)].concat(alternatives) }
  }
  pure def ordinary(i: Stimulus, offered: List[Test], ps: List[Test], es: List[Edit]): Request =
    guarded(i, offered, ps.foldl([], (vs, p) => vs.append((n, p))), es, n)
  pure def live(e: Lane, ref: str): List[Test] =
    [is(h(e, ref, "life"), "owned"), is(h(e, ref, "number"), "original")]
  pure def flagged(e: Lane, ref: str, flag: str): Test = is(h(e, ref, flag), yes)
  pure def acquire(e: Lane, ref: str, nb: str, clo: str): List[Edit] = [
    writeEdit(h(e, ref, "life"), "owned"), writeEdit(h(e, ref, "number"), "original"),
    writeEdit(h(e, ref, "nonblocking"), nb), writeEdit(h(e, ref, "cloexec"), clo)
  ]
  pure def closeRef(e: Lane, ref: str, cause: str): List[Edit] = [
    writeEdit(h(e, ref, "life"), if (cause == n) "released" else "close-uncertain"),
    writeEdit(h(e, ref, "number"), if (cause == n) "free" else "original"),
    writeEdit(h(e, ref, "nonblocking"), n), writeEdit(h(e, ref, "cloexec"), n),
    writeEdit(h(e, ref, "attempted"), yes),
    writeEdit(h(e, ref, "closePhase"), if (cause == n) "settled" else "uncertain")
  ]
  pure def closeAudit(e: Lane, ref: str): List[Test] =
    live(e, ref).append(is(h(e, ref, "attempted"), n))
  pure def closeRows(e: Lane, i: Stimulus, offered: List[Test], afterClose: List[Edit]): List[Request] = {
    val ref = i.handle
    val canClose = closeAudit(e, ref)
    [n, "closeError", "closeInterrupted"].foldl([], (rows, cause) => {
      val j = i.with("cause", cause)
      val es = closeRef(e, ref, cause).concat(afterClose)
      val result = if (cause == n) ok else refused
      val extra = if (cause == n) [] else markFailure(j, cause).append(writeEdit(g("cleanupError"), yes))
      rows.append(fixed(j, offered.concat(canClose), es.concat(extra), result))
    })
  }
  pure def probe(i: Stimulus, offered: List[Test], pin: Tag, occupied: str, nextCut: str): List[Request] = [
    fixed(i, offered.append(is(pin, n)), [writeEdit(pin, "free"), advance(i.actor, nextCut)], absent),
    failureRequest(i.with("cause", occupied), offered.append(is(pin, n)), [writeEdit(pin, "occupied")], refused),
    failureRequest(i.with("cause", "probeError"), offered.append(is(pin, n)), [writeEdit(pin, "error")], refused)
  ]
  // Each fault uses the exact named fact as target. These lists are the
  // closed subcheck alphabet for those cuts, in observation order.
  pure val freezeLFacts = ["selector", "approvalIdentity", "approvalBytes", "HEAD", "preparedPair",
    "tools", "drivers", "commandOutput", "commandIdentity", "commandDigest", "WORK",
    "evidenceDirectory", "icon"]
  pure val freezeXFacts = ["sourceIdentity", "toolchainIdentity", "toolchainPath",
    "sourceBefore", "toolchainBefore", "appleManifest", "argv"]
  pure val measureFacts = ["command", "wrapper", "runPath", "callerRunIds", "pidGroup", "fiveHeldFds",
    "configuration", "icon", "emaki", "hako-sqlite", "http-tls", "soko", "sidecarA", "sidecarB"]
  pure val finishFacts = ["journey", "tallies", "finishObservations", "finalChecks", "runClose",
    "executableClose", "marker", "recordsEmit"]
  pure val deliveryJoinFacts = ["deliveryPid", "group", "heldIds", "toolchainPath", "command", "WORK"]
  pure val launchJoinFacts = ["approved", "exported", "measured", "command", "WORK", "sidecars", "log"]
  pure val afterFacts = ["sourceName", "toolchainName", "sourceAfter", "toolchainAfter"]
  pure val logFacts = ["heldLog", "namedLog", "drain", "sync", "close", "readback",
    "sidecarA", "sidecarB", "sha256", "logCap", "lineCap"]
  pure def factFaults(i: Stimulus, offered: List[Test], facts: List[str], causes: List[str],
                      edits: List[Edit]): List[Request] =
    facts.foldl([], (allRows, fact) => causes.foldl(allRows, (rows, cause) =>
      rows.append(failureRequest(i.with("cause", cause).with("target", fact)
        .with("source", if (cause == "mismatch") "B" else i.source),
        offered, if (cause == "lostContainment") edits.append(writeEdit(g("containment"), "lost")) else edits,
        if (cause == "readerUnavailable" or cause == "lostContainment") unavailable else refused))))
  pure def facts(i: Stimulus, offered: List[Test], ps: List[Test], es: List[Edit],
                 names: List[str], alternatives: List[str]): List[Request] =
    [ordinary(i, offered, ps, es)].concat(factFaults(i, offered, names, alternatives, []))

  pure def entryRows(): List[Request] = {
    val routeInput = lone("select", "L")
    val freeze = lone("freezeL", "L").with("source", "A")
    ["armed", "legacy", "uncontrolled"].foldl([], (rows, route) =>
      rows.append(fixed(routeInput.with("selection", route), at("L", "select").concat([is(g("route"), n), is(g("matches"), "0"), is(g("veto"), n)]),
        [writeEdit(g("route"), route), advance("L", if (route == "legacy") "terminal" else "entry60")]
          .concat(if (route == "legacy") [writeEdit(g("disposition"), "legacy")] else []), ok)))
    .concat(probe(lone("entryProbe", "L").with("site", "entry60").with("target", "slot60"),
      at("L", "entry60"), g("entry60"), "occupied60", "entry61"))
    .concat(probe(lone("entryProbe", "L").with("site", "entry61").with("target", "slot61"),
      at("L", "entry61"), g("entry61"), "occupied61", "freezeL"))
    .concat(facts(freeze, at("L", "freezeL"), [is(g("entry60"), "free"), is(g("entry61"), "free"),
      is(g("approval"), n)], [writeEdit(g("approval"), "A"), writeEdit(own("L", "inputs"), yes),
      advance("L", "setupProbe")], freezeLFacts, ["mismatch", "checkError"]))
  }

  pure def allocationRows(e: Lane): List[Request] = {
    val p = e.parent
    val allocate = cut("allocate", e, p)
    val acquired = acquire(e, "R", n, yes).concat(acquire(e, "W", n, yes))
    val allocationAudit = [is(h(e, "R", "life"), n), is(h(e, "W", "life"), n),
      is(h(e, "R", "number"), "free"), is(h(e, "W", "number"), "free"), is(ed(e, "setup"), "free")]
    val allocation = [fixed(allocate, at(p, "allocate").concat(allocationAudit),
      acquired.append(advance(p, "configure")), ok)]
      .concat(["limit", "pipeError", "interruptedBefore"].foldl([], (rows, cause) =>
        rows.append(failureRequest(allocate.with("cause", cause).with("target", "pipe/before"),
          at(p, "allocate"), [], refused))))
      .append(failureRequest(allocate.with("cause", "interruptedAfter").with("target", "pipe/after"),
        at(p, "allocate").concat(allocationAudit), acquired, refused))
      .concat(["R", "W"].foldl([], (rows, ref) =>
        ["slot60", "slot61"].foldl(rows, (rs, slot) => rs.append(failureRequest(
          allocate.with("cause", "reservedEnd").with("handle", ref).with("target", slot),
          at(p, "allocate").concat(allocationAudit), acquired.append(writeEdit(h(e, ref, "landing"), slot)), refused)))))
    val configured = [writeEdit(h(e, "R", "nonblocking"), yes), writeEdit(h(e, "W", "nonblocking"), yes)]
    val configure = cut("configure", e, p)
    val cfg = [ordinary(configure, at(p, "configure"), live(e, "R").concat(live(e, "W")),
      configured.append(advance(p, "lift")))]
      .concat(["R", "W"].foldl([], (rows, ref) =>
        ["setNonblocking", "verifyNonblocking", "verifyCloexec"].foldl(rows, (rs, target) =>
          rs.append(failureRequest(configure.with("cause", "flagsError").with("handle", ref).with("target", target),
            at(p, "configure").concat(live(e, "R")).concat(live(e, "W")), if (ref == "W" and target == "setNonblocking") [configured[0]]
              else if (ref == "W") configured else if (target == "setNonblocking") [] else [configured[0]],
            refused)))))
    val lift = cut("lift", e, p).with("handle", "T")
    val lifted = acquire(e, "T", yes, yes)
    val liftSource = live(e, "W").concat([is(ed(e, "setup"), "free"),
      is(h(e, "T", "life"), n), is(h(e, "T", "number"), "free")])
    val liftRows = [ordinary(lift, at(p, "lift"), liftSource,
        lifted.append(advance(p, "dropW")))]
      .concat(["liftError", "limit", "interruptedBefore"].foldl([], (rows, cause) =>
        rows.append(failureRequest(lift.with("cause", cause).with("target", "duplicate/before"),
          at(p, "lift"), [], refused))))
      .append(failureRequest(lift.with("cause", "wrongLift").with("target", "duplicate/differentNumber"),
        at(p, "lift").concat(liftSource), lifted.append(writeEdit(h(e, "T", "landing"), "differentNumber")), refused))
      .append(failureRequest(lift.with("cause", "interruptedAfter").with("target", "duplicate/after"),
        at(p, "lift").concat(liftSource), lifted, refused))
    probe(cut("setupProbe", e, p).with("target", e.slot), at(p, "setupProbe"),
      ed(e, "setup"), e.occupied, "allocate")
      .concat(allocation).concat(cfg).concat(liftRows)
      .concat(closeRows(e, cut("dropW", e, p).with("handle", "W"), at(p, "dropW"), [advance(p, "spawn")]))
  }

  pure def spawnRows(e: Lane): List[Request] = {
    val p = e.parent
    val c = e.child
    val i = cut("spawn", e, p).with("source", "A").with("handle", "T")
    val offered = at(p, "spawn")
    val custody = live(e, "R").concat(live(e, "T")).concat([
      is(h(e, "C", "life"), n), is(h(e, "C", "number"), "free"),
      flagged(e, "R", "cloexec"), flagged(e, "T", "cloexec"),
      is(h(e, "T", "landing"), n), is(h(e, "W", "life"), "released"),
      is(ed(e, "childState"), n), is(ed(e, "spawnCount"), "0")])
    val created = acquire(e, "C", yes, n).concat([
      writeEdit(ed(e, "creator"), "A"), writeEdit(ed(e, "childBirth"), "A"),
      writeEdit(ed(e, "popen"), "A"), writeEdit(ed(e, "pipe"), "A"),
      writeEdit(ed(e, "spawnPass"), "sole"), writeEdit(ed(e, "groupBirth"), "A"), bump(ed(e, "spawnCount")),
      writeEdit(ed(e, "childState"), "registered"), writeEdit(ed(e, "drainDebt"), yes), writeEdit(ed(e, "transferDebt"), yes),
      advance(c, "adopt"), advance(p, "wait")])
    val samples = ["childBirth", "childGroup", "childParent", "physicalInterpreter", "argv", "env", "cwd", "log"]
    List(ordinary(i, offered, custody, created))
      .concat(["spawnError", "interruptedBefore"].foldl([], (rows, cause) => rows.append(
        failureRequest(i.with("cause", cause).with("source", n).with("target", "creation/before"), offered, [], refused))))
      .append(fixed(i.with("cause", "interruptedAfter").with("target", "creation/after"),
        offered.concat(custody), created.concat(markFailure(i, "interruptedAfter")), refused))
      .concat(samples.foldl([], (rows, target) => {
        val bad = i.with("cause", if (target == "childBirth") "changedBirth" else
          if (target == "childGroup") "changedGroup" else if (target == "childParent") "wrongParent" else "checkError")
          .with("source", "B").with("target", target)
        rows.append(fixed(bad, offered.concat(custody), created
          .append(writeEdit(ed(e, "spawnSample"), "B")).concat(markFailure(bad, bad.cause)), refused))
      }))
      .concat(closeRows(e, cut("dropT", e, p).with("handle", "T"),
        [is(ed(e, "transferDebt"), yes), is(own(p, "dead"), n)], [writeEdit(ed(e, "transferDebt"), n)]))
  }

  pure def adoptionRows(e: Lane, deletion: str): List[Request] = {
    val c = e.child
    val i = cut("adopt", e, c).with("handle", "C").with("source", "A")
    val offered = at(c, "adopt")
    val adopt = [writeEdit(ed(e, "adopted"), yes), writeEdit(ed(e, "writerOrigin"), "A"),
      writeEdit(ed(e, "adoptParent"), "A"), advance(c, "execCheck")]
    val identityFaults = [
      ("badFlags", "writeOnly"), ("badFlags", "nonblocking"), ("badType", "fifo"),
      ("badScript", "script"), ("badScript", "physicalInterpreter"),
      ("badOperands", "operands"), ("badOperands", "environment"),
      ("wrongParent", "immediateParent"), ("wrongChild", "child"),
      ("wrongPipe", "writerOrigin"), ("changedBirth", "parentBirth"),
      ("changedGroup", "parentGroup"), ("changedGroup", "childGroup")]
    val exec = cut("execCheck", e, c).with("handle", "C")
    val protection = flagged(e, "C", "cloexec")
    val execConditions = live(e, "C").append(is(ed(e, "adopted"), yes))
    val dispatch = [writeEdit(ed(e, "execProtected"), yes),
      advance(c, if (e.edge == "E") "freezeX" else "measure")]
    val execRow = guarded(exec, at(c, "execCheck"),
      execConditions.foldl([("Cloexec", protection)], (vs, test) => vs.append((n, test))),
      dispatch, deletion)
    [ordinary(i, offered, live(e, "C"), adopt.append(writeEdit(h(e, "C", "cloexec"), yes))),
     fixed(i.with("cause", "missingCloexec").with("target", "verifyCloexec"),
       offered.concat(live(e, "C")), adopt, ok),
     fixed(i.with("cause", "missing").with("source", n).with("target", e.slot),
       offered.concat(live(e, "C")), [
         writeEdit(h(e, "C", "life"), "released"), writeEdit(h(e, "C", "number"), "free"),
         writeEdit(h(e, "C", "nonblocking"), n), writeEdit(h(e, "C", "cloexec"), n),
         advance(c, "exit")], absent),
     execRow,
     failureRequest(exec.with("cause", "onward").with("target", "passSet"),
       at(c, "execCheck"), [writeEdit(ed(e, "onwardAttempt"), yes)], refused)]
    .concat(identityFaults.foldl([], (rows, pair) => rows.append(failureRequest(
      i.with("cause", pair._1).with("source", "B").with("target", pair._2), offered,
      [writeEdit(ed(e, if (pair._1 == "wrongPipe") "writerOrigin" else "adoptSample"), "B")], refused))))
  }

  pure def childFacts(): List[Request] =
    facts(lone("freezeX", "X").with("source", "A"), at("X", "freezeX"),
      [is(g("exportRoots"), n)], [
        writeEdit(g("exportRoots"), "A"), writeEdit(own("X", "inputs"), yes), advance("X", "setupProbe")],
      freezeXFacts, ["mismatch", "checkError"])
    .concat(facts(lone("measure", "Y").with("source", "A"), at("Y", "measure"),
      [is(g("measurement"), n)], [writeEdit(g("measurement"), "A"), writeEdit(own("Y", "inputs"), yes),
        advance("Y", "finishY")], measureFacts, ["mismatch", "checkError", "syncError"]))
    .concat(facts(lone("finishY", "Y").with("source", "A"), at("Y", "finishY"),
      [is(g("measurement"), "A")], [writeEdit(g("finishY"), yes), writeEdit(ed(D, "ready"), yes),
        writeEdit(own("Y", "inputs"), n), advance("Y", "parentCheck")], finishFacts,
      ["mismatch", "checkError", "cleanupError", "syncError"]))

  pure def writerRows(e: Lane): List[Request] = {
    val c = e.child
    val parent = cut("parentCheck", e, c).with("handle", "C").with("source", "A")
    val send = cut("send", e, c).with("handle", "C").with("source", "A")
    val canSend = live(e, "C").concat([flagged(e, "C", "cloexec"), is(ed(e, "adopted"), yes),
      is(ed(e, "writerOrigin"), "A"), is(ed(e, "parentSample"), "A"), is(ed(e, "ready"), yes),
      is(ed(e, "sendCount"), "0")])
    val readiness = if (e.edge == "D") [is(g("finishY"), yes)]
      else [is(ed(D, "joined"), yes), is(g("manifest"), yes), is(g("after"), yes),
        is(g("removedX"), yes), inValues(g("forwarded"), Set("A", "B"))]
    val attempt = [bump(ed(e, "sendCount")), advance(c, "dropC")]
    val faults = [("lostWriter", "before"), ("expired", "before"), ("expired", "after"),
      ("zeroWrite", "write"), ("shortWrite", "write"), ("wouldBlock", "write"),
      ("brokenPipe", "write"), ("interruptedIO", "write")]
    val close = closeRows(e, cut("dropC", e, c).with("handle", "C"), at(c, "dropC"), [advance(c, "exit")])
    val exitRows = statuses.foldl([], (rows, outcome) => rows.append(fixed(
      cut("exit", e, c).with("source", "A").with("target", outcome),
      at(c, "exit").append(is(ed(e, "kernelStatus"), n)).append(is(ed(e, "childState"), "registered")).append(is(ed(e, "spawnCount"), "1")),
      [writeEdit(ed(e, "childState"), "exited"), writeEdit(ed(e, "kernelStatus"), outcome), advance(c, "done")], ok)))
    List(ordinary(parent, at(c, "parentCheck"), live(e, "C"),
      [writeEdit(ed(e, "parentSample"), "A"), advance(c, "send")]))
      .concat([("wrongParent", "immediateParent"), ("changedBirth", "birth"),
        ("changedGroup", "group"), ("badScript", "physicalInterpreter")].foldl([], (rows, pair) =>
        rows.append(failureRequest(parent.with("cause", pair._1).with("source", "B").with("target", pair._2),
          at(c, "parentCheck"), [writeEdit(ed(e, "parentSample"), "B")], refused))))
      .concat(["one", "maximum"].foldl([], (rows, shape) => rows.append(
        ordinary(send.with("shape", shape), at(c, "send"), canSend.concat(readiness)
          .concat(if (e.edge == "D") [] else [is(g("forwarded"), "A")]),
          attempt.concat([writeEdit(ed(e, "fullWrite"), yes), writeEdit(ed(e, "stream"), shape),
            writeEdit(ed(e, "streamSource"), "A")])))))
      .concat(if (e.edge == "D") [] else [
        ordinary(send.with("shape", "foreign-valid"), at(c, "send"),
          canSend.concat(readiness).append(is(g("forwarded"), "B")),
          attempt.concat([writeEdit(ed(e, "fullWrite"), yes), writeEdit(ed(e, "stream"), "foreign-valid"),
            writeEdit(ed(e, "streamSource"), "B")]))])
      .concat(faults.foldl([], (rows, pair) => {
        val i = send.with("cause", pair._1).with("target", pair._2)
          .with("shape", if (pair._2 == "before") n else "one")
        val output = if (pair._2 == "before") []
          else attempt.concat(if (pair._1 == "shortWrite") [writeEdit(ed(e, "stream"), "prefix"), writeEdit(ed(e, "streamSource"), "A")]
            else if (pair._2 == "after") [writeEdit(ed(e, "fullWrite"), yes), writeEdit(ed(e, "stream"), "one"),
              writeEdit(ed(e, "streamSource"), "A")] else [])
        rows.append(fixed(i, at(c, "send").concat(canSend).concat(readiness),
          output.concat(markFailure(i, i.cause)), refused))
      }))
      .concat(close).concat(exitRows)
  }

  pure def waitRows(e: Lane): List[Request] = {
    val p = e.parent
    val i = cut("wait", e, p).with("source", "A")
    val offered = at(p, "wait").append(is(ed(e, "transferDebt"), n))
    val canReap = [is(ed(e, "status"), n), is(ed(e, "childState"), "exited"), is(ed(e, "popen"), "A"),
      is(ed(e, "reapCount"), "0"), is(ed(e, "spawnCount"), "1")]
    val reap = [bump(ed(e, "reapCount")), writeEdit(ed(e, "childState"), "reaped"),
      writeEdit(ed(e, "waited"), "A")]
    val group = cut("group", e, p).with("source", "A")
    // The target records actual returncode class and the independent
    // containment/group-lifetime observation. Wait alone cannot set drain.
    val groupOffer = at(p, "group")
    val groupAudit = [is(ed(e, "childState"), "reaped"), is(ed(e, "waited"), "A"),
      is(ed(e, "groupBirth"), "A"), is(ed(e, "reapCount"), "1")]
    statuses.foldl([], (rows, returned) => {
      val waitOffer = offered.concat(canReap).append(is(ed(e, "kernelStatus"), returned))
      val settleOffer = offered.concat([is(ed(e, "waitDebt"), yes), is(ed(e, "kernelStatus"), returned),
        is(ed(e, "reapCount"), "1"), is(ed(e, "status"), n)])
      rows.append(fixed(i.with("target", returned), waitOffer,
        reap.concat([writeEdit(ed(e, "status"), returned), advance(p, "group")]), ok))
      .append(fixed(i.with("cause", "waitGap").with("target", returned), waitOffer,
        reap.append(writeEdit(ed(e, "waitDebt"), yes)), skipped))
      .append(fixed(i.with("target", if (returned == "zero") "publish/zero"
          else if (returned == "nonzero") "publish/nonzero" else "publish/signal"), settleOffer,
        [writeEdit(ed(e, "waitDebt"), n), writeEdit(ed(e, "status"), returned), advance(p, "group")], ok))
      .append(fixed(group.with("target", if (returned == "zero") "zero/assured"
          else if (returned == "nonzero") "nonzero/assured" else "signal/assured"), groupOffer.append(is(ed(e, "status"), returned))
          .concat(groupAudit).append(isnt(g("containment"), "lost")),
        [writeEdit(ed(e, "drained"), yes), writeEdit(ed(e, "drainDebt"), n), writeEdit(g("containment"), "assured"),
          advance(p, if (returned == "zero") "read" else if (e.edge == "D") "manifest" else "exitChecks")]
          .concat(if (returned == "zero") [] else markFailure(group, returned)), if (returned == "zero") ok else refused))
    })
    .concat(["interruptedWait", "waitError"].foldl([], (rows, cause) => rows.append(failureRequest(
      i.with("cause", cause).with("target", "before"), offered.append(is(ed(e, "waitDebt"), n)),
      [], if (cause == "waitError") unavailable else refused))))
    .concat(["groupAlive", "reusedPid", "lostContainment"].foldl([], (rows, cause) => rows.append(failureRequest(
      group.with("cause", cause).with("source", if (cause == "reusedPid") "B" else "A").with("target", "groupLifetime"),
      groupOffer, [writeEdit(g("containment"), "lost")], unavailable))))
  }

  pure def consumed(e: Lane): List[Test] =
    [is(ed(e, "reapCount"), "1"), is(ed(e, "status"), "zero"), is(ed(e, "waited"), "A")]
  pure def readRow(e: Lane, i: Stimulus, offered: List[Test], first: bool, deletion: str): Request = {
    val generation = is(ed(e, "popen"), i.source)
    val actualWait = consumed(e)
    val liveReader = live(e, "R")
    val progress = if (i.progress == n) [] else [writeEdit(ed(e, "readProgress"), i.progress),
      writeEdit(ed(e, "readShape"), i.shape), writeEdit(ed(e, "receiveSource"), if (i.shape == "foreign-valid") "B" else "A")]
    val attempt = if (first) [bump(ed(e, "receiveCount")), writeEdit(ed(e, "receiveObject"), i.source)] else []
    val nextCut = if (i.progress == "partial") "read" else "eof"
    val failedIO = i.progress == "overflow" or i.cause == "readError" or i.cause == "wouldBlock"
      or i.cause == "interruptedIO" or (i.cause == "expired" and i.target == "after")
    val beforeIO = i.cause == "expired" and i.target == "before"
    val effects = if (beforeIO) markFailure(i, i.cause) else attempt.append(writeEdit(ed(e, "ioObserved"), yes)).concat(progress)
      .concat(if (failedIO) markFailure(i, if (i.cause == n) "badFrame" else i.cause)
        else [advance(e.parent, nextCut)])
    val selected = guarded(i, offered,
      [( "Origin", generation )].concat(actualWait.foldl([], (vs, test) => vs.append(("Wait", test))))
        .concat(liveReader.foldl([], (vs, test) => vs.append((n, test)))),
      effects, deletion)
    if (failedIO or beforeIO) selected.with("cases",
      [selected.cases[0].with("result", refused)].concat(selected.cases.slice(1, selected.cases.length())))
    else selected
  }

  pure def receiveRows(e: Lane, deletion: str): List[Request] = {
    val p = e.parent
    val i = cut("read", e, p).with("handle", "R").with("source", "A")
    val first = at(p, "read").append(is(ed(e, "receiveObject"), n)).append(is(ed(e, "receiveCount"), "0"))
    val continuation = at(p, "read").concat([is(ed(e, "receiveCount"), "1"), is(ed(e, "readProgress"), "partial")])
    val positives = shapes.foldl([], (rows, shape) => {
      val q = i.with("shape", shape).with("cause", if (shape == "foreign-valid") "substituted" else n)
      val progress = "complete"
      val source = if (shape == "foreign-valid") [] else [is(ed(e, "stream"), shape)]
      // Truncation is a receive-side corruption too, independent of a
      // successful writer. A short write itself cannot certify zero exit.
      val extent = if (shape == "one" or shape == "maximum") source else []
      rows.append(readRow(e, q.with("progress", progress), first.concat(extent), true, deletion))
        .append(readRow(e, q.with("progress", "partial"), first.concat(extent), true, deletion))
        .append(readRow(e, q.with("progress", progress), continuation.append(is(ed(e, "readShape"), shape)), false, deletion))
    })
    val receivedForeign = i.with("shape", "foreign-valid").with("progress", "complete")
    val forwardedForeign = if (e.edge == "D") [] else [
      readRow(e, receivedForeign, first.append(is(ed(e, "streamSource"), "B")), true, deletion)]
    val overflow = i.with("shape", "extra").with("progress", "overflow").with("target", "capPlusOne")
    val overflows = [readRow(e, overflow, first, true, deletion),
      readRow(e, overflow, continuation.append(is(ed(e, "readShape"), "extra")), false, deletion)]
    val errors = [("readError", "read"), ("interruptedIO", "read"), ("wouldBlock", "read"),
      ("expired", "before"), ("expired", "after")]
    val errorRows = errors.foldl([], (rows, pair) => {
      val q = i.with("cause", pair._1).with("target", pair._2)
      // The continuation has its own site. The pending extent is unchanged.
      rows.append(readRow(e, q, first, true, deletion)).append(readRow(e,
        q.with("site", "readContinuation"), continuation, false, deletion))
    })
    val challengeOrigin = ["one", "maximum"].foldl([], (rows, shape) =>
      rows.append(readRow(e, i.with("source", "B").with("cause", "wrongObject")
        .with("shape", shape).with("progress", "complete"), first.append(is(ed(e, "stream"), shape)), true, deletion)))
    val challengeWait = ["one", "maximum"].foldl([], (rows, shape) =>
      rows.append(readRow(e, i.with("site", "exit").with("shape", shape).with("progress", "complete"),
        at(p, "wait").concat(at(e.child, "exit")).concat([is(ed(e, "receiveObject"), n),
          is(ed(e, "receiveCount"), "0"), is(ed(e, "stream"), shape)]), true, deletion)))
    val eof = cut("eof", e, p).with("handle", "R")
    val eofOffer = at(p, "eof")
    val noWriters = [is(ed(e, "transferDebt"), n), isnt(ed(e, "stray"), "open"),
      isnt(h(e, "C", "life"), "owned")]
    val observedZero = [writeEdit(ed(e, "eof"), yes), writeEdit(ed(e, "frameGate"), "real")]
    val accepted = [writeEdit(ed(e, "streamAccepted"), yes), advance(p, "decode")]
    // Zero comes from the scheduled syscall result. The exact-frame guard
    // has a separate vote. A stray affects that syscall, never local policy.
    val missing = guarded(eof.with("cause", "wouldBlock").with("target", "positiveRead"),
      eofOffer.concat([is(ed(e, "stray"), "open"), is(ed(e, "eof"), n)]),
      [("Eof", is(ed(e, "eof"), yes))],
      accepted.append(writeEdit(ed(e, "frameGate"), "withoutEOF")), deletion)
    val decode = cut("decode", e, p).with("handle", "R")
    val decoded = [("one", "A"), ("maximum", "A"), ("foreign-valid", "B")].foldl([], (rows, pair) =>
      rows.append(ordinary(decode.with("shape", pair._1), at(p, "decode").append(is(ed(e, "readShape"), pair._1)),
        [is(ed(e, "streamAccepted"), yes), is(ed(e, "receiveSource"), pair._2), is(ed(e, "decodedSource"), n)],
        [writeEdit(ed(e, "decoded"), yes), writeEdit(ed(e, "decodedSource"), pair._2), advance(p, "dropR")])))
    val drop = cut("dropR", e, p).with("handle", "R")
    val published = generations.foldl([], (rows, source) => {
      val canPublish = closeAudit(e, "R").concat(consumed(e)).concat([
        is(ed(e, "decoded"), yes), is(ed(e, "decodedSource"), source),
        is(ed(e, "receiveObject"), "A"), is(ed(e, "pending"), n)])

      rows.append(fixed(drop, at(p, "dropR").concat(canPublish).concat([
        inValues(ed(e, "frameGate"), Set("real", "withoutEOF")), is(ed(e, "streamAccepted"), yes)]),
        closeRef(e, "R", n).concat([writeEdit(ed(e, "readerReleased"), yes), writeEdit(ed(e, "pending"), source),
          advance(p, if (e.edge == "E") "log" else "join")]), ok))
    })
    positives.concat(forwardedForeign).concat(overflows).concat(errorRows).concat(challengeOrigin).concat(challengeWait)
      .concat([
        fixed(eof.with("target", "positiveRead"), eofOffer.concat(noWriters).concat(live(e, "R")).concat(consumed(e)),
          observedZero.concat(accepted), ok),
        missing,
        failureRequest(eof.with("cause", "missingEOF").with("target", "positiveRead"), eofOffer, [], refused),
        fixed(eof.with("site", "read").with("target", "positiveRead"), first.concat(noWriters)
          .append(is(ed(e, "stream"), n)).append(is(ed(e, "popen"), "A")).concat(consumed(e)).concat(live(e, "R")),
          observedZero.concat(accepted).concat([bump(ed(e, "receiveCount")), writeEdit(ed(e, "receiveObject"), "A"),
            writeEdit(ed(e, "readShape"), "empty")]), ok)
      ])
      .concat(decoded)
      .concat(["empty", "prefix", "extra", "malformed", "other-kind"].foldl([], (rows, shape) =>
        rows.append(failureRequest(decode.with("cause", "badFrame").with("shape", shape).with("target", "exactFrame"),
          at(p, "decode").append(is(ed(e, "readShape"), shape)), [], refused))))
      .concat(published)
      .concat(closeRows(e, drop, at(p, "dropR"), []).select(row => row.input.cause != n))
  }

  pure def joinRows(e: Lane): List[Request] = {
    val p = e.parent
    val offered = at(p, "join")
    val i = cut("join", e, p).with("source", "A")
    val original = if (e.edge == "D") [is(g("measurement"), "A"), is(g("exportRoots"), "A")]
      else [is(g("approval"), "A"), is(g("log"), "A"), inValues(g("forwarded"), Set("A", "B"))]
    val local = consumed(e).concat(original).concat([
      is(ed(e, "decoded"), yes), is(ed(e, "readerReleased"), yes), is(ed(e, "joinedSource"), n), is(ed(e, "joinCount"), "0")])
    val effects = [bump(ed(e, "joinCount")), writeEdit(ed(e, "joined"), yes), writeEdit(ed(e, "joinedSource"), "A"),
      writeEdit(ed(e, "pending"), n), advance(p, if (e.edge == "D") "manifest" else "exitChecks")]
    val names = if (e.edge == "D") deliveryJoinFacts else launchJoinFacts
    // A valid substituted record is decoded before this owner compares its
    // independently retained facts. No read guard tests the wire value class.
    [ordinary(i, offered.append(is(ed(e, "pending"), "A")), local, effects),
     ordinary(i.with("source", "B").with("target", "locallyEqual"),
       offered.append(is(ed(e, "pending"), "B")), local,
       effects.replaceAt(2, writeEdit(ed(e, "joinedSource"), "B"))),
     failureRequest(i.with("source", "B").with("cause", "substituted").with("target", "heldFacts"),
       offered.append(is(ed(e, "pending"), "B")), [], refused)]
       .concat(factFaults(i, offered, names, ["mismatch", "checkError"], []))
  }

  pure def postRows(): List[Request] = {
    val dStatus = ed(D, "status")
    val xManifest = [is(ed(D, "drained"), yes), is(g("exportRoots"), "A"), is(g("manifest"), n)]
    val m = lone("manifest", "X").with("source", "A")
    val mOffer = at("X", "manifest").concat(xManifest)
    // A pending transport error cannot suppress actual-status postchecks.
    val mUnwind = [is(own("X", "failed"), yes)].concat(xManifest)
    val removeX = lone("removeX", "X")
    val safeX = [is(g("forwarded"), n), is(ed(D, "drained"), yes), is(ed(D, "joined"), yes), is(g("after"), yes),
      is(g("manifest"), yes), isnt(g("containment"), "lost")]
    val closeProof = [is(g("stack"), yes), is(ed(E, "drained"), yes), isnt(g("containment"), "lost")]
    [fixed(m, mOffer, [writeEdit(g("manifest"), yes), advance("X", "after")], ok),
     fixed(m.with("target", "cleanup/zero"), mUnwind.append(is(dStatus, "zero")),
       [writeEdit(g("manifest"), yes)], ok),
     fixed(m.with("target", "cleanup/nonzero"), mUnwind.append(is(dStatus, "nonzero")),
       [writeEdit(g("manifest"), yes)], ok),
     fixed(lone("after", "X").with("source", "A").with("target", "cleanup/zero"),
       [is(own("X", "failed"), yes), inValues(g("manifest"), Set(yes, "failed")), is(g("after"), n), is(dStatus, "zero"),
         is(ed(D, "drained"), yes)], [writeEdit(g("after"), yes)], ok)]
    .concat(factFaults(m, mOffer, ["appleManifest"], ["mismatch", "checkError"], [writeEdit(g("manifest"), "failed")]))
    .concat(facts(lone("after", "X").with("source", "A"), at("X", "after"),
      [is(dStatus, "zero"), is(g("manifest"), yes)], [writeEdit(g("after"), yes), advance("X", "removeX")],
      afterFacts, []))
    .concat(factFaults(lone("after", "X").with("source", "A"), at("X", "after"),
      afterFacts, ["mismatch", "checkError"], [writeEdit(g("after"), "failed")]))
    .concat(generations.foldl([], (rows, source) => {
      val operand = safeX.append(is(ed(D, "joinedSource"), source))
      rows.append(ordinary(if (source == "A") removeX else removeX.with("source", "B"),
        at("X", "removeX").append(is(ed(D, "joinedSource"), source)), operand,
        [writeEdit(g("removedX"), yes), writeEdit(own("X", "inputs"), n), writeEdit(g("forwarded"), source),
          writeEdit(ed(E, "ready"), yes), advance("X", "parentCheck")]))
    }))
    .concat(factFaults(removeX, at("X", "removeX"), ["heldCloses", "temporaryDirectory"],
      ["cleanupError", "checkError"], []))
    .concat(facts(lone("log", "L").with("source", "A"), at("L", "log"),
      [is(ed(E, "drained"), yes), is(g("log"), n)], [writeEdit(g("log"), "A"), writeEdit(g("logDrain"), yes),
        advance("L", "join")], logFacts, ["mismatch", "checkError", "syncError", "closeError"]))
    .concat(facts(lone("exitChecks", "L"), at("L", "exitChecks"),
      [], [writeEdit(g("exitChecks"), yes), advance("L", "stack")],
      ["exitHead", "aliases", "signal", "heldInputs"], ["mismatch", "checkError"]))
    .concat(facts(lone("stack", "L"), at("L", "stack"), [is(g("exitChecks"), yes)],
      [writeEdit(g("stack"), yes), advance("L", "removeL")],
      ["rechecks", "releaseOrder"], ["cleanupError", "checkError", "closeError", "closeInterrupted"]))
    .concat(facts(lone("removeL", "L"), at("L", "removeL"), closeProof,
      [writeEdit(g("removedL"), yes), writeEdit(own("L", "inputs"), n), advance("L", "retain")],
      ["scratch", "exportScratch", "bin"], ["cleanupError", "checkError"]))
    .concat(facts(lone("retain", "L").with("source", "A"), at("L", "retain"),
      [is(g("removedL"), yes), is(ed(E, "joined"), yes)],
      [writeEdit(g("retained"), "A"), writeEdit(g("retention"), yes), advance("L", "receipt")],
      ["exclusive", "writes", "sync", "close", "readback", "candidateCap"],
      ["mismatch", "checkError", "syncError", "closeError"]))
    .concat(facts(lone("receipt", "L"), at("L", "receipt"),
      [is(g("retained"), "A")], [writeEdit(g("receipt"), yes), advance("L", "outer")],
      ["receipt", "logs"], ["incomplete", "mismatch", "checkError"]))
    .concat(facts(lone("outer", "L"), at("L", "outer"), [],
      [writeEdit(g("outer"), yes), advance("L", "pins")], ["exit"], ["nonzero", "signal", "checkError"]))
    .concat(facts(lone("pins", "L").with("source", "A"), at("L", "pins"),
      [is(g("outer"), yes), is(g("retained"), "A")], [writeEdit(g("pins"), yes), advance("L", "reader")],
      ["coordinatorPins", "teardown"], ["mismatch", "checkError", "lostContainment"]))
    .concat(facts(lone("reader", "L"), at("L", "reader"), [is(g("pins"), yes)],
      [writeEdit(g("reader"), yes), advance("L", "decide")], ["LOG", "ANCHORS"],
      ["readerRefusal", "readerUnavailable", "mismatch", "checkError"]))
  }

  pure def referencesGone(e: Lane): List[Test] =
    handles.foldl([], (ps, ref) => ps.append(isnt(h(e, ref, "life"), "owned")))
  pure def confirmed(e: Lane): List[Test] =
    [isnt(ed(e, "childState"), "registered"), isnt(ed(e, "childState"), "exited"),
      isnt(ed(e, "childState"), "unknown"), is(ed(e, "drainDebt"), n), is(ed(e, "transferDebt"), n), is(ed(e, "waitDebt"), n)]
  pure def noDebt(): List[Test] =
    lanes.foldl(owners.foldl([], (ps, actor) => ps.append(is(own(actor, "inputs"), n))),
      (ps, e) => ps.concat(confirmed(e)).concat(referencesGone(e)))
  pure def certain(): List[Test] =
    lanes.foldl([isnt(g("containment"), "lost"), is(g("cleanupError"), n)], (ps, e) =>
      handles.foldl(ps, (qs, ref) => qs.append(inValues(h(e, ref, "life"), Set(n, "owned", "released")))))
  pure def finish(i: Stimulus, disposition: str): List[Edit] =
    [writeEdit(g("disposition"), disposition), advance(i.actor, "terminal")]
  pure def eligibleEdge(e: Lane): List[Test] =
    ["creator", "childBirth", "popen", "pipe", "writerOrigin", "adoptParent",
      "parentSample", "waited", "receiveObject", "receiveSource", "decodedSource",
      "groupBirth", "joinedSource"].foldl([], (ps, tagField) => ps.append(is(ed(e, tagField), "A")))
    .concat(["adopted", "execProtected", "ready", "fullWrite", "eof", "decoded",
      "readerReleased", "joined", "drained"].foldl([], (ps, tagField) => ps.append(is(ed(e, tagField), yes))))
    .concat(["spawnCount", "sendCount", "reapCount", "receiveCount", "joinCount"].foldl([],
      (ps, tagField) => ps.append(is(ed(e, tagField), "1"))))
    .concat([is(ed(e, "spawnPass"), "sole"), is(ed(e, "status"), "zero"),
      is(ed(e, "stray"), n), is(ed(e, "onwardAttempt"), n), is(ed(e, "spawnSample"), n),
      is(ed(e, "pending"), n), is(ed(e, "streamSource"), "A"), is(ed(e, "setup"), "free"),
      is(ed(e, "childState"), "reaped"), is(ed(e, "kernelStatus"), "zero"),
      is(ed(e, "readProgress"), "complete"), is(ed(e, "streamAccepted"), yes),
      inValues(ed(e, "readShape"), Set("one", "maximum")), is(ed(e, "frameGate"), "real")])
    .concat(handles.foldl([], (ps, ref) => ps.append(is(h(e, ref, "attempted"), yes))
      .append(is(h(e, ref, "life"), "released"))))

  pure def decisionRows(deletion: str): List[Request] = {
    val i = lone("decide", "L")
    val offer = [is(own("L", "cut"), "decide"), is(g("disposition"), "pending")]
    val prior = ["finishY", "manifest", "after", "removedX", "logDrain", "exitChecks", "stack",
      "removedL", "retention", "receipt", "outer", "pins", "reader"].foldl([],
      (ps, tagField) => ps.append(is(g(tagField), yes)))
    val facts = ["approval", "exportRoots", "measurement", "forwarded", "log", "retained"].foldl(
      prior, (ps, tagField) => ps.append(is(g(tagField), "A")))
    val prerequisites = facts.concat(eligibleEdge(E)).concat(eligibleEdge(D))
      .concat(noDebt()).concat(certain()).append(is(g("unavailable"), n))
      .concat([is(g("entry60"), "free"), is(g("entry61"), "free"), is(g("route"), "armed"), is(g("containment"), "assured"), is(g("matches"), "0")])
    val vetoAudit = owners.foldl([is(g("veto"), n)], (ps, actor) => ps.append(is(own(actor, "cancelled"), n)))
    val selection = guarded(i, offer,
      vetoAudit.foldl([], (vs, p) => vs.append(("Veto", p)))
        .concat(prerequisites.foldl([], (vs, p) => vs.append((n, p)))),
      finish(i, "match").append(bump(g("matches"))), deletion)
    val reject = selection.cases.slice(1, selection.cases.length()).foldl([], (rows, row) =>
      rows.append(row.with("edits", row.edits.append(advance("L", "unwind")))))
    List(selection.with("cases", [selection.cases[0]].concat(reject)))
  }

  pure def causesAt(site: str): List[(str, str)] =
    if (site == "decide") [("cancelled", "decision/before")]
    else [("cancelled", "signal"), ("death", "process"), ("lostContainment", "boundary")]
  pure def processLost(e: Lane, refs: List[str]): List[Edit] =
    refs.foldl([], (es, ref) => es.concat([
      writeEdit(h(e, ref, "life"), "process-lost"), writeEdit(h(e, ref, "nonblocking"), n),
      writeEdit(h(e, ref, "cloexec"), n)]))
  pure val launchCuts = ["select", "entry60", "entry61", "freezeL", "setupProbe", "allocate", "configure",
    "lift", "dropW", "spawn", "wait", "group", "read", "eof", "decode", "dropR", "log", "join",
    "exitChecks", "stack", "removeL", "retain", "receipt", "outer", "pins", "reader", "decide", "unwind"]
  pure val exportCuts = ["adopt", "execCheck", "freezeX", "setupProbe", "allocate", "configure",
    "lift", "dropW", "spawn", "wait", "group", "read", "eof", "decode", "dropR", "join",
    "manifest", "after", "removeX", "parentCheck", "send", "dropC", "exit"]
  pure val deliveryCuts = ["adopt", "execCheck", "measure", "finishY", "parentCheck", "send", "dropC", "exit"]

  pure def boundaryRows(): List[Request] =
    owners.foldl([], (rows, actor) => {
      val sites = if (actor == "L") launchCuts else if (actor == "X") exportCuts else deliveryCuts
      sites.foldl(rows, (out, site) =>
        causesAt(site).foldl(out, (rs, pair) => {
          val op = if (pair._1 == "cancelled") "cancel" else if (pair._1 == "death") "die" else "lose"
          val input = stim(op, n, actor, site).with("cause", pair._1).with("target", pair._2)
          val offered = [is(own(actor, "cut"), site), is(own(actor, "dead"), n)]
          val edits = if (op == "cancel") [writeEdit(own(actor, "cancelled"), yes)]
            else if (op == "die") [writeEdit(own(actor, "dead"), yes), writeEdit(g("containment"), "lost")]
            else [writeEdit(g("containment"), "lost")]
          rs.append(failureRequest(input, offered, edits, if (op == "cancel") refused else unavailable))
        }))
    })

  pure def interferenceRows(e: Lane): List[Request] = {
    val p = e.parent
    val c = e.child
    val sent = [is(ed(e, "sendCount"), "1")]
    val leak = stim("leak", e.edge, c, "dropC").with("handle", "C").with("source", "B")
    val leaks = [
      fixed(leak.with("cause", "strayOpen").with("target", "writer"),
        at(c, "dropC").concat(sent).append(is(ed(e, "stray"), n)),
        [writeEdit(ed(e, "stray"), "open")], ok),
      fixed(leak.with("cause", "strayGone").with("target", "writer"),
        [is(ed(e, "stray"), "open"), is(own(c, "cut"), "dropC")],
        [writeEdit(ed(e, "stray"), "gone")], ok)]
    val reused = handles.foldl([], (rows, ref) => {
      val actor = if (ref == "C") c else p
      val i = stim("reuse", e.edge, actor, "release").with("handle", ref)
        .with("source", "B").with("cause", "reusedNumber").with("target", "number")
      val stale = i.with("op", "repeat").with("cause", "staleUse")
      rows.append(fixed(i, [is(h(e, ref, "life"), "released"), is(h(e, ref, "number"), "free")],
        [writeEdit(h(e, ref, "number"), "replacement")], ok))
      .append(failureRequest(stale, [is(h(e, ref, "number"), "replacement")], [], refused))
    })
    val repeats = [("spawn", "spawnCount"), ("send", "sendCount"), ("wait", "reapCount"),
      ("read", "receiveCount"), ("join", "joinCount")].foldl([], (rows, pair) => rows.append(failureRequest(
        stim("repeat", e.edge, if (pair._1 == "send") c else p, pair._1)
          .with("cause", "duplicate").with("source", "A"),
        [is(ed(e, pair._2), "1")], [], refused)))
    leaks.concat(reused).concat(repeats)
  }

  pure def cleanupRows(e: Lane): List[Request] = {
    val p = e.parent
    val c = e.child
    val failed = [is(own(p, "failed"), yes), is(own(p, "dead"), n)]
    val stop = stim("stop", e.edge, p, "unwind").with("source", "A")
      .with("target", if (e.edge == "E") "TERM" else "KILL")
    val stopAudit = [is(ed(e, "childState"), "registered"), is(ed(e, "popen"), "A"),
      is(ed(e, "groupBirth"), "A"), is(ed(e, "stopSent"), n), isnt(g("containment"), "lost")]
    val delivered = stim("cancel", e.edge, c, "unwind").with("source", "A")
      .with("cause", "cancelled").with("target", if (e.edge == "E") "delivered/TERM" else "delivered/KILL")
    // Sending a signal does not freeze the child before delivery.
    val stopRows = [fixed(stop, failed.concat(stopAudit),
      [writeEdit(ed(e, "stopSent"), yes)], ok),
      failureRequest(delivered, [is(ed(e, "stopSent"), yes), is(ed(e, "childState"), "registered"),
        is(own(c, "stopping"), n), is(own(c, "dead"), n)],
        [writeEdit(own(c, "cancelled"), yes), writeEdit(own(c, "stopping"), yes)], refused)]
    val dying = owners.foldl([], (rows, actor) => {
      val refs = if (actor == p) ["R", "W", "T"] else if (actor == c) ["C"] else []
      refs.foldl(rows, (rs, ref) => rs.append(fixed(
        stim("release", e.edge, actor, "unwind").with("handle", ref).with("cause", "death").with("target", "processLost"),
        [is(own(actor, "dead"), yes), is(h(e, ref, "life"), "owned")],
        processLost(e, [ref]), unavailable)))
    })
    val releases = handles.foldl([], (rows, ref) => {
      val actor = if (ref == "C") c else p
      val i = stim("release", e.edge, actor, "unwind").with("handle", ref)
      val offered = [is(own(actor, "failed"), yes), is(own(actor, "dead"), n)]
      // T has its dedicated post-registration close independently of cursor.
      val withoutTransfer = if (ref == "T") [is(ed(e, "transferDebt"), n)] else []
      rows.concat(closeRows(e, i, offered.concat(withoutTransfer), []))
    })
    // A surviving exporter must finish its own nested unwind first.
    // With no delivery spawn there are no status-dependent postchecks.
    val settled = if (e.edge == "D") [[]] else {
      val released = referencesGone(D).append(is(ed(D, "drainDebt"), n))
      [released.append(is(ed(D, "spawnCount"), "0")),
       released.concat([is(ed(D, "spawnCount"), "1"), is(ed(D, "drained"), yes),
         is(ed(D, "childState"), "reaped"), is(ed(D, "waitDebt"), n),
         isnt(g("manifest"), n), isnt(g("after"), n)])]
    }
    val interruptedExit = ["failed", "stopping"].foldl([], (rows, why) => settled.foldl(rows, (out, obligations) => out.append(fixed(
      cut("exit", e, c).with("site", "unwind").with("source", "A")
        .with("target", if (why == "stopping") "cleanup/signal" else "cleanup/nonzero"),
      [is(ed(e, "kernelStatus"), n), is(own(c, "inputs"), n), is(own(c, why), yes), is(own(c, "dead"), n), is(ed(e, "childState"), "registered")]
        .concat(obligations).concat(if (c == "X") [is(ed(D, "pending"), n)] else [])
        .concat(if (why == "stopping") [is(own(c, "cancelled"), yes)] else [])
        .concat(if (why == "failed") [is(own(c, "stopping"), n)] else [])
        .append(isnt(h(e, "C", "life"), "owned")).append(is(ed(e, "spawnCount"), "1")), [
          writeEdit(ed(e, "childState"), "exited"), writeEdit(ed(e, "kernelStatus"), if (why == "stopping") "signal" else "nonzero"),
          advance(c, "done")], ok))))
    val actual = [is(ed(e, "popen"), "A"), is(ed(e, "spawnCount"), "1")]
    val wait = stim("reap", e.edge, p, "unwind").with("source", "A")
    val reaps = statuses.foldl([], (rows, outcome) => {
      val kernel = [is(ed(e, "childState"), "exited"), is(ed(e, "reapCount"), "0")]
      val publication = [is(ed(e, "waitDebt"), yes), is(ed(e, "reapCount"), "1")]
      val es = [writeEdit(ed(e, "waited"), "A"), writeEdit(ed(e, "status"), outcome), writeEdit(ed(e, "waitDebt"), n)]
      val common = failed.append(is(ed(e, "status"), n)).concat(actual).append(is(ed(e, "transferDebt"), n)).append(is(ed(e, "kernelStatus"), outcome))
      rows.append(fixed(wait.with("target", outcome), common.concat(kernel),
        es.concat([writeEdit(ed(e, "childState"), "reaped"), bump(ed(e, "reapCount"))]), ok))
      .append(fixed(wait.with("cause", "waitGap").with("target", outcome), common.concat(kernel),
        [writeEdit(ed(e, "waited"), "A"), writeEdit(ed(e, "childState"), "reaped"), writeEdit(ed(e, "waitDebt"), yes),
          bump(ed(e, "reapCount"))], skipped))
      .append(fixed(wait.with("target", if (outcome == "zero") "publish/zero" else
        if (outcome == "nonzero") "publish/nonzero" else "publish/signal"),
        common.concat(publication), es, ok))
    })
    val drain = stim("drain", e.edge, p, "unwind").with("source", "A").with("target", "assured")
    val drainAudit = [is(ed(e, "childState"), "reaped"), is(ed(e, "waited"), "A"), is(ed(e, "reapCount"), "1"),
      is(ed(e, "groupBirth"), "A"), isnt(g("containment"), "lost")]
    val drains = [fixed(drain, failed.concat(drainAudit)
       .concat([is(ed(e, "drained"), n), is(ed(e, "waitDebt"), n)]),
       [writeEdit(ed(e, "drained"), yes), writeEdit(ed(e, "drainDebt"), n), writeEdit(g("containment"), "assured")], ok)]
    val unknown = [failureRequest(stim("reap", e.edge, p, "unwind").with("source", "B")
      .with("cause", "waitError").with("target", "ownerUnavailable"),
      failed.append(is(g("containment"), "lost")).append(is(ed(e, "childState"), "registered")),
      [writeEdit(ed(e, "childState"), "unknown")], unavailable)]
    stopRows.concat(dying).concat(releases).concat(interruptedExit).concat(reaps).concat(drains).concat(unknown)
  }

  pure def cleanupGlobal(): List[Request] = {
    val closeInputs = owners.foldl([], (rows, actor) => {
      val i = stim("release", n, actor, "unwind").with("target", "protectedInputs")
      val base = [is(own(actor, "failed"), yes), is(own(actor, "dead"), n),
        is(own(actor, "inputs"), yes), isnt(g("containment"), "lost")]
      val edge = if (actor == "L") E else D
      val post = if (actor != "X") []
        else [inValues(g("manifest"), Set(yes, "failed", "skipped")),
          inValues(g("after"), Set(yes, "failed", "skipped"))]
      val settled = base.append(is(ed(edge, "drainDebt"), n))
      val normal = if (actor == "Y")
        [fixed(i, base, [writeEdit(own(actor, "inputs"), n)], ok)]
      else [
        fixed(i, settled.append(is(ed(edge, "spawnCount"), "0")), [writeEdit(own(actor, "inputs"), n)], ok),
        fixed(i, settled.append(is(ed(edge, "spawnCount"), "1")).concat(post).append(is(ed(edge, "drained"), yes)),
          [writeEdit(own(actor, "inputs"), n)], ok)]
      rows.concat(normal)
    })
    val skipPost = statuses.foldl([], (rows, outcome) => {
      val offer = [is(own("X", "failed"), yes), is(ed(D, "status"), outcome),
        is(ed(D, "drained"), yes)]
      if (outcome == "zero") rows else rows.append(fixed(
        stim("after", n, "X", "unwind").with("target", outcome), offer.append(is(g("after"), n)),
        [writeEdit(g("after"), "skipped")], "skipped"))
    }).append(fixed(stim("manifest", n, "X", "unwind").with("target", "signal"),
      [is(own("X", "failed"), yes), is(ed(D, "status"), "signal"), is(g("manifest"), n)],
      [writeEdit(g("manifest"), "skipped")], "skipped"))
    val discard = lanes.foldl([], (rows, e) => rows.append(fixed(
      stim("discard", e.edge, e.parent, "unwind").with("target", "pendingValue"),
      [is(own(e.parent, "failed"), yes), is(g("veto"), yes), isnt(ed(e, "pending"), n),
        isnt(own("L", "cut"), "decide")], [writeEdit(ed(e, "pending"), n)], ok)))
    val revoke = lanes.foldl([], (rows, e) => rows.append(fixed(
      stim("discard", e.edge, n, "unwind").with("target", "lostCustody"),
      [is(g("containment"), "lost"), isnt(ed(e, "pending"), n)],
      [writeEdit(ed(e, "pending"), n)], ok)))
    val settle = stim("decide", n, "L", "unwind")
    val seal = [is(g("matches"), "0"), is(g("veto"), yes), isnt(own("L", "cut"), "decide"),
      is(ed(E, "pending"), n), is(ed(D, "pending"), n)]
    val sealed = [isnt(g("disposition"), "pending")]
    closeInputs.concat(skipPost).concat(discard).concat(revoke)
      .concat([
        fixed(settle.with("target", "confirmed"), seal.concat(noDebt()).concat(certain()).append(is(g("unavailable"), n)),
          finish(settle, "refused"), refused),
        fixed(settle.with("target", "lost"), seal.append(is(g("containment"), "lost")),
          finish(settle, "unavailable"), unavailable),
        fixed(settle.with("target", "unavailable"), seal.concat(noDebt()).append(is(g("unavailable"), yes)),
          finish(settle, "unavailable"), unavailable),
        fixed(settle.with("target", "cleanupError"), seal.concat(noDebt()).append(is(g("cleanupError"), yes)),
          finish(settle, "unavailable"), unavailable),
        fixed(stim("idle", n, n, "terminal"), sealed, [], "skipped"),
        fixed(stim("decisionProbe", n, "L", "terminal"), sealed, [], ok)
      ])
  }

  // Independent contract. Only the stimulus and committed writes cross
  // this boundary. No offered conditions, votes or decision helper enter.
  pure def wrote(es: List[Edit], k: Tag): bool = es.indices().exists(j => es[j].tag == k)
  pure def assigns(es: List[Edit], k: Tag, v: str): bool =
    es.indices().exists(j => es[j].tag == k and es[j].value._1 == v)
  pure def valuesAt(tags: List[Tag], v: str): List[Test] =
    tags.foldl([], (ps, k) => ps.append(is(k, v)))
  pure def chain(e: Lane): List[Test] =
    ["pipe", "popen", "creator", "childBirth", "groupBirth", "adoptParent", "parentSample",
      "writerOrigin", "waited", "receiveSource", "receiveObject", "decodedSource", "joinedSource",
      "streamSource"].foldl([], (ps, f) => ps.append(is(ed(e, f), "A")))
    .concat(["execProtected", "adopted", "fullWrite", "ready", "drained", "decoded", "eof",
      "streamAccepted", "readerReleased", "joined"].foldl([], (ps, f) => ps.append(is(ed(e, f), yes))))
    .concat(["spawnCount", "reapCount", "sendCount", "receiveCount", "joinCount"].foldl([],
      (ps, f) => ps.append(is(ed(e, f), "1"))))
    .concat([is(ed(e, "childState"), "reaped"), is(ed(e, "status"), "zero"),
      is(ed(e, "kernelStatus"), "zero"), is(ed(e, "frameGate"), "real"),
      is(ed(e, "setup"), "free"), is(ed(e, "spawnPass"), "sole"),
      is(ed(e, "readProgress"), "complete"), inValues(ed(e, "readShape"), Set("maximum", "one")),
      is(ed(e, "stray"), n), is(ed(e, "onwardAttempt"), n), is(ed(e, "spawnSample"), n),
      is(ed(e, "pending"), n), is(ed(e, "streamSource"), "A"), is(ed(e, "setup"), "free"),
      is(ed(e, "childState"), "reaped"), is(ed(e, "kernelStatus"), "zero"),
      is(ed(e, "readProgress"), "complete"), is(ed(e, "streamAccepted"), yes),
      inValues(ed(e, "readShape"), Set("one", "maximum")), is(ed(e, "frameGate"), "real")])
    .concat(handles.foldl([], (ps, ref) => ps.append(is(h(e, ref, "attempted"), yes))
      .append(is(h(e, ref, "life"), "released"))))
    .concat(handles.foldl([], (ps, ref) => ps.concat([is(h(e, ref, "life"), "released"),
      is(h(e, ref, "attempted"), yes)])))
  pure val settledHistory = lanes.foldl(owners.foldl([], (ps, a) =>
    ps.append(is(own(a, "inputs"), n))), (ps, e) =>
      handles.foldl(ps.concat([is(ed(e, "waitDebt"), n), is(ed(e, "transferDebt"), n),
        is(ed(e, "drainDebt"), n), inValues(ed(e, "childState"), Set(n, "reaped"))]),
        (out, ref) => out.append(inValues(h(e, ref, "life"), Set(n, "released")))))
  pure val creditHistory = chain(D).concat(chain(E)).concat(settledHistory)
    .concat(valuesAt([g("approval"), g("measurement"), g("exportRoots"), g("forwarded"),
      g("retained"), g("log")], "A"))
    .concat(valuesAt([g("finishY"), g("after"), g("manifest"), g("removedX"), g("logDrain"),
      g("exitChecks"), g("stack"), g("removedL"), g("retention"), g("receipt"), g("outer"),
      g("pins"), g("reader")], yes))
    .concat([is(g("matches"), "1"), is(g("route"), "armed"), is(g("veto"), n),
      is(g("entry60"), "free"), is(g("entry61"), "free"), is(g("containment"), "assured"),
      is(g("cleanupError"), n), is(g("unavailable"), n), is(own("L", "cancelled"), n),
      is(own("X", "cancelled"), n), is(own("Y", "cancelled"), n)])
  pure def terminalHistory(d: str): List[Test] = {
    val empty = [is(ed(D, "pending"), n), is(ed(E, "pending"), n)]
    if (d == "pending") [is(g("matches"), "0")]
    else if (d == "match") empty.concat(creditHistory)
    else if (d == "legacy") [is(g("route"), "legacy"), is(g("veto"), n), is(g("matches"), "0")]
    else empty.concat([is(g("veto"), yes), is(g("matches"), "0")])
      .concat(if (d == "refused") settledHistory.concat([isnt(g("containment"), "lost"),
        is(g("cleanupError"), n), is(g("unavailable"), n)]) else [])
  }
  pure def originalHandle(e: Lane, ref: str): List[Test] =
    [is(h(e, ref, "life"), "owned"), is(h(e, ref, "number"), "original")]
  pure def priorZero(e: Lane): List[Test] =
    [is(ed(e, "waited"), "A"), is(ed(e, "status"), "zero"), is(ed(e, "reapCount"), "1")]

  // Clause-to-factor map. Each enabled clause contributes one literal
  // per evidence tag. post is checked on the successor, pre on the old row.
  type Clause = { name: str, pre: List[Test], post: List[Test] }
  pure def rule(name: str, pre: List[Test], post: List[Test]): Clause =
    { name: name, pre: pre, post: post }
  pure def coverage(i: Stimulus, es: List[Edit]): List[Clause] = {
    val e = if (i.edge == "E") E else D
    val ref = i.handle
    val close = assigns(es, h(e, ref, "attempted"), yes)
    val read = wrote(es, ed(e, "ioObserved")) or wrote(es, ed(e, "receiveCount")) or wrote(es, ed(e, "readProgress"))
    val publish = assigns(es, ed(e, "readerReleased"), yes)
    val value = if (assigns(es, ed(e, "pending"), "B")) "B" else "A"
    val send = wrote(es, ed(e, "sendCount"))
    val zero = priorZero(e)
    val d = es.foldl("pending", (v, a) => if (a.tag == g("disposition")) a.value._1 else v)
    val owner = if (i.actor == "X") E else D
    val acquisitions = handles.foldl([], (ps, name) =>
      if (assigns(es, h(e, name, "life"), "owned"))
        ps.concat([is(h(e, name, "life"), n), is(h(e, name, "number"), "free")]) else ps)
    val external = i.actor == n or i.target == "processLost" or i.site == "terminal"
      or (i.op == "decide" and i.site == "unwind")
    val running = if (external) [] else [is(own(i.actor, "dead"), n)]
      .concat(if (i.actor == "L") [] else [is(ed(owner, "childState"), "registered")])
    val failures = if (wrote(es, g("firstFailure"))) [is(g("veto"), yes), is(own(i.actor, "failed"), yes)] else []
    List(rule("actor", running, failures))
    .concat(if (d == "pending") [] else [rule("seal", [is(g("disposition"), "pending")],
      terminalHistory(d))])
    .concat(if (assigns(es, g("containment"), "lost") or i.cause == "lostContainment" or i.op == "die")
      [rule("loss", [], [is(g("containment"), "lost"), is(g("unavailable"), yes)])] else [])
    .concat(if (acquisitions.length() == 0) [] else [rule("acquire", acquisitions.concat(
      if (i.op == "spawn") [] else [is(ed(e, "setup"), "free")])
      .concat(if (i.op == "lift") originalHandle(e, "W") else []), [])])
    .concat(if (i.op == "configure" and (wrote(es, h(e, "R", "nonblocking"))
      or wrote(es, h(e, "W", "nonblocking"))))
      [rule("configure", originalHandle(e, "R").concat(originalHandle(e, "W")), [])] else [])
    .concat(if (wrote(es, ed(e, "adopted"))) [rule("adopt", originalHandle(e, "C"),
      [is(ed(e, "writerOrigin"), "A"), is(ed(e, "adoptParent"), "A")])] else [])
    .concat(if (assigns(es, ed(e, "parentSample"), "A"))
      [rule("parent", originalHandle(e, "C"), [])] else [])
    .concat(if (wrote(es, g("approval"))) [rule("freeze", [is(g("entry60"), "free"),
      is(g("entry61"), "free")], [is(g("approval"), "A")])] else [])
    .concat(if (wrote(es, g("finishY"))) [rule("finish", [is(g("measurement"), "A")],
      [is(ed(D, "ready"), yes), is(own("Y", "inputs"), n)])] else [])
    .concat(if (wrote(es, g("log"))) [rule("log", [is(ed(E, "drained"), yes)],
      [is(g("logDrain"), yes), is(g("log"), "A")])] else [])
    .concat(if (wrote(es, g("retained"))) [rule("retain", [is(g("removedL"), yes),
      is(ed(E, "joined"), yes)], [is(g("retained"), "A"), is(g("retention"), yes)])] else [])
    .concat(if (close) [rule("invalidate", originalHandle(e, ref).append(is(h(e, ref, "attempted"), n)),
      [is(h(e, ref, "life"), if (i.cause == n) "released" else "close-uncertain"),
       is(h(e, ref, "nonblocking"), n), is(h(e, ref, "cloexec"), n)])] else [])
    .concat(if (wrote(es, ed(e, "spawnCount"))) [rule("soleTransfer",
      originalHandle(e, "T").concat(originalHandle(e, "R")).concat([
        is(h(e, "T", "cloexec"), yes), is(h(e, "R", "cloexec"), yes),
        is(h(e, "W", "life"), "released"), is(h(e, "T", "landing"), n), is(ed(e, "childState"), n)]),
      [is(ed(e, "spawnPass"), "sole"), is(ed(e, "popen"), "A"), is(ed(e, "childState"), "registered"),
       is(ed(e, "drainDebt"), yes), is(ed(e, "transferDebt"), yes), is(h(e, "C", "life"), "owned")])] else [])
    .concat(if (wrote(es, ed(e, "execProtected"))) [rule("exec", originalHandle(e, "C")
      .concat([is(ed(e, "adopted"), yes), is(h(e, "C", "cloexec"), yes)]), [])] else [])
    .concat(if (send) [rule("send", originalHandle(e, "C").concat([is(ed(e, "ready"), yes),
      is(ed(e, "adopted"), yes), is(ed(e, "writerOrigin"), "A"), is(ed(e, "parentSample"), "A"),
      is(h(e, "C", "cloexec"), yes)]).concat(if (e.edge == "D") [is(g("finishY"), yes)]
        else [is(ed(D, "joined"), yes), is(g("manifest"), yes), is(g("after"), yes),
          is(g("removedX"), yes), inValues(g("forwarded"), Set("A", "B"))]), [])] else [])
    .concat(if (wrote(es, ed(e, "stopSent"))) [rule("signal", [is(ed(e, "stopSent"), n),
      is(ed(e, "childState"), "registered"), is(ed(e, "popen"), "A"), is(ed(e, "groupBirth"), "A"),
      isnt(g("containment"), "lost")], [])] else [])
    .concat(if (wrote(es, ed(e, "reapCount"))) [rule("reap", [is(ed(e, "spawnCount"), "1"),
      is(ed(e, "popen"), "A"), is(ed(e, "childState"), "exited"), is(ed(e, "transferDebt"), n)],
      [is(ed(e, "waited"), "A"), is(ed(e, "childState"), "reaped")])] else [])
    .concat(if (wrote(es, ed(e, "status"))) [rule("publication", [is(ed(e, "kernelStatus"),
      if (assigns(es, ed(e, "status"), "zero")) "zero"
      else if (assigns(es, ed(e, "status"), "signal")) "signal" else "nonzero")],
      [is(ed(e, "reapCount"), "1")])] else [])
    .concat(if (wrote(es, ed(e, "drained"))) [rule("drain", [isnt(g("containment"), "lost"),
      is(ed(e, "groupBirth"), "A"), is(ed(e, "waited"), "A"), is(ed(e, "reapCount"), "1"),
      is(ed(e, "childState"), "reaped")], [is(ed(e, "drainDebt"), n)])] else [])
    .concat(if (read) [rule("consume", zero.concat(originalHandle(e, "R"))
      .append(is(ed(e, "popen"), if (i.op == "eof") "A" else i.source)), [])] else [])
    .concat(if (wrote(es, ed(e, "streamAccepted"))) [rule("positiveZero",
      zero.concat(originalHandle(e, "R")), [is(ed(e, "eof"), yes), is(ed(e, "frameGate"), "real")])] else [])
    .concat(if (wrote(es, ed(e, "decoded"))) [rule("decode",
      [is(ed(e, "streamAccepted"), yes), is(ed(e, "readShape"), i.shape),
       is(ed(e, "receiveSource"), if (i.shape == "foreign-valid") "B" else "A")],
      [is(ed(e, "decodedSource"), if (i.shape == "foreign-valid") "B" else "A")])] else [])
    .concat(if (publish) [rule("publish", zero.concat([is(ed(e, "receiveObject"), "A"),
      is(ed(e, "decoded"), yes), is(ed(e, "decodedSource"), value), is(ed(e, "pending"), n),
      is(ed(e, "frameGate"), "real"), is(ed(e, "streamAccepted"), yes), is(own(e.parent, "failed"), n)]),
      [is(h(e, "R", "life"), "released"), is(ed(e, "pending"), value)])] else [])
    .concat(if (wrote(es, ed(e, "joinCount"))) [rule("spend", zero.concat([
      is(ed(e, "pending"), i.source), is(ed(e, "readerReleased"), yes), is(ed(e, "decoded"), yes)])
      .concat(if (e.edge == "D") [is(g("measurement"), "A"), is(g("exportRoots"), "A")]
        else [is(g("approval"), "A"), is(g("log"), "A"), inValues(g("forwarded"), Set("A", "B"))]),
      [is(ed(e, "pending"), n), is(ed(e, "joinedSource"), i.source), is(ed(e, "joined"), yes)])] else [])
    .concat(if (wrote(es, g("forwarded"))) [rule("forward", [is(ed(D, "drained"), yes),
      is(ed(D, "joined"), yes), is(g("manifest"), yes), is(g("after"), yes), is(g("forwarded"), n),
      is(ed(D, "joinedSource"), if (assigns(es, g("forwarded"), "A")) "A" else "B"),
      isnt(g("containment"), "lost")], [is(g("removedX"), yes), is(ed(E, "ready"), yes)])] else [])
    .concat(if (wrote(es, g("removedL"))) [rule("remove", [is(ed(E, "drained"), yes),
      is(g("stack"), yes), isnt(g("containment"), "lost")], [is(own("L", "inputs"), n)])] else [])
    .concat(if (i.target == "protectedInputs") [rule("release", [isnt(g("containment"), "lost"),
      is(own(i.actor, "inputs"), yes)].concat(if (i.actor == "Y") []
        else [is(ed(if (i.actor == "L") E else D, "drainDebt"), n)]), [is(own(i.actor, "inputs"), n)])] else [])
    .concat(if (i.op == "exit" and i.site == "unwind") [rule("exit", [is(own(i.actor, "inputs"), n),
      isnt(h(e, "C", "life"), "owned")].concat(if (i.actor == "Y") [] else
        [is(ed(D, "drainDebt"), n), is(ed(D, "pending"), n), isnt(h(D, "R", "life"), "owned"),
         isnt(h(D, "W", "life"), "owned"), isnt(h(D, "T", "life"), "owned")]), [])] else [])
  }

  pure def instrument(i: Stimulus, b: Case): Case = {
    val clauses = coverage(i, b.edits)
    b.with("audit", clauses.foldl([], (ps, c) => ps.concat(c.pre)))
      .with("post", clauses.foldl([], (ps, c) => ps.concat(c.post)))
  }
  // Closed dispatch table. A request is one fully populated input, an
  // applicability conjunction, and disjoint effect cases. Case votes are
  // over the old projection. Edits are the only writes. The effective label
  // includes the selected case and all its literal votes, independent of
  // result (e.g. a reap reported as interrupted still has a reap edit).
  pure def requests(deletion: str): List[Request] =
    lanes.foldl(entryRows().concat(childFacts()).concat(postRows())
      .concat(decisionRows(deletion)).concat(boundaryRows()).concat(cleanupGlobal()), (rows, e) =>
      rows.concat(allocationRows(e)).concat(spawnRows(e)).concat(adoptionRows(e, deletion))
        .concat(writerRows(e)).concat(waitRows(e)).concat(receiveRows(e, deletion))
        .concat(joinRows(e)).concat(interferenceRows(e)).concat(cleanupRows(e)))
  pure def table(deletion: str): List[Request] =
    requests(deletion).foldl([], (rs, r) => rs.append(r.with("cases",
      r.cases.foldl([], (bs, b) => bs.append(instrument(r.input, b))))))
  pure val ordinaryTable = table(n)
  pure def readTags(ps: List[Test]): Set[Tag] = ps.foldl(Set(), (ks, p) => ks.union(Set(p.tag)))
  pure def editTags(es: List[Edit]): Set[Tag] = es.foldl(Set(), (ks, a) => ks.union(Set(a.tag)))
  pure val tagSet = ordinaryTable.foldl(Set(), (ks, r) => r.cases.foldl(
    ks.union(readTags(r.offered)), (acc, b) => acc.union(readTags(b.votes))
      .union(readTags(b.audit)).union(readTags(b.post)).union(editTags(b.edits))))
  pure val countFields = Set("matches", "spawnCount", "sendCount", "reapCount", "receiveCount", "joinCount")
  pure def initialCell(k: Tag): Cell =
    if (k == own("L", "cut")) cell("select")
    else if (k == g("disposition")) cell("pending")
    else if (countFields.contains(k._3)) cell("0")
    else if (k._3 == "number") cell("free")
    else if (k == g("containment")) cell("pending")
    else cell(n)
  pure val initialStore = tagSet.mapBy(k => initialCell(k))

  type FullRow = { state: Store, last: Stimulus, result: str, violations: Set[(str, str)], dispatchError: bool }
  type Machine = Full(FullRow) | Local(Proof)
  var machine: Machine
  pure val initRow: FullRow = { state: initialStore, last: stim("init", n, n, n), result: "skipped",
    violations: Set(), dispatchError: false }
  pure val proofRoot = ("proof", n, "root")
  pure val proofError = ("proof", n, "error")
  pure val root: Proof = { tag: proofRoot, row: cell(n), error: false }
  val full = match machine { | Full(row) => row | Local(_) => initRow }
  val local = match machine { | Full(_) => root | Local(row) => row }

  // External bookkeeping observes death and loss. No process executes
  // those rows. All other child actions require that very live registration.
  pure def applicability(r: Request): List[Test] = {
    val i = r.input
    val active = r.offered.append(is(g("disposition"), "pending"))
    if (i.op == "idle" or i.op == "decisionProbe") r.offered
    else if (i.target == "processLost" or i.target == "lostCustody"
      or (i.op == "decide" and i.site == "unwind")) active
    else active.append(is(own(i.actor, "dead"), n)).concat(
      if (i.actor == "L") [] else [is(ed(if (i.actor == "X") E else D, "childState"), "registered")])
  }
  pure def supported(s: Store, r: Request): bool = tests(s, applicability(r))
  pure def options(s: Store, rows: List[Request]): Set[Stimulus] =
    rows.foldl(Set(), (choices, r) => if (supported(s, r)) choices.union(Set(r.input)) else choices)
  pure def chosen(s: Store, input: Stimulus, rows: List[Request]): List[Case] =
    rows.select(r => r.input == input and supported(s, r)).foldl([], (bs, r) =>
      bs.concat(r.cases.select(b => tests(s, b.votes))))
  pure def sameTag(k: Tag, ps: List[Test]): List[Test] = ps.select(p => p.tag == k)
  pure def eligible(k: Tag, v: Cell, ps: List[Test]): bool =
    sameTag(k, ps).foldl(true, (pass, p) => pass and holds(v, p))
  pure def localWrite(k: Tag, v: Cell, es: List[Edit]): Cell =
    es.select(e => e.tag == k).foldl(v, (row, e) => update(row, e))
  // The monitor evaluates its own signed literals independently of the
  // dispatcher's conjunction and complement implementation.
  pure def contradicts(k: Tag, row: Cell, ps: List[Test]): bool =
    ps.indices().exists(j => ps[j].tag == k and
      (if (ps[j].positive) not(ps[j].values.contains(row._1)) else ps[j].values.contains(row._1)))
  pure def localBad(k: Tag, before: Cell, after: Cell, b: Case): bool =
    contradicts(k, before, b.audit) or contradicts(k, after, b.post)
    or (countFields.contains(k._3) and after._1 == "2")
    or (Set("veto", "cleanupError", "failed", "stopping", "cancelled", "dead", "attempted", "stopSent", "drained", "joined", "decoded", "readerReleased", "eof", "streamAccepted", "fullWrite", "adopted", "execProtected").contains(k._3)
      and before._1 == yes and after._1 != yes)
    or (k._3 == "life" and Set("released", "close-uncertain", "process-lost").contains(before._1)
      and before != after)
    or (k._3 == "childState" and Set("reaped", "unknown").contains(before._1) and before != after)
    or (k == g("containment") and before._1 == "lost" and after._1 != "lost")
    or (k == g("unavailable") and before._1 == yes and after._1 != yes)
    or (Set("status", "kernelStatus", "waited", "popen", "pipe", "creator", "childBirth",
      "groupBirth", "decodedSource", "joinedSource", "receiveObject").contains(k._3)
      and before._1 != n and before != after)
    or (k._3 == "stray" and before._1 != n and after._1 == n)
    or (k == g("firstFailure") and before._1 != n and before != after)
    or (k == g("disposition") and before._1 != "pending" and before != after)
    or (Set("approval", "exportRoots", "measurement", "forwarded", "log", "retained",
        "entry60", "entry61", "setup").contains(k._3) and before._1 != n and before != after)
  pure def incident(r: Request, b: Case): Set[Tag] =
    readTags(applicability(r)).union(readTags(b.votes)).union(readTags(b.audit)).union(readTags(b.post)).union(editTags(b.edits))
  pure def violation(i: Stimulus, k: Tag): str =
    if (i.op == "decide") "erroneousMatch"
    else if (i.op == "execCheck") "unsafeExec"
    else if (i.op == "read" and k._3 == "popen") "wrongObjectConsumption"
    else if (i.op == "read" and Set("reapCount", "status", "waited").contains(k._3)) "prematureReceive"
    else if (i.op == "eof" or i.op == "dropR") "publicationWithoutCertificate"
    else if (i.op == "removeL" or i.op == "removeX" or i.target == "protectedInputs") "earlyRemoval"
    else if (countFields.contains(k._3) or k._3 == "attempted") "duplicateEffect"
    else if (k._3 == "number" or k._3 == "life") "staleUse"
    else "history"
  pure def reduce(old: FullRow, input: Stimulus, rows: List[Request]): FullRow = {
    val bs = chosen(old.state, input, rows)
    if (bs.length() != 1) old.with("last", input).with("result", refused).with("dispatchError", true)
    else {
      val branch = bs[0]
      val state = applyEdits(old.state, branch.edits)
      val monitored = readTags(branch.audit).union(readTags(branch.post)).union(editTags(branch.edits))
      val failures = monitored.filter(k => localBad(k, old.state.get(k), state.get(k), branch))
        .map(k => (input.edge, violation(input, k)))
      { state: state, last: input, result: branch.result, violations: old.violations.union(failures),
        dispatchError: old.dispatchError }
    }
  }
  pure def retainedEdge(s: Store, e: Lane): bool = {
    val spent = s.get(ed(e, "joined"))._1 == yes
    val published = s.get(ed(e, "pending"))._1 != n or spent
    val reaped = s.get(ed(e, "reapCount"))._1 == "1"
    val spawned = s.get(ed(e, "spawnCount"))._1 == "1"
    (not(reaped) or (spawned and s.get(ed(e, "waited"))._1 == "A" and s.get(ed(e, "childState"))._1 == "reaped"))
    and (not(spawned) or s.get(ed(e, "drainDebt"))._1 == yes or (reaped and s.get(ed(e, "drained"))._1 == yes))
    and (not(spent) or (s.get(ed(e, "joinCount"))._1 == "1" and s.get(ed(e, "pending"))._1 == n))
    and (not(published) or (reaped and s.get(ed(e, "status"))._1 == "zero" and
      s.get(ed(e, "readerReleased"))._1 == yes and s.get(ed(e, "decoded"))._1 == yes and
      s.get(ed(e, "eof"))._1 == yes and s.get(h(e, "R", "life"))._1 == "released"))
  }
  pure def fullSafe(r: FullRow): bool = not(r.dispatchError) and r.violations == Set()
    and tests(r.state, terminalHistory(r.state.get(g("disposition"))._1))
    and retainedEdge(r.state, E) and retainedEdge(r.state, D)
    and (r.state.get(g("containment"))._1 != "lost" or
      (r.state.get(g("veto"))._1 == yes and r.state.get(g("unavailable"))._1 == yes))
  // Persistent implications are established at the sole producer and
  // preserved by the scalar history checks and the resolver frame rule.
  // The sink remembers a failed implication even after later cleanup.
  pure def scalarSafe(k: Tag, v: Cell): bool =
    (not(countFields.contains(k._3)) or Set("0", "1").contains(v._1))
    and (k != g("disposition") or Set("pending", "legacy", "match", refused, unavailable).contains(v._1))
    and (k != g("containment") or Set("pending", "assured", "lost").contains(v._1))
  val safe = match machine {
    | Full(row) => fullSafe(row) and tagSet.forall(k => scalarSafe(k, row.state.get(k)))
    | Local(row) => not(row.error) and scalarSafe(row.tag, row.row)
  }

  // Proof dispatch is a disjoint union, with one scalar factor per tag.
  // Outside literal votes are existential, not assertions. A case contributes
  // precisely the projection of its guard conjunction to each participant.
  // Nonincident labels are identity. Audit-only tags are still participants.
  // Joining rows requires the identical request and case, not merely the
  // same op/result. Shared operands (e.g. decoded A/B) are represented by
  // separate labelled cases with a producer vote and a consumer write.
  // Coverage: life/number/attempted (release/stale), status/reapCount/waited
  // (zero wait), popen (origin), C.cloexec (exec), eof (stream acceptance),
  // join/pending/source/held pins (publication), drained/inputs (removal),
  // and all prerequisites plus veto/cancellation (credit). History checks
  // are common to both executions. The first-failure row keeps the full pair.
  pure def projection(old: Proof, b: Case): Proof = {
    val k = old.tag
    val v = localWrite(k, old.row, b.edits)
    if (localBad(k, old.row, v, b)) { tag: proofError, row: cell(n), error: true }
    else old.with("row", v)
  }
  pure def consistent(ps: List[Test]): bool =
    readTags(ps).forall(k => {
      val adjacent = sameTag(k, ps)
      val named = adjacent.foldl(Set(), (values, p) => values.union(p.values))
      not(adjacent.foldl(false, (positive, p) => positive or p.positive))
        or named.exists(v => eligible(k, cell(v), adjacent))
    })
  pure def projectCase(k: Tag, guards: List[Test], b: Case): Case =
    branch(sameTag(k, guards), b.edits.select(e => e.tag == k), sameTag(k, b.audit), n).with("post", sameTag(k, b.post))
  // Project once. Preserve any incident label with a satisfiable conjunction.
  // Negative-only tests are conservatively considered satisfiable when their
  // complement contains no named atom. The local row still has to pass them.
  pure val projected: Tag -> Set[Case] = ordinaryTable.foldl(tagSet.mapBy(k => Set()), (index, r) =>
    r.cases.foldl(index, (prior, b) => {
      val guards = applicability(r).concat(b.votes)
      if (not(consistent(guards))) prior
      else incident(r, b).fold(prior, (out, k) =>
        out.put(k, out.get(k).union(Set(projectCase(k, guards, b)))))
    }))
  pure def localOptions(old: Proof): Set[Proof] =
    projected.get(old.tag).filter(b => eligible(old.tag, old.row, b.votes))
      .map(b => projection(old, b)).union(Set(old))
  // Static proof domains derived from actual writers, not from a Cartesian
  // store. These are upper bounds on reachable per-tag rows, including
  // projected rows admitted by the overapproximated environment.
  pure def written(k: Tag): Set[Cell] =
    ordinaryTable.foldl(Set(initialCell(k)), (out, r) => r.cases.foldl(out, (acc, b) =>
      b.edits.select(e => e.tag == k).foldl(acc, (vs, a) =>
        if (a.mode == "bump") vs.union(Set(cell("1"), cell("2"))) else vs.union(Set(a.value)))))
  pure def proofFamily(k: Tag): int =
    if (k == g("firstFailure")) 6
    else if (Set("R", "W", "T", "C").contains(k._2)
      or Set("creator", "childBirth", "popen", "pipe", "spawnPass", "spawnSample", "adopted",
        "adoptSample", "adoptParent", "writerOrigin", "parentSample", "execProtected",
        "stray", "onwardAttempt", "receiveObject").contains(k._3)) 2
    else if (Set("spawnCount", "reapCount", "childState", "waited", "kernelStatus", "status",
      "waitDebt", "drainDebt", "groupBirth", "drained", "stopSent").contains(k._3)) 3
    else if (k._3 == "ioObserved") 8
    else if (Set("sendCount", "receiveCount", "stream", "streamSource", "fullWrite", "ready", "readProgress",
      "readShape", "receiveSource", "eof", "frameGate", "streamAccepted", "decoded", "decodedSource", "readerReleased",
      "pending").contains(k._3)) 4
    else if (Set("cut", "route", "entry60", "entry61", "setup", "transferDebt").contains(k._3)) 1
    else if (Set("veto", "failed", "stopping", "cancelled", "dead", "inputs", "containment", "cleanupError",
      "unavailable").contains(k._3)) 7
    else 5
  pure val familyLimits = [(32, 256), (96, 256), (48, 256), (32, 512), (128, 128),
    (1, 16384), (64, 128), (512, 64)]
  // Expose the full static ledger, including identity and sink successors.
  // Keep even an overflow atom in the domain. It is not a reachable pass.
  pure val proofLedger = tagSet.mapBy(k => {
    val domain = written(k)
    val counts = domain.mapBy(v => localOptions({ tag: k, row: v, error: false }).size())
    { family: proofFamily(k), rows: domain.size(), classes: projected.get(k).size(),
      byRow: counts, cases: domain.fold(0, (total, v) => total + counts.get(v)) }
  })
  pure val proofCases = tagSet.fold(0, (total, k) => total + proofLedger.get(k).cases)
  pure val proofRows = tagSet.fold(2, (total, k) => total + proofLedger.get(k).rows)
  pure val proofBudget = proofRows <= 135170 and proofCases <= 4325376
    and tagSet.forall(k => written(k).forall(v => proofLedger.get(k).byRow.get(v)
      <= (if (k == g("firstFailure") and v._1 == n) 16385 else 32)))
    and familyLimits.indices().forall(j => {
    val members = tagSet.filter(k => proofFamily(k) == j + 1)
    members.size() <= familyLimits[j]._1 and members.forall(k => written(k).size() <= familyLimits[j]._2)
  })
  // Structural proof over the real table. For m admission literals the
  // only total priority partition is the all-true row plus one exact prefix
  // ending in the first false literal, for every position 0..m-1. Check
  // polarity independently of neg(). Fixed rows are the m=0 base case.
  pure def partitioned(r: Request): bool = {
    val bs = r.cases
    if (bs.length() == 0) false else {
      val allow = bs[0].votes
      bs.length() == allow.length() + 1 and allow.indices().forall(j => {
        val denied = bs[j + 1]
        val p = allow[j]
        val opposite = { tag: p.tag, values: p.values, positive: not(p.positive) }
        val i = r.input
        val cause = if (i.cause == n) "checkError" else i.cause
        // Exact whitelist. A reported I/O failure in case zero may have
        // consumed, but a guard denial cannot even write a handle or count.
        denied.votes == allow.slice(0, j).append(opposite) and denied.result == refused
          and denied.edits == [writeEdit(g("veto"), yes), writeEdit(own(i.actor, "failed"), yes),
            { tag: g("firstFailure"), mode: "first", value: ("failed", i.site, cause) }]
            .concat(if (i.op == "decide") [writeEdit(own("L", "cut"), "unwind")] else [])
      })
    }
  }
  pure val alphabet = ordinaryTable.foldl(Set(), (inputs, r) => inputs.union(Set(r.input)))
  pure val byInput: Stimulus -> List[Request] =
    ordinaryTable.foldl(alphabet.mapBy(i => []), (index, r) =>
      index.put(r.input, index.get(r.input).append(r)))
  // Shared stimuli (first/continuation, A/B publication, nested unwind)
  // must be disjoint even with arbitrary outside states.
  pure def uniqueOffer(rs: List[Request]): bool =
    rs.indices().forall(j => rs.indices().forall(k => j >= k or
      not(consistent(applicability(rs[j]).concat(applicability(rs[k]))))))
  pure def routed(r: Request, b: Case): bool = {
    val guards = applicability(r).concat(b.votes)
    val clauses = coverage(r.input, b.edits)
    val outputs = editTags(b.edits)
    val terminal = Set("idle", "decisionProbe").contains(r.input.op)
    val rejection = r.input.op == "repeat" or r.input.cause == "onward"
    val i = r.input
    val metadata = Set(g("veto"), g("firstFailure"), own(i.actor, "failed"),
      ed(if (i.edge == "E") E else D, "onwardAttempt"))
    outputs.size() == b.edits.length()
      and (not(terminal) or b.edits == [])
      and (not(rejection) or (b.result == refused and outputs.forall(k => metadata.contains(k))
        and assigns(b.edits, g("veto"), yes)))
      and (not(wrote(b.edits, g("firstFailure"))) or b.edits.indices().exists(j => {
        val a = b.edits[j]
        a.tag == g("firstFailure") and a.mode == "first" and a.value._2 == i.site and a.value._3 != n
      }))
      and (not(outputs.contains(g("matches"))) or assigns(b.edits, g("disposition"), "match"))
      and (not(assigns(b.edits, g("containment"), "lost")) or
        (assigns(b.edits, g("veto"), yes) and assigns(b.edits, g("unavailable"), yes)))
      and b.audit == clauses.foldl([], (ps, c) => ps.concat(c.pre))
      and b.post == clauses.foldl([], (ps, c) => ps.concat(c.post))
      and (not(consistent(guards)) or incident(r, b).forall(k => {
        val part = projectCase(k, guards, b)
        projected.get(k).contains(part)
          and part.votes == guards.select(p => p.tag == k)
          and part.edits == b.edits.select(a => a.tag == k)
          and part.audit == b.audit.select(p => p.tag == k)
          and part.post == b.post.select(p => p.tag == k)
      }))
  }
  // Wires for the retained-edge implications. Changing an antecedent
  // anywhere else must also satisfy its producer obligations.
  pure def historyWriters(e: Lane, es: List[Edit]): bool =
    (not(assigns(es, ed(e, "childState"), "reaped")) or wrote(es, ed(e, "reapCount")))
    and (not(assigns(es, ed(e, "childState"), "registered")) or wrote(es, ed(e, "spawnCount")))
    and (not(assigns(es, ed(e, "drainDebt"), n)) or assigns(es, ed(e, "drained"), yes))
    and (not(assigns(es, ed(e, "joined"), yes)) or wrote(es, ed(e, "joinCount")))
    and (not(assigns(es, ed(e, "pending"), "A") or assigns(es, ed(e, "pending"), "B"))
      or assigns(es, ed(e, "readerReleased"), yes))
    and (not(wrote(es, ed(e, "frameGate"))) or assigns(es, ed(e, "streamAccepted"), yes))
  // Check the actual conjunction on every local vote class, including
  // negative literals and empty conjunctions. Local truth values combine
  // by universal quantification over participant tags.
  pure val conjunctionSafe = tagSet.forall(k => {
    val rows = written(k)
    projected.get(k).forall(b => rows.forall(v =>
      tests(Set(k).mapBy(key => v), b.votes) == not(contradicts(k, v, b.votes))
      and eligible(k, v, b.votes) == not(contradicts(k, v, b.votes))))
  })
  pure val resolverSafe = conjunctionSafe and fullSafe(initRow) and alphabet.forall(i => uniqueOffer(byInput.get(i)))
    and ordinaryTable.indices().forall(j => {
      val r = ordinaryTable[j]
      partitioned(r) and byInput.get(r.input).indices().exists(k => byInput.get(r.input)[k] == r)
        and r.cases.indices().forall(k => routed(r, r.cases[k])
          and historyWriters(E, r.cases[k].edits) and historyWriters(D, r.cases[k].edits))
    })

  action init = machine' = Full(initRow)
  action proofInit = machine' = Local(root)
  action proofStep =
    if (local.error) machine' = Local(local)
    else if (local.tag == proofRoot) {
      nondet k = tagSet.oneOf()
      machine' = Local(if (proofBudget and resolverSafe) { tag: k, row: initialCell(k), error: false }
        else { tag: proofError, row: cell(n), error: true })
    } else {
      val successors = localOptions(local)
      val limit = if (local.tag == g("firstFailure") and local.row._1 == n) 16385 else 32
      if (successors.size() > limit) machine' = Local({ tag: proofError, row: cell(n), error: true })
      else {
        nondet successor = successors.oneOf()
        machine' = Local(successor)
      }
    }
  // Cache immutable mutant tables, never mutate the ordinary offer set.
  pure val originTable = table("Origin")
  pure val cloexecTable = table("Cloexec")
  pure val eofTable = table("Eof")
  pure val waitTable = table("Wait")
  pure val vetoTable = table("Veto")
  pure def dispatch(i: Stimulus, deletion: str): List[Request] =
    if (deletion == n) { if (alphabet.contains(i)) byInput.get(i) else [] }
    else if (deletion == "Origin") originTable else if (deletion == "Cloexec") cloexecTable
    else if (deletion == "Eof") eofTable else if (deletion == "Wait") waitTable else vetoTable
  action useInput(i: Stimulus, deletion: str): bool =
    machine' = Full(reduce(full, i, dispatch(i, deletion)))
  action noInput = machine' = Full(full.with("dispatchError", true))
  action step = {
    val inputs = options(full.state, ordinaryTable)
    if (inputs == Set()) noInput
    else {
      nondet i = inputs.oneOf()
      useInput(i, n)
    }
  }

  pure val boot = [
    lone("select", "L").with("selection", "armed"),
    lone("entryProbe", "L").with("site", "entry60").with("target", "slot60"),
    lone("entryProbe", "L").with("site", "entry61").with("target", "slot61"),
    lone("freezeL", "L").with("source", "A")
  ]
  pure def setupScript(e: Lane): List[Stimulus] = [
    cut("setupProbe", e, e.parent).with("target", e.slot), cut("allocate", e, e.parent),
    cut("configure", e, e.parent), cut("lift", e, e.parent).with("handle", "T"),
    cut("dropW", e, e.parent).with("handle", "W"), cut("spawn", e, e.parent).with("handle", "T").with("source", "A"),
    cut("dropT", e, e.parent).with("handle", "T"),
    cut("adopt", e, e.child).with("handle", "C").with("source", "A"),
    cut("execCheck", e, e.child).with("handle", "C")
  ]
  pure def returnScript(e: Lane, shape: str): List[Stimulus] = [
    cut("parentCheck", e, e.child).with("handle", "C").with("source", "A"),
    cut("send", e, e.child).with("handle", "C").with("source", "A").with("shape", shape),
    cut("dropC", e, e.child).with("handle", "C"),
    cut("exit", e, e.child).with("source", "A").with("target", "zero"),
    cut("wait", e, e.parent).with("source", "A").with("target", "zero"),
    cut("group", e, e.parent).with("source", "A").with("target", "zero/assured"),
    cut("read", e, e.parent).with("handle", "R").with("source", "A").with("shape", shape).with("progress", "complete"),
    cut("eof", e, e.parent).with("handle", "R").with("target", "positiveRead"),
    cut("decode", e, e.parent).with("handle", "R").with("shape", shape),
    cut("dropR", e, e.parent).with("handle", "R")
  ].concat(if (e.edge == "E") [lone("log", "L").with("source", "A")] else [])
   .append(cut("join", e, e.parent).with("source", "A"))
  pure val throughFinish = boot.concat(setupScript(E)).append(lone("freezeX", "X").with("source", "A"))
    .concat(setupScript(D)).concat([lone("measure", "Y").with("source", "A"), lone("finishY", "Y").with("source", "A")])
  pure val exportPosts = [lone("manifest", "X").with("source", "A"), lone("after", "X").with("source", "A"),
    lone("removeX", "X")]
  pure val launchPosts = [lone("exitChecks", "L"), lone("stack", "L"), lone("removeL", "L"),
    lone("retain", "L").with("source", "A"), lone("receipt", "L"), lone("outer", "L"),
    lone("pins", "L").with("source", "A"), lone("reader", "L"), lone("decide", "L")]
  pure val cleanScript = throughFinish.concat(returnScript(D, "one")).concat(exportPosts)
    .concat(returnScript(E, "one")).concat(launchPosts)
  pure val originScript = cleanScript.slice(0, 31).append(
    returnScript(D, "one")[6].with("source", "B").with("cause", "wrongObject"))
  pure val cloexecScript = cleanScript.slice(0, 11)
    .append(setupScript(E)[7].with("cause", "missingCloexec").with("target", "verifyCloexec"))
    .append(setupScript(E)[8])
  pure val leakD = stim("leak", "D", "Y", "dropC").with("handle", "C")
    .with("source", "B").with("cause", "strayOpen").with("target", "writer")
  pure val eofScript = cleanScript.slice(0, 27).append(leakD).concat(cleanScript.slice(27, 32))
    .append(returnScript(D, "one")[7].with("cause", "wouldBlock"))
  pure val waitScript = cleanScript.slice(0, 28).append(returnScript(D, "one")[6].with("site", "exit"))
  pure val vetoScript = cleanScript.slice(0, 59)
    .append(stim("cancel", n, "L", "decide").with("cause", "cancelled").with("target", "decision/before"))
    .append(lone("decide", "L"))

  pure def script(guide: str): List[Stimulus] =
    if (guide == "Origin") originScript else if (guide == "Cloexec") cloexecScript
    else if (guide == "Eof") eofScript else if (guide == "Wait") waitScript else vetoScript
  pure def preference(previous: Stimulus, journey: List[Stimulus]): Stimulus =
    if (previous.op == "init") journey[0]
    else {
      val followingIndices = journey.indices().filter(j => j + 1 < journey.length() and journey[j] == previous)
      if (followingIndices.size() == 1) journey[followingIndices.fold(0, (acc, j) => j + 1)]
      else stim("idle", n, n, "terminal")
    }
  action randomDriver(guide: str): bool = {
    val inputs = options(full.state, ordinaryTable)
    val preferred = preference(full.last, script(guide))
    nondet draw = 0.to(63).oneOf()
    if (inputs == Set()) noInput
    else if (draw != 0 and inputs.contains(preferred)) useInput(preferred, guide)
    else {
      nondet choice = inputs.oneOf()
      useInput(choice, guide)
    }
  }
  action witnessDriver(guide: str): bool = {
    val preferred = preference(full.last, script(guide))
    // Off-script is safe. Failure to reach the requested effect must produce
    // no refutation, rather than a counterexample manufactured by the driver.
    if (options(full.state, dispatch(preferred, n)).contains(preferred)) useInput(preferred, guide)
    else machine' = machine
  }
  action randomOrigin = randomDriver("Origin")
  action randomCloexec = randomDriver("Cloexec")
  action randomEof = randomDriver("Eof")
  action randomWait = randomDriver("Wait")
  action randomVeto = randomDriver("Veto")
  action witnessOrigin = witnessDriver("Origin")
  action witnessCloexec = witnessDriver("Cloexec")
  action witnessEof = witnessDriver("Eof")
  action witnessWait = witnessDriver("Wait")
  action witnessVeto = witnessDriver("Veto")

  action play(journey: List[Stimulus], deletion: str): bool =
    journey.length().reps(j => {
      val i = journey[j]
      if (options(full.state, dispatch(i, n)).contains(i)) useInput(i, deletion) else noInput
    })
  pure val cleanupOps = Set("dropT", "release", "stop", "exit", "wait", "reap", "group",
    "manifest", "after", "drain", "discard", "decide", "idle")
  pure val unwindTable = ordinaryTable.select(r => cleanupOps.contains(r.input.op) and r.input.cause == n)
  pure val deathTable = ordinaryTable.select(r => r.input.target == "processLost")
  pure val deliveryTable = ordinaryTable.select(r => r.input.op == "cancel"
    and Set("delivered/TERM", "delivered/KILL").contains(r.input.target))
  action cleanupNext = {
    val candidates = deathTable.select(r => supported(full.state, r))
      .concat(unwindTable.select(r => supported(full.state, r)))
      .concat(deliveryTable.select(r => supported(full.state, r)))
    if (candidates.length() > 0) useInput(candidates[0].input, n) else noInput
  }
  action cleanupTail = 32.reps(j =>
    if (full.state.get(g("disposition"))._1 == "pending") cleanupNext
    else useInput(stim("idle", n, n, "terminal"), n))
  val matched = full.state.get(g("disposition"))._1 == "match"
  val sealedFailure = Set("refused", "unavailable").contains(full.state.get(g("disposition"))._1)
  val rejected = full.result == refused and safe
  val cleanLengths = cleanScript.length() == 60 and originScript.length() == 32
    and cloexecScript.length() == 13 and eofScript.length() == 34
    and waitScript.length() == 29 and vetoScript.length() == 61

  run nominal_run = init.then(play(cleanScript, n)).expect(safe and matched and cleanLengths)
    .then(useInput(stim("decisionProbe", n, "L", "terminal"), n)).expect(safe and matched)
  run legacy_run = init.then(useInput(boot[0].with("selection", "legacy"), n))
    .expect(safe and full.state.get(g("disposition"))._1 == "legacy")
  run uncontrolled_run = init.then(play(cleanScript.replaceAt(0, boot[0].with("selection", "uncontrolled")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run origin_twin_run = init.then(play(originScript, n)).expect(rejected)
    .then(cleanupTail).expect(safe and sealedFailure)
  run cloexec_twin_run = init.then(play(cloexecScript, n)).expect(rejected)
    .then(cleanupTail).expect(safe and sealedFailure)
  run eof_twin_run = init.then(play(eofScript, n)).expect(rejected)
    .then(cleanupTail).expect(safe and sealedFailure)
  run wait_twin_run = init.then(play(waitScript, n)).expect(rejected)
    .then(cleanupTail).expect(safe and sealedFailure)
  run veto_twin_run = init.then(play(vetoScript, n)).expect(rejected)
    .then(cleanupTail).expect(safe and sealedFailure)
  run origin_effect_control = init.then(play(originScript, "Origin"))
    .expect(full.violations == Set(("D", "wrongObjectConsumption"))
      and full.state.get(ed(D, "receiveObject"))._1 == "B"
      and full.state.get(ed(D, "reapCount"))._1 == "1")
  run cloexec_effect_control = init.then(play(cloexecScript, "Cloexec"))
    .expect(full.violations == Set(("E", "unsafeExec"))
      and full.state.get(ed(E, "execProtected"))._1 == yes
      and full.state.get(h(E, "C", "cloexec"))._1 == n)
  run wait_effect_control = init.then(play(waitScript, "Wait"))
    .expect(full.violations == Set(("D", "prematureReceive"))
      and full.state.get(ed(D, "receiveCount"))._1 == "1"
      and full.state.get(ed(D, "reapCount"))._1 == "0")
  run veto_effect_control = init.then(play(vetoScript, "Veto"))
    .expect(full.violations == Set((n, "erroneousMatch")) and matched)
  run eof_publication_control = init.then(play(eofScript, "Eof"))
    .expect(full.violations == Set(("D", "publicationWithoutCertificate")))
    .then(play(returnScript(D, "one").slice(8, 10), "Eof"))
    .expect(not(safe) and full.state.get(ed(D, "pending"))._1 == "A"
      and full.state.get(ed(D, "eof"))._1 == n)
  pure def splitMaximum(e: Lane): List[Stimulus] =
    returnScript(e, "maximum").slice(0, 6)
      .append(returnScript(e, "maximum")[6].with("progress", "partial"))
      .concat(returnScript(e, "maximum").slice(6, returnScript(e, "maximum").length()))
  run maximum_split_run = init.then(play(throughFinish.concat(splitMaximum(D)).concat(exportPosts)
    .concat(splitMaximum(E)).concat(launchPosts), n)).expect(safe and matched)
  run entry60_occupied_run = init.then(play([boot[0], boot[1].with("cause", "occupied60")], n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run entry61_occupied_run = init.then(play([boot[0], boot[1], boot[2].with("cause", "occupied61")], n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run entry60_error_run = init.then(play([boot[0], boot[1].with("cause", "probeError")], n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run entry61_error_run = init.then(play([boot[0], boot[1], boot[2].with("cause", "probeError")], n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run setup60_collision_run = init.then(play(boot.append(setupScript(E)[0].with("cause", "occupied60")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run setup61_collision_run = init.then(play(cleanScript.slice(0, 14)
    .append(setupScript(D)[0].with("cause", "occupied61")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run setup60_error_run = init.then(play(boot.append(setupScript(E)[0].with("cause", "probeError")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run setup61_error_run = init.then(play(cleanScript.slice(0, 14)
    .append(setupScript(D)[0].with("cause", "probeError")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run delayed_transfer_run = init.then(play(cleanScript.slice(0, 20).concat(cleanScript.slice(21, 29))
    .append(setupScript(D)[6]).concat(cleanScript.slice(29, 60)), n)).expect(safe and matched)
  pure def waitGapTrace(index: int): List[Stimulus] =
    cleanScript.slice(0, index).append(cleanScript[index].with("cause", "waitGap"))
      .append(cleanScript[index].with("target", "publish/zero")).concat(cleanScript.slice(index + 1, 60))
  run delivery_wait_gap_run = init.then(play(waitGapTrace(29), n)).expect(safe and matched)
  run export_wait_gap_run = init.then(play(waitGapTrace(43), n)).expect(safe and matched)
  run maximum_complete_run = init.then(play(throughFinish.concat(returnScript(D, "maximum"))
    .concat(exportPosts).concat(returnScript(E, "maximum")).concat(launchPosts), n)).expect(safe and matched)
  run both_transfers_after_adopt_run = init.then(play(cleanScript.replaceAt(10, setupScript(E)[7])
    .replaceAt(11, setupScript(E)[6]).replaceAt(20, setupScript(D)[7]).replaceAt(21, setupScript(D)[6]), n))
    .expect(safe and matched)
  run stray_gone_run = init.then(play(cleanScript.slice(0, 27).append(leakD)
    .append(leakD.with("cause", "strayGone")).concat(cleanScript.slice(27, 60)), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  pure def reusedAndStale(e: Lane): List[Stimulus] = {
    val reuse = stim("reuse", e.edge, e.parent, "release").with("handle", "W").with("source", "B")
      .with("target", "number").with("cause", "reusedNumber")
    [reuse, reuse.with("op", "repeat").with("cause", "staleUse")]
  }
  run reused_delivery_writer_run = init.then(play(cleanScript.slice(0, 19).concat(reusedAndStale(D)), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run reused_export_writer_run = init.then(play(cleanScript.slice(0, 9).concat(reusedAndStale(E)), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run duplicate_delivery_join_run = init.then(play(cleanScript.slice(0, 36).append(
    stim("repeat", "D", "X", "join").with("cause", "duplicate").with("source", "A")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  pure def lateCancel(actor: str, site: str): Stimulus =
    stim("cancel", n, actor, site).with("cause", "cancelled").with("target", "signal")
  run veto_after_delivery_send_run = init.then(play(cleanScript.slice(0, 27)
    .append(lateCancel("Y", "dropC")), n)).expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run veto_after_export_send_run = init.then(play(cleanScript.slice(0, 41)
    .append(lateCancel("X", "dropC")), n)).expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run veto_after_retention_run = init.then(play(cleanScript.slice(0, 55)
    .append(lateCancel("L", "receipt")), n)).expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  run unwind_release_failure_run = init.then(play(cleanScript.slice(0, 28)
    .append(lateCancel("X", "wait")).append(stim("release", "D", "X", "unwind")
      .with("handle", "R").with("cause", "closeInterrupted")), n))
    .expect(rejected).then(cleanupTail).expect(safe and sealedFailure)
  pure val foreignDelivery = cleanScript.slice(0, 31)
    .append(returnScript(D, "one")[6].with("shape", "foreign-valid").with("cause", "substituted"))
    .append(returnScript(D, "one")[7])
    .append(returnScript(D, "one")[8].with("shape", "foreign-valid"))
    .append(returnScript(D, "one")[9])
    .append(returnScript(D, "one")[10].with("source", "B").with("target", "locallyEqual"))
  run crossed_matching_bytes_run = init.then(play(foreignDelivery.concat(exportPosts.replaceAt(2,
    exportPosts[2].with("source", "B"))).concat(returnScript(E, "foreign-valid")
      .replaceAt(11, returnScript(E, "foreign-valid")[11].with("source", "B").with("target", "locallyEqual")))
    .concat(launchPosts), n)).expect(rejected).then(cleanupTail).expect(safe and sealedFailure)

  // Observe both the actual fault cut and the sealed outcome. A failed
  // close, unknown wait, lost containment or teardown error earns no credit.
  pure def ending(i: Stimulus): str =
    if (Set("death", "lostContainment", "readerUnavailable", "groupAlive", "reusedPid",
      "waitError", "closeError", "closeInterrupted", "cleanupError").contains(i.cause))
      unavailable else refused
  action disrupted(prefix: List[Stimulus], input: Stimulus): bool =
    init.then(play(prefix.append(input), n))
      .expect(safe and full.last == input and Set(refused, unavailable).contains(full.result)
        and full.state.get(g("veto"))._1 == yes and prefix.length() + 33 <= 96
        and (input.cause != "lostContainment" or (full.result == unavailable
          and full.state.get(g("containment"))._1 == "lost" and full.state.get(g("unavailable"))._1 == yes)))
      .then(cleanupTail).expect(safe and full.state.get(g("disposition"))._1 == ending(input))
  action disruption(index: int, input: Stimulus): bool =
    disrupted(cleanScript.slice(0, index), input)

  run freeze_l_mismatch_1_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "selector").with("source", "B"))
  run freeze_l_mismatch_2_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "approvalIdentity").with("source", "B"))
  run freeze_l_mismatch_3_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "approvalBytes").with("source", "B"))
  run freeze_l_mismatch_4_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "HEAD").with("source", "B"))
  run freeze_l_mismatch_5_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "preparedPair").with("source", "B"))
  run freeze_l_mismatch_6_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "tools").with("source", "B"))
  run freeze_l_mismatch_7_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "drivers").with("source", "B"))
  run freeze_l_mismatch_8_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "commandOutput").with("source", "B"))
  run freeze_l_mismatch_9_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "commandIdentity").with("source", "B"))
  run freeze_l_mismatch_10_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "commandDigest").with("source", "B"))
  run freeze_l_mismatch_11_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "WORK").with("source", "B"))
  run freeze_l_mismatch_12_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "evidenceDirectory").with("source", "B"))
  run freeze_l_mismatch_13_run = disruption(3, cleanScript[3].with("cause", "mismatch").with("target", "icon").with("source", "B"))
  run freeze_l_checkError_1_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "selector"))
  run freeze_l_checkError_2_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "approvalIdentity"))
  run freeze_l_checkError_3_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "approvalBytes"))
  run freeze_l_checkError_4_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "HEAD"))
  run freeze_l_checkError_5_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "preparedPair"))
  run freeze_l_checkError_6_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "tools"))
  run freeze_l_checkError_7_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "drivers"))
  run freeze_l_checkError_8_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "commandOutput"))
  run freeze_l_checkError_9_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "commandIdentity"))
  run freeze_l_checkError_10_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "commandDigest"))
  run freeze_l_checkError_11_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "WORK"))
  run freeze_l_checkError_12_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "evidenceDirectory"))
  run freeze_l_checkError_13_run = disruption(3, cleanScript[3].with("cause", "checkError").with("target", "icon"))
  run freeze_x_mismatch_1_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "sourceIdentity").with("source", "B"))
  run freeze_x_mismatch_2_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "toolchainIdentity").with("source", "B"))
  run freeze_x_mismatch_3_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "toolchainPath").with("source", "B"))
  run freeze_x_mismatch_4_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "sourceBefore").with("source", "B"))
  run freeze_x_mismatch_5_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "toolchainBefore").with("source", "B"))
  run freeze_x_mismatch_6_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "appleManifest").with("source", "B"))
  run freeze_x_mismatch_7_run = disruption(13, cleanScript[13].with("cause", "mismatch").with("target", "argv").with("source", "B"))
  run freeze_x_checkError_1_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "sourceIdentity"))
  run freeze_x_checkError_2_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "toolchainIdentity"))
  run freeze_x_checkError_3_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "toolchainPath"))
  run freeze_x_checkError_4_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "sourceBefore"))
  run freeze_x_checkError_5_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "toolchainBefore"))
  run freeze_x_checkError_6_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "appleManifest"))
  run freeze_x_checkError_7_run = disruption(13, cleanScript[13].with("cause", "checkError").with("target", "argv"))
  run measure_mismatch_1_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "command").with("source", "B"))
  run measure_mismatch_2_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "wrapper").with("source", "B"))
  run measure_mismatch_3_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "runPath").with("source", "B"))
  run measure_mismatch_4_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "callerRunIds").with("source", "B"))
  run measure_mismatch_5_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "pidGroup").with("source", "B"))
  run measure_mismatch_6_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "fiveHeldFds").with("source", "B"))
  run measure_mismatch_7_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "configuration").with("source", "B"))
  run measure_mismatch_8_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "icon").with("source", "B"))
  run measure_mismatch_9_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "emaki").with("source", "B"))
  run measure_mismatch_10_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "hako-sqlite").with("source", "B"))
  run measure_mismatch_11_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "http-tls").with("source", "B"))
  run measure_mismatch_12_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "soko").with("source", "B"))
  run measure_mismatch_13_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "sidecarA").with("source", "B"))
  run measure_mismatch_14_run = disruption(23, cleanScript[23].with("cause", "mismatch").with("target", "sidecarB").with("source", "B"))
  run measure_checkError_1_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "command"))
  run measure_checkError_2_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "wrapper"))
  run measure_checkError_3_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "runPath"))
  run measure_checkError_4_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "callerRunIds"))
  run measure_checkError_5_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "pidGroup"))
  run measure_checkError_6_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "fiveHeldFds"))
  run measure_checkError_7_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "configuration"))
  run measure_checkError_8_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "icon"))
  run measure_checkError_9_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "emaki"))
  run measure_checkError_10_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "hako-sqlite"))
  run measure_checkError_11_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "http-tls"))
  run measure_checkError_12_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "soko"))
  run measure_checkError_13_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "sidecarA"))
  run measure_checkError_14_run = disruption(23, cleanScript[23].with("cause", "checkError").with("target", "sidecarB"))
  run measure_syncError_1_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "command"))
  run measure_syncError_2_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "wrapper"))
  run measure_syncError_3_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "runPath"))
  run measure_syncError_4_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "callerRunIds"))
  run measure_syncError_5_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "pidGroup"))
  run measure_syncError_6_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "fiveHeldFds"))
  run measure_syncError_7_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "configuration"))
  run measure_syncError_8_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "icon"))
  run measure_syncError_9_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "emaki"))
  run measure_syncError_10_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "hako-sqlite"))
  run measure_syncError_11_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "http-tls"))
  run measure_syncError_12_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "soko"))
  run measure_syncError_13_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "sidecarA"))
  run measure_syncError_14_run = disruption(23, cleanScript[23].with("cause", "syncError").with("target", "sidecarB"))
  run finish_y_mismatch_1_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "journey").with("source", "B"))
  run finish_y_mismatch_2_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "tallies").with("source", "B"))
  run finish_y_mismatch_3_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "finishObservations").with("source", "B"))
  run finish_y_mismatch_4_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "finalChecks").with("source", "B"))
  run finish_y_mismatch_5_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "runClose").with("source", "B"))
  run finish_y_mismatch_6_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "executableClose").with("source", "B"))
  run finish_y_mismatch_7_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "marker").with("source", "B"))
  run finish_y_mismatch_8_run = disruption(24, cleanScript[24].with("cause", "mismatch").with("target", "recordsEmit").with("source", "B"))
  run finish_y_checkError_1_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "journey"))
  run finish_y_checkError_2_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "tallies"))
  run finish_y_checkError_3_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "finishObservations"))
  run finish_y_checkError_4_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "finalChecks"))
  run finish_y_checkError_5_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "runClose"))
  run finish_y_checkError_6_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "executableClose"))
  run finish_y_checkError_7_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "marker"))
  run finish_y_checkError_8_run = disruption(24, cleanScript[24].with("cause", "checkError").with("target", "recordsEmit"))
  run finish_y_cleanupError_1_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "journey"))
  run finish_y_cleanupError_2_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "tallies"))
  run finish_y_cleanupError_3_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "finishObservations"))
  run finish_y_cleanupError_4_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "finalChecks"))
  run finish_y_cleanupError_5_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "runClose"))
  run finish_y_cleanupError_6_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "executableClose"))
  run finish_y_cleanupError_7_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "marker"))
  run finish_y_cleanupError_8_run = disruption(24, cleanScript[24].with("cause", "cleanupError").with("target", "recordsEmit"))
  run finish_y_syncError_1_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "journey"))
  run finish_y_syncError_2_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "tallies"))
  run finish_y_syncError_3_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "finishObservations"))
  run finish_y_syncError_4_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "finalChecks"))
  run finish_y_syncError_5_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "runClose"))
  run finish_y_syncError_6_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "executableClose"))
  run finish_y_syncError_7_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "marker"))
  run finish_y_syncError_8_run = disruption(24, cleanScript[24].with("cause", "syncError").with("target", "recordsEmit"))
  run join_d_mismatch_1_run = disruption(35, cleanScript[35].with("cause", "mismatch").with("target", "deliveryPid").with("source", "B"))
  run join_d_mismatch_2_run = disruption(35, cleanScript[35].with("cause", "mismatch").with("target", "group").with("source", "B"))
  run join_d_mismatch_3_run = disruption(35, cleanScript[35].with("cause", "mismatch").with("target", "heldIds").with("source", "B"))
  run join_d_mismatch_4_run = disruption(35, cleanScript[35].with("cause", "mismatch").with("target", "toolchainPath").with("source", "B"))
  run join_d_mismatch_5_run = disruption(35, cleanScript[35].with("cause", "mismatch").with("target", "command").with("source", "B"))
  run join_d_mismatch_6_run = disruption(35, cleanScript[35].with("cause", "mismatch").with("target", "WORK").with("source", "B"))
  run join_d_checkError_1_run = disruption(35, cleanScript[35].with("cause", "checkError").with("target", "deliveryPid"))
  run join_d_checkError_2_run = disruption(35, cleanScript[35].with("cause", "checkError").with("target", "group"))
  run join_d_checkError_3_run = disruption(35, cleanScript[35].with("cause", "checkError").with("target", "heldIds"))
  run join_d_checkError_4_run = disruption(35, cleanScript[35].with("cause", "checkError").with("target", "toolchainPath"))
  run join_d_checkError_5_run = disruption(35, cleanScript[35].with("cause", "checkError").with("target", "command"))
  run join_d_checkError_6_run = disruption(35, cleanScript[35].with("cause", "checkError").with("target", "WORK"))
  run manifest_mismatch_1_run = disruption(36, cleanScript[36].with("cause", "mismatch").with("target", "appleManifest").with("source", "B"))
  run manifest_checkError_1_run = disruption(36, cleanScript[36].with("cause", "checkError").with("target", "appleManifest"))
  run after_mismatch_1_run = disruption(37, cleanScript[37].with("cause", "mismatch").with("target", "sourceName").with("source", "B"))
  run after_mismatch_2_run = disruption(37, cleanScript[37].with("cause", "mismatch").with("target", "toolchainName").with("source", "B"))
  run after_mismatch_3_run = disruption(37, cleanScript[37].with("cause", "mismatch").with("target", "sourceAfter").with("source", "B"))
  run after_mismatch_4_run = disruption(37, cleanScript[37].with("cause", "mismatch").with("target", "toolchainAfter").with("source", "B"))
  run after_checkError_1_run = disruption(37, cleanScript[37].with("cause", "checkError").with("target", "sourceName"))
  run after_checkError_2_run = disruption(37, cleanScript[37].with("cause", "checkError").with("target", "toolchainName"))
  run after_checkError_3_run = disruption(37, cleanScript[37].with("cause", "checkError").with("target", "sourceAfter"))
  run after_checkError_4_run = disruption(37, cleanScript[37].with("cause", "checkError").with("target", "toolchainAfter"))
  run remove_x_cleanupError_1_run = disruption(38, cleanScript[38].with("cause", "cleanupError").with("target", "heldCloses"))
  run remove_x_cleanupError_2_run = disruption(38, cleanScript[38].with("cause", "cleanupError").with("target", "temporaryDirectory"))
  run remove_x_checkError_1_run = disruption(38, cleanScript[38].with("cause", "checkError").with("target", "heldCloses"))
  run remove_x_checkError_2_run = disruption(38, cleanScript[38].with("cause", "checkError").with("target", "temporaryDirectory"))
  run log_mismatch_1_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "heldLog").with("source", "B"))
  run log_mismatch_2_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "namedLog").with("source", "B"))
  run log_mismatch_3_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "drain").with("source", "B"))
  run log_mismatch_4_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "sync").with("source", "B"))
  run log_mismatch_5_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "close").with("source", "B"))
  run log_mismatch_6_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "readback").with("source", "B"))
  run log_mismatch_7_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "sidecarA").with("source", "B"))
  run log_mismatch_8_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "sidecarB").with("source", "B"))
  run log_mismatch_9_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "sha256").with("source", "B"))
  run log_mismatch_10_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "logCap").with("source", "B"))
  run log_mismatch_11_run = disruption(49, cleanScript[49].with("cause", "mismatch").with("target", "lineCap").with("source", "B"))
  run log_checkError_1_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "heldLog"))
  run log_checkError_2_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "namedLog"))
  run log_checkError_3_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "drain"))
  run log_checkError_4_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "sync"))
  run log_checkError_5_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "close"))
  run log_checkError_6_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "readback"))
  run log_checkError_7_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "sidecarA"))
  run log_checkError_8_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "sidecarB"))
  run log_checkError_9_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "sha256"))
  run log_checkError_10_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "logCap"))
  run log_checkError_11_run = disruption(49, cleanScript[49].with("cause", "checkError").with("target", "lineCap"))
  run log_syncError_1_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "heldLog"))
  run log_syncError_2_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "namedLog"))
  run log_syncError_3_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "drain"))
  run log_syncError_4_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "sync"))
  run log_syncError_5_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "close"))
  run log_syncError_6_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "readback"))
  run log_syncError_7_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "sidecarA"))
  run log_syncError_8_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "sidecarB"))
  run log_syncError_9_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "sha256"))
  run log_syncError_10_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "logCap"))
  run log_syncError_11_run = disruption(49, cleanScript[49].with("cause", "syncError").with("target", "lineCap"))
  run log_closeError_1_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "heldLog"))
  run log_closeError_2_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "namedLog"))
  run log_closeError_3_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "drain"))
  run log_closeError_4_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "sync"))
  run log_closeError_5_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "close"))
  run log_closeError_6_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "readback"))
  run log_closeError_7_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "sidecarA"))
  run log_closeError_8_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "sidecarB"))
  run log_closeError_9_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "sha256"))
  run log_closeError_10_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "logCap"))
  run log_closeError_11_run = disruption(49, cleanScript[49].with("cause", "closeError").with("target", "lineCap"))
  run join_e_mismatch_1_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "approved").with("source", "B"))
  run join_e_mismatch_2_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "exported").with("source", "B"))
  run join_e_mismatch_3_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "measured").with("source", "B"))
  run join_e_mismatch_4_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "command").with("source", "B"))
  run join_e_mismatch_5_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "WORK").with("source", "B"))
  run join_e_mismatch_6_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "sidecars").with("source", "B"))
  run join_e_mismatch_7_run = disruption(50, cleanScript[50].with("cause", "mismatch").with("target", "log").with("source", "B"))
  run join_e_checkError_1_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "approved"))
  run join_e_checkError_2_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "exported"))
  run join_e_checkError_3_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "measured"))
  run join_e_checkError_4_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "command"))
  run join_e_checkError_5_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "WORK"))
  run join_e_checkError_6_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "sidecars"))
  run join_e_checkError_7_run = disruption(50, cleanScript[50].with("cause", "checkError").with("target", "log"))
  run exit_checks_mismatch_1_run = disruption(51, cleanScript[51].with("cause", "mismatch").with("target", "exitHead").with("source", "B"))
  run exit_checks_mismatch_2_run = disruption(51, cleanScript[51].with("cause", "mismatch").with("target", "aliases").with("source", "B"))
  run exit_checks_mismatch_3_run = disruption(51, cleanScript[51].with("cause", "mismatch").with("target", "signal").with("source", "B"))
  run exit_checks_mismatch_4_run = disruption(51, cleanScript[51].with("cause", "mismatch").with("target", "heldInputs").with("source", "B"))
  run exit_checks_checkError_1_run = disruption(51, cleanScript[51].with("cause", "checkError").with("target", "exitHead"))
  run exit_checks_checkError_2_run = disruption(51, cleanScript[51].with("cause", "checkError").with("target", "aliases"))
  run exit_checks_checkError_3_run = disruption(51, cleanScript[51].with("cause", "checkError").with("target", "signal"))
  run exit_checks_checkError_4_run = disruption(51, cleanScript[51].with("cause", "checkError").with("target", "heldInputs"))
  run stack_cleanupError_1_run = disruption(52, cleanScript[52].with("cause", "cleanupError").with("target", "rechecks"))
  run stack_cleanupError_2_run = disruption(52, cleanScript[52].with("cause", "cleanupError").with("target", "releaseOrder"))
  run stack_checkError_1_run = disruption(52, cleanScript[52].with("cause", "checkError").with("target", "rechecks"))
  run stack_checkError_2_run = disruption(52, cleanScript[52].with("cause", "checkError").with("target", "releaseOrder"))
  run stack_closeError_1_run = disruption(52, cleanScript[52].with("cause", "closeError").with("target", "rechecks"))
  run stack_closeError_2_run = disruption(52, cleanScript[52].with("cause", "closeError").with("target", "releaseOrder"))
  run stack_closeInterrupted_1_run = disruption(52, cleanScript[52].with("cause", "closeInterrupted").with("target", "rechecks"))
  run stack_closeInterrupted_2_run = disruption(52, cleanScript[52].with("cause", "closeInterrupted").with("target", "releaseOrder"))
  run remove_l_cleanupError_1_run = disruption(53, cleanScript[53].with("cause", "cleanupError").with("target", "scratch"))
  run remove_l_cleanupError_2_run = disruption(53, cleanScript[53].with("cause", "cleanupError").with("target", "exportScratch"))
  run remove_l_cleanupError_3_run = disruption(53, cleanScript[53].with("cause", "cleanupError").with("target", "bin"))
  run remove_l_checkError_1_run = disruption(53, cleanScript[53].with("cause", "checkError").with("target", "scratch"))
  run remove_l_checkError_2_run = disruption(53, cleanScript[53].with("cause", "checkError").with("target", "exportScratch"))
  run remove_l_checkError_3_run = disruption(53, cleanScript[53].with("cause", "checkError").with("target", "bin"))
  run retain_mismatch_1_run = disruption(54, cleanScript[54].with("cause", "mismatch").with("target", "exclusive").with("source", "B"))
  run retain_mismatch_2_run = disruption(54, cleanScript[54].with("cause", "mismatch").with("target", "writes").with("source", "B"))
  run retain_mismatch_3_run = disruption(54, cleanScript[54].with("cause", "mismatch").with("target", "sync").with("source", "B"))
  run retain_mismatch_4_run = disruption(54, cleanScript[54].with("cause", "mismatch").with("target", "close").with("source", "B"))
  run retain_mismatch_5_run = disruption(54, cleanScript[54].with("cause", "mismatch").with("target", "readback").with("source", "B"))
  run retain_mismatch_6_run = disruption(54, cleanScript[54].with("cause", "mismatch").with("target", "candidateCap").with("source", "B"))
  run retain_checkError_1_run = disruption(54, cleanScript[54].with("cause", "checkError").with("target", "exclusive"))
  run retain_checkError_2_run = disruption(54, cleanScript[54].with("cause", "checkError").with("target", "writes"))
  run retain_checkError_3_run = disruption(54, cleanScript[54].with("cause", "checkError").with("target", "sync"))
  run retain_checkError_4_run = disruption(54, cleanScript[54].with("cause", "checkError").with("target", "close"))
  run retain_checkError_5_run = disruption(54, cleanScript[54].with("cause", "checkError").with("target", "readback"))
  run retain_checkError_6_run = disruption(54, cleanScript[54].with("cause", "checkError").with("target", "candidateCap"))
  run retain_syncError_1_run = disruption(54, cleanScript[54].with("cause", "syncError").with("target", "exclusive"))
  run retain_syncError_2_run = disruption(54, cleanScript[54].with("cause", "syncError").with("target", "writes"))
  run retain_syncError_3_run = disruption(54, cleanScript[54].with("cause", "syncError").with("target", "sync"))
  run retain_syncError_4_run = disruption(54, cleanScript[54].with("cause", "syncError").with("target", "close"))
  run retain_syncError_5_run = disruption(54, cleanScript[54].with("cause", "syncError").with("target", "readback"))
  run retain_syncError_6_run = disruption(54, cleanScript[54].with("cause", "syncError").with("target", "candidateCap"))
  run retain_closeError_1_run = disruption(54, cleanScript[54].with("cause", "closeError").with("target", "exclusive"))
  run retain_closeError_2_run = disruption(54, cleanScript[54].with("cause", "closeError").with("target", "writes"))
  run retain_closeError_3_run = disruption(54, cleanScript[54].with("cause", "closeError").with("target", "sync"))
  run retain_closeError_4_run = disruption(54, cleanScript[54].with("cause", "closeError").with("target", "close"))
  run retain_closeError_5_run = disruption(54, cleanScript[54].with("cause", "closeError").with("target", "readback"))
  run retain_closeError_6_run = disruption(54, cleanScript[54].with("cause", "closeError").with("target", "candidateCap"))
  run receipt_incomplete_1_run = disruption(55, cleanScript[55].with("cause", "incomplete").with("target", "receipt"))
  run receipt_incomplete_2_run = disruption(55, cleanScript[55].with("cause", "incomplete").with("target", "logs"))
  run receipt_mismatch_1_run = disruption(55, cleanScript[55].with("cause", "mismatch").with("target", "receipt").with("source", "B"))
  run receipt_mismatch_2_run = disruption(55, cleanScript[55].with("cause", "mismatch").with("target", "logs").with("source", "B"))
  run receipt_checkError_1_run = disruption(55, cleanScript[55].with("cause", "checkError").with("target", "receipt"))
  run receipt_checkError_2_run = disruption(55, cleanScript[55].with("cause", "checkError").with("target", "logs"))
  run outer_nonzero_1_run = disruption(56, cleanScript[56].with("cause", "nonzero").with("target", "exit"))
  run outer_signal_1_run = disruption(56, cleanScript[56].with("cause", "signal").with("target", "exit"))
  run outer_checkError_1_run = disruption(56, cleanScript[56].with("cause", "checkError").with("target", "exit"))
  run pins_mismatch_1_run = disruption(57, cleanScript[57].with("cause", "mismatch").with("target", "coordinatorPins").with("source", "B"))
  run pins_mismatch_2_run = disruption(57, cleanScript[57].with("cause", "mismatch").with("target", "teardown").with("source", "B"))
  run pins_checkError_1_run = disruption(57, cleanScript[57].with("cause", "checkError").with("target", "coordinatorPins"))
  run pins_checkError_2_run = disruption(57, cleanScript[57].with("cause", "checkError").with("target", "teardown"))
  run pins_lostContainment_1_run = disruption(57, cleanScript[57].with("cause", "lostContainment").with("target", "coordinatorPins"))
  run pins_lostContainment_2_run = disruption(57, cleanScript[57].with("cause", "lostContainment").with("target", "teardown"))
  run reader_readerRefusal_1_run = disruption(58, cleanScript[58].with("cause", "readerRefusal").with("target", "LOG"))
  run reader_readerRefusal_2_run = disruption(58, cleanScript[58].with("cause", "readerRefusal").with("target", "ANCHORS"))
  run reader_readerUnavailable_1_run = disruption(58, cleanScript[58].with("cause", "readerUnavailable").with("target", "LOG"))
  run reader_readerUnavailable_2_run = disruption(58, cleanScript[58].with("cause", "readerUnavailable").with("target", "ANCHORS"))
  run reader_mismatch_1_run = disruption(58, cleanScript[58].with("cause", "mismatch").with("target", "LOG").with("source", "B"))
  run reader_mismatch_2_run = disruption(58, cleanScript[58].with("cause", "mismatch").with("target", "ANCHORS").with("source", "B"))
  run reader_checkError_1_run = disruption(58, cleanScript[58].with("cause", "checkError").with("target", "LOG"))
  run reader_checkError_2_run = disruption(58, cleanScript[58].with("cause", "checkError").with("target", "ANCHORS"))
  run e_reserved_r_slot60_run = disruption(5, cleanScript[5].with("cause", "reservedEnd").with("handle", "R").with("target", "slot60"))
  run e_reserved_w_slot60_run = disruption(5, cleanScript[5].with("cause", "reservedEnd").with("handle", "W").with("target", "slot60"))
  run e_reserved_r_slot61_run = disruption(5, cleanScript[5].with("cause", "reservedEnd").with("handle", "R").with("target", "slot61"))
  run e_reserved_w_slot61_run = disruption(5, cleanScript[5].with("cause", "reservedEnd").with("handle", "W").with("target", "slot61"))
  run e_allocate_fault_1_run = disruption(5, cleanScript[5].with("cause", "limit").with("target", "pipe/before"))
  run e_allocate_fault_2_run = disruption(5, cleanScript[5].with("cause", "pipeError").with("target", "pipe/before"))
  run e_allocate_fault_3_run = disruption(5, cleanScript[5].with("cause", "interruptedBefore").with("target", "pipe/before"))
  run e_allocate_fault_4_run = disruption(5, cleanScript[5].with("cause", "interruptedAfter").with("target", "pipe/after"))
  run e_lift_fault_1_run = disruption(7, cleanScript[7].with("cause", "liftError").with("target", "duplicate/before"))
  run e_lift_fault_2_run = disruption(7, cleanScript[7].with("cause", "limit").with("target", "duplicate/before"))
  run e_lift_fault_3_run = disruption(7, cleanScript[7].with("cause", "interruptedBefore").with("target", "duplicate/before"))
  run e_lift_fault_4_run = disruption(7, cleanScript[7].with("cause", "interruptedAfter").with("target", "duplicate/after"))
  run e_lift_fault_5_run = disruption(7, cleanScript[7].with("cause", "wrongLift").with("target", "duplicate/differentNumber"))
  run e_send_fault_1_run = disruption(40, cleanScript[40].with("cause", "lostWriter").with("target", "before").with("shape", n))
  run e_send_fault_2_run = disruption(40, cleanScript[40].with("cause", "expired").with("target", "before").with("shape", n))
  run e_send_fault_3_run = disruption(40, cleanScript[40].with("cause", "expired").with("target", "after"))
  run e_send_fault_4_run = disruption(40, cleanScript[40].with("cause", "zeroWrite").with("target", "write"))
  run e_send_fault_5_run = disruption(40, cleanScript[40].with("cause", "shortWrite").with("target", "write"))
  run e_send_fault_6_run = disruption(40, cleanScript[40].with("cause", "wouldBlock").with("target", "write"))
  run e_send_fault_7_run = disruption(40, cleanScript[40].with("cause", "brokenPipe").with("target", "write"))
  run e_send_fault_8_run = disruption(40, cleanScript[40].with("cause", "interruptedIO").with("target", "write"))
  run e_read_fault_1_run = disruption(45, cleanScript[45].with("cause", "readError").with("target", "read").with("shape", n).with("progress", n))
  run e_read_fault_2_run = disruption(45, cleanScript[45].with("cause", "interruptedIO").with("target", "read").with("shape", n).with("progress", n))
  run e_read_fault_3_run = disruption(45, cleanScript[45].with("cause", "wouldBlock").with("target", "read").with("shape", n).with("progress", n))
  run e_read_fault_4_run = disruption(45, cleanScript[45].with("cause", "expired").with("target", "before").with("shape", n).with("progress", n))
  run e_read_fault_5_run = disruption(45, cleanScript[45].with("cause", "expired").with("target", "after").with("shape", n).with("progress", n))
  run e_group_fault_1_run = disruption(44, cleanScript[44].with("cause", "groupAlive").with("target", "groupLifetime"))
  run e_group_fault_2_run = disruption(44, cleanScript[44].with("cause", "reusedPid").with("target", "groupLifetime").with("source", "B"))
  run e_group_fault_3_run = disruption(44, cleanScript[44].with("cause", "lostContainment").with("target", "groupLifetime"))
  run e_drop_w_closeError_run = disruption(8, cleanScript[8].with("cause", "closeError"))
  run e_drop_w_closeInterrupted_run = disruption(8, cleanScript[8].with("cause", "closeInterrupted"))
  run e_drop_t_closeError_run = disruption(10, cleanScript[10].with("cause", "closeError"))
  run e_drop_t_closeInterrupted_run = disruption(10, cleanScript[10].with("cause", "closeInterrupted"))
  run e_drop_c_closeError_run = disruption(41, cleanScript[41].with("cause", "closeError"))
  run e_drop_c_closeInterrupted_run = disruption(41, cleanScript[41].with("cause", "closeInterrupted"))
  run e_drop_r_closeError_run = disruption(48, cleanScript[48].with("cause", "closeError"))
  run e_drop_r_closeInterrupted_run = disruption(48, cleanScript[48].with("cause", "closeInterrupted"))
  run e_spawn_fault_1_run = disruption(9, cleanScript[9].with("cause", "spawnError").with("target", "creation/before").with("source", n))
  run e_spawn_fault_2_run = disruption(9, cleanScript[9].with("cause", "interruptedBefore").with("target", "creation/before").with("source", n))
  run e_spawn_fault_3_run = disruption(9, cleanScript[9].with("cause", "interruptedAfter").with("target", "creation/after"))
  run e_adopt_fault_1_run = disruption(11, cleanScript[11].with("cause", "badFlags").with("target", "writeOnly").with("source", "B"))
  run e_adopt_fault_2_run = disruption(11, cleanScript[11].with("cause", "badFlags").with("target", "nonblocking").with("source", "B"))
  run e_adopt_fault_3_run = disruption(11, cleanScript[11].with("cause", "badType").with("target", "fifo").with("source", "B"))
  run e_adopt_fault_4_run = disruption(11, cleanScript[11].with("cause", "badScript").with("target", "script").with("source", "B"))
  run e_adopt_fault_5_run = disruption(11, cleanScript[11].with("cause", "badScript").with("target", "physicalInterpreter").with("source", "B"))
  run e_adopt_fault_6_run = disruption(11, cleanScript[11].with("cause", "badOperands").with("target", "operands").with("source", "B"))
  run e_adopt_fault_7_run = disruption(11, cleanScript[11].with("cause", "badOperands").with("target", "environment").with("source", "B"))
  run e_adopt_fault_8_run = disruption(11, cleanScript[11].with("cause", "wrongParent").with("target", "immediateParent").with("source", "B"))
  run e_adopt_fault_9_run = disruption(11, cleanScript[11].with("cause", "wrongChild").with("target", "child").with("source", "B"))
  run e_adopt_fault_10_run = disruption(11, cleanScript[11].with("cause", "wrongPipe").with("target", "writerOrigin").with("source", "B"))
  run e_adopt_fault_11_run = disruption(11, cleanScript[11].with("cause", "changedBirth").with("target", "parentBirth").with("source", "B"))
  run e_adopt_fault_12_run = disruption(11, cleanScript[11].with("cause", "changedGroup").with("target", "parentGroup").with("source", "B"))
  run e_adopt_fault_13_run = disruption(11, cleanScript[11].with("cause", "changedGroup").with("target", "childGroup").with("source", "B"))
  run e_wait_fault_1_run = disruption(43, cleanScript[43].with("cause", "waitError").with("target", "before"))
  run e_wait_fault_2_run = disruption(43, cleanScript[43].with("cause", "interruptedWait").with("target", "before"))
  run d_reserved_r_slot60_run = disruption(15, cleanScript[15].with("cause", "reservedEnd").with("handle", "R").with("target", "slot60"))
  run d_reserved_w_slot60_run = disruption(15, cleanScript[15].with("cause", "reservedEnd").with("handle", "W").with("target", "slot60"))
  run d_reserved_r_slot61_run = disruption(15, cleanScript[15].with("cause", "reservedEnd").with("handle", "R").with("target", "slot61"))
  run d_reserved_w_slot61_run = disruption(15, cleanScript[15].with("cause", "reservedEnd").with("handle", "W").with("target", "slot61"))
  run d_allocate_fault_1_run = disruption(15, cleanScript[15].with("cause", "limit").with("target", "pipe/before"))
  run d_allocate_fault_2_run = disruption(15, cleanScript[15].with("cause", "pipeError").with("target", "pipe/before"))
  run d_allocate_fault_3_run = disruption(15, cleanScript[15].with("cause", "interruptedBefore").with("target", "pipe/before"))
  run d_allocate_fault_4_run = disruption(15, cleanScript[15].with("cause", "interruptedAfter").with("target", "pipe/after"))
  run d_lift_fault_1_run = disruption(17, cleanScript[17].with("cause", "liftError").with("target", "duplicate/before"))
  run d_lift_fault_2_run = disruption(17, cleanScript[17].with("cause", "limit").with("target", "duplicate/before"))
  run d_lift_fault_3_run = disruption(17, cleanScript[17].with("cause", "interruptedBefore").with("target", "duplicate/before"))
  run d_lift_fault_4_run = disruption(17, cleanScript[17].with("cause", "interruptedAfter").with("target", "duplicate/after"))
  run d_lift_fault_5_run = disruption(17, cleanScript[17].with("cause", "wrongLift").with("target", "duplicate/differentNumber"))
  run d_send_fault_1_run = disruption(26, cleanScript[26].with("cause", "lostWriter").with("target", "before").with("shape", n))
  run d_send_fault_2_run = disruption(26, cleanScript[26].with("cause", "expired").with("target", "before").with("shape", n))
  run d_send_fault_3_run = disruption(26, cleanScript[26].with("cause", "expired").with("target", "after"))
  run d_send_fault_4_run = disruption(26, cleanScript[26].with("cause", "zeroWrite").with("target", "write"))
  run d_send_fault_5_run = disruption(26, cleanScript[26].with("cause", "shortWrite").with("target", "write"))
  run d_send_fault_6_run = disruption(26, cleanScript[26].with("cause", "wouldBlock").with("target", "write"))
  run d_send_fault_7_run = disruption(26, cleanScript[26].with("cause", "brokenPipe").with("target", "write"))
  run d_send_fault_8_run = disruption(26, cleanScript[26].with("cause", "interruptedIO").with("target", "write"))
  run d_read_fault_1_run = disruption(31, cleanScript[31].with("cause", "readError").with("target", "read").with("shape", n).with("progress", n))
  run d_read_fault_2_run = disruption(31, cleanScript[31].with("cause", "interruptedIO").with("target", "read").with("shape", n).with("progress", n))
  run d_read_fault_3_run = disruption(31, cleanScript[31].with("cause", "wouldBlock").with("target", "read").with("shape", n).with("progress", n))
  run d_read_fault_4_run = disruption(31, cleanScript[31].with("cause", "expired").with("target", "before").with("shape", n).with("progress", n))
  run d_read_fault_5_run = disruption(31, cleanScript[31].with("cause", "expired").with("target", "after").with("shape", n).with("progress", n))
  run d_group_fault_1_run = disruption(30, cleanScript[30].with("cause", "groupAlive").with("target", "groupLifetime"))
  run d_group_fault_2_run = disruption(30, cleanScript[30].with("cause", "reusedPid").with("target", "groupLifetime").with("source", "B"))
  run d_group_fault_3_run = disruption(30, cleanScript[30].with("cause", "lostContainment").with("target", "groupLifetime"))
  run d_drop_w_closeError_run = disruption(18, cleanScript[18].with("cause", "closeError"))
  run d_drop_w_closeInterrupted_run = disruption(18, cleanScript[18].with("cause", "closeInterrupted"))
  run d_drop_t_closeError_run = disruption(20, cleanScript[20].with("cause", "closeError"))
  run d_drop_t_closeInterrupted_run = disruption(20, cleanScript[20].with("cause", "closeInterrupted"))
  run d_drop_c_closeError_run = disruption(27, cleanScript[27].with("cause", "closeError"))
  run d_drop_c_closeInterrupted_run = disruption(27, cleanScript[27].with("cause", "closeInterrupted"))
  run d_drop_r_closeError_run = disruption(34, cleanScript[34].with("cause", "closeError"))
  run d_drop_r_closeInterrupted_run = disruption(34, cleanScript[34].with("cause", "closeInterrupted"))
  run d_spawn_fault_1_run = disruption(19, cleanScript[19].with("cause", "spawnError").with("target", "creation/before").with("source", n))
  run d_spawn_fault_2_run = disruption(19, cleanScript[19].with("cause", "interruptedBefore").with("target", "creation/before").with("source", n))
  run d_spawn_fault_3_run = disruption(19, cleanScript[19].with("cause", "interruptedAfter").with("target", "creation/after"))
  run d_adopt_fault_1_run = disruption(21, cleanScript[21].with("cause", "badFlags").with("target", "writeOnly").with("source", "B"))
  run d_adopt_fault_2_run = disruption(21, cleanScript[21].with("cause", "badFlags").with("target", "nonblocking").with("source", "B"))
  run d_adopt_fault_3_run = disruption(21, cleanScript[21].with("cause", "badType").with("target", "fifo").with("source", "B"))
  run d_adopt_fault_4_run = disruption(21, cleanScript[21].with("cause", "badScript").with("target", "script").with("source", "B"))
  run d_adopt_fault_5_run = disruption(21, cleanScript[21].with("cause", "badScript").with("target", "physicalInterpreter").with("source", "B"))
  run d_adopt_fault_6_run = disruption(21, cleanScript[21].with("cause", "badOperands").with("target", "operands").with("source", "B"))
  run d_adopt_fault_7_run = disruption(21, cleanScript[21].with("cause", "badOperands").with("target", "environment").with("source", "B"))
  run d_adopt_fault_8_run = disruption(21, cleanScript[21].with("cause", "wrongParent").with("target", "immediateParent").with("source", "B"))
  run d_adopt_fault_9_run = disruption(21, cleanScript[21].with("cause", "wrongChild").with("target", "child").with("source", "B"))
  run d_adopt_fault_10_run = disruption(21, cleanScript[21].with("cause", "wrongPipe").with("target", "writerOrigin").with("source", "B"))
  run d_adopt_fault_11_run = disruption(21, cleanScript[21].with("cause", "changedBirth").with("target", "parentBirth").with("source", "B"))
  run d_adopt_fault_12_run = disruption(21, cleanScript[21].with("cause", "changedGroup").with("target", "parentGroup").with("source", "B"))
  run d_adopt_fault_13_run = disruption(21, cleanScript[21].with("cause", "changedGroup").with("target", "childGroup").with("source", "B"))
  run d_wait_fault_1_run = disruption(29, cleanScript[29].with("cause", "waitError").with("target", "before"))
  run d_wait_fault_2_run = disruption(29, cleanScript[29].with("cause", "interruptedWait").with("target", "before"))

  // All owner boundaries. The wait cursor is already live with T outstanding.
  run boundary_L_select_cancel_run = disruption(0, stim("cancel", n, "L", "select").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_select_die_run = disruption(0, stim("die", n, "L", "select").with("cause", "death").with("target", "process"))
  run boundary_L_select_lose_run = disruption(0, stim("lose", n, "L", "select").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_entry60_cancel_run = disruption(1, stim("cancel", n, "L", "entry60").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_entry60_die_run = disruption(1, stim("die", n, "L", "entry60").with("cause", "death").with("target", "process"))
  run boundary_L_entry60_lose_run = disruption(1, stim("lose", n, "L", "entry60").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_entry61_cancel_run = disruption(2, stim("cancel", n, "L", "entry61").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_entry61_die_run = disruption(2, stim("die", n, "L", "entry61").with("cause", "death").with("target", "process"))
  run boundary_L_entry61_lose_run = disruption(2, stim("lose", n, "L", "entry61").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_freezeL_cancel_run = disruption(3, stim("cancel", n, "L", "freezeL").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_freezeL_die_run = disruption(3, stim("die", n, "L", "freezeL").with("cause", "death").with("target", "process"))
  run boundary_L_freezeL_lose_run = disruption(3, stim("lose", n, "L", "freezeL").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_setupProbe_cancel_run = disruption(4, stim("cancel", n, "L", "setupProbe").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_setupProbe_die_run = disruption(4, stim("die", n, "L", "setupProbe").with("cause", "death").with("target", "process"))
  run boundary_L_setupProbe_lose_run = disruption(4, stim("lose", n, "L", "setupProbe").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_allocate_cancel_run = disruption(5, stim("cancel", n, "L", "allocate").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_allocate_die_run = disruption(5, stim("die", n, "L", "allocate").with("cause", "death").with("target", "process"))
  run boundary_L_allocate_lose_run = disruption(5, stim("lose", n, "L", "allocate").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_configure_cancel_run = disruption(6, stim("cancel", n, "L", "configure").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_configure_die_run = disruption(6, stim("die", n, "L", "configure").with("cause", "death").with("target", "process"))
  run boundary_L_configure_lose_run = disruption(6, stim("lose", n, "L", "configure").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_lift_cancel_run = disruption(7, stim("cancel", n, "L", "lift").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_lift_die_run = disruption(7, stim("die", n, "L", "lift").with("cause", "death").with("target", "process"))
  run boundary_L_lift_lose_run = disruption(7, stim("lose", n, "L", "lift").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_dropW_cancel_run = disruption(8, stim("cancel", n, "L", "dropW").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_dropW_die_run = disruption(8, stim("die", n, "L", "dropW").with("cause", "death").with("target", "process"))
  run boundary_L_dropW_lose_run = disruption(8, stim("lose", n, "L", "dropW").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_spawn_cancel_run = disruption(9, stim("cancel", n, "L", "spawn").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_spawn_die_run = disruption(9, stim("die", n, "L", "spawn").with("cause", "death").with("target", "process"))
  run boundary_L_spawn_lose_run = disruption(9, stim("lose", n, "L", "spawn").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_wait_cancel_run = disruption(10, stim("cancel", n, "L", "wait").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_wait_die_run = disruption(10, stim("die", n, "L", "wait").with("cause", "death").with("target", "process"))
  run boundary_L_wait_lose_run = disruption(10, stim("lose", n, "L", "wait").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_group_cancel_run = disruption(44, stim("cancel", n, "L", "group").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_group_die_run = disruption(44, stim("die", n, "L", "group").with("cause", "death").with("target", "process"))
  run boundary_L_group_lose_run = disruption(44, stim("lose", n, "L", "group").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_read_cancel_run = disruption(45, stim("cancel", n, "L", "read").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_read_die_run = disruption(45, stim("die", n, "L", "read").with("cause", "death").with("target", "process"))
  run boundary_L_read_lose_run = disruption(45, stim("lose", n, "L", "read").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_eof_cancel_run = disruption(46, stim("cancel", n, "L", "eof").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_eof_die_run = disruption(46, stim("die", n, "L", "eof").with("cause", "death").with("target", "process"))
  run boundary_L_eof_lose_run = disruption(46, stim("lose", n, "L", "eof").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_decode_cancel_run = disruption(47, stim("cancel", n, "L", "decode").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_decode_die_run = disruption(47, stim("die", n, "L", "decode").with("cause", "death").with("target", "process"))
  run boundary_L_decode_lose_run = disruption(47, stim("lose", n, "L", "decode").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_dropR_cancel_run = disruption(48, stim("cancel", n, "L", "dropR").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_dropR_die_run = disruption(48, stim("die", n, "L", "dropR").with("cause", "death").with("target", "process"))
  run boundary_L_dropR_lose_run = disruption(48, stim("lose", n, "L", "dropR").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_log_cancel_run = disruption(49, stim("cancel", n, "L", "log").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_log_die_run = disruption(49, stim("die", n, "L", "log").with("cause", "death").with("target", "process"))
  run boundary_L_log_lose_run = disruption(49, stim("lose", n, "L", "log").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_join_cancel_run = disruption(50, stim("cancel", n, "L", "join").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_join_die_run = disruption(50, stim("die", n, "L", "join").with("cause", "death").with("target", "process"))
  run boundary_L_join_lose_run = disruption(50, stim("lose", n, "L", "join").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_exitChecks_cancel_run = disruption(51, stim("cancel", n, "L", "exitChecks").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_exitChecks_die_run = disruption(51, stim("die", n, "L", "exitChecks").with("cause", "death").with("target", "process"))
  run boundary_L_exitChecks_lose_run = disruption(51, stim("lose", n, "L", "exitChecks").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_stack_cancel_run = disruption(52, stim("cancel", n, "L", "stack").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_stack_die_run = disruption(52, stim("die", n, "L", "stack").with("cause", "death").with("target", "process"))
  run boundary_L_stack_lose_run = disruption(52, stim("lose", n, "L", "stack").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_removeL_cancel_run = disruption(53, stim("cancel", n, "L", "removeL").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_removeL_die_run = disruption(53, stim("die", n, "L", "removeL").with("cause", "death").with("target", "process"))
  run boundary_L_removeL_lose_run = disruption(53, stim("lose", n, "L", "removeL").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_retain_cancel_run = disruption(54, stim("cancel", n, "L", "retain").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_retain_die_run = disruption(54, stim("die", n, "L", "retain").with("cause", "death").with("target", "process"))
  run boundary_L_retain_lose_run = disruption(54, stim("lose", n, "L", "retain").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_receipt_cancel_run = disruption(55, stim("cancel", n, "L", "receipt").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_receipt_die_run = disruption(55, stim("die", n, "L", "receipt").with("cause", "death").with("target", "process"))
  run boundary_L_receipt_lose_run = disruption(55, stim("lose", n, "L", "receipt").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_outer_cancel_run = disruption(56, stim("cancel", n, "L", "outer").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_outer_die_run = disruption(56, stim("die", n, "L", "outer").with("cause", "death").with("target", "process"))
  run boundary_L_outer_lose_run = disruption(56, stim("lose", n, "L", "outer").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_pins_cancel_run = disruption(57, stim("cancel", n, "L", "pins").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_pins_die_run = disruption(57, stim("die", n, "L", "pins").with("cause", "death").with("target", "process"))
  run boundary_L_pins_lose_run = disruption(57, stim("lose", n, "L", "pins").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_reader_cancel_run = disruption(58, stim("cancel", n, "L", "reader").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_reader_die_run = disruption(58, stim("die", n, "L", "reader").with("cause", "death").with("target", "process"))
  run boundary_L_reader_lose_run = disruption(58, stim("lose", n, "L", "reader").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_L_decide_cancel_run = disruption(59, stim("cancel", n, "L", "decide").with("cause", "cancelled").with("target", "decision/before"))
  run boundary_L_unwind_cancel_run = disrupted(vetoScript, stim("cancel", n, "L", "unwind").with("cause", "cancelled").with("target", "signal"))
  run boundary_L_unwind_die_run = disrupted(vetoScript, stim("die", n, "L", "unwind").with("cause", "death").with("target", "process"))
  run boundary_L_unwind_lose_run = disrupted(vetoScript, stim("lose", n, "L", "unwind").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_adopt_cancel_run = disruption(11, stim("cancel", n, "X", "adopt").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_adopt_die_run = disruption(11, stim("die", n, "X", "adopt").with("cause", "death").with("target", "process"))
  run boundary_X_adopt_lose_run = disruption(11, stim("lose", n, "X", "adopt").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_execCheck_cancel_run = disruption(12, stim("cancel", n, "X", "execCheck").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_execCheck_die_run = disruption(12, stim("die", n, "X", "execCheck").with("cause", "death").with("target", "process"))
  run boundary_X_execCheck_lose_run = disruption(12, stim("lose", n, "X", "execCheck").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_freezeX_cancel_run = disruption(13, stim("cancel", n, "X", "freezeX").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_freezeX_die_run = disruption(13, stim("die", n, "X", "freezeX").with("cause", "death").with("target", "process"))
  run boundary_X_freezeX_lose_run = disruption(13, stim("lose", n, "X", "freezeX").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_setupProbe_cancel_run = disruption(14, stim("cancel", n, "X", "setupProbe").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_setupProbe_die_run = disruption(14, stim("die", n, "X", "setupProbe").with("cause", "death").with("target", "process"))
  run boundary_X_setupProbe_lose_run = disruption(14, stim("lose", n, "X", "setupProbe").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_allocate_cancel_run = disruption(15, stim("cancel", n, "X", "allocate").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_allocate_die_run = disruption(15, stim("die", n, "X", "allocate").with("cause", "death").with("target", "process"))
  run boundary_X_allocate_lose_run = disruption(15, stim("lose", n, "X", "allocate").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_configure_cancel_run = disruption(16, stim("cancel", n, "X", "configure").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_configure_die_run = disruption(16, stim("die", n, "X", "configure").with("cause", "death").with("target", "process"))
  run boundary_X_configure_lose_run = disruption(16, stim("lose", n, "X", "configure").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_lift_cancel_run = disruption(17, stim("cancel", n, "X", "lift").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_lift_die_run = disruption(17, stim("die", n, "X", "lift").with("cause", "death").with("target", "process"))
  run boundary_X_lift_lose_run = disruption(17, stim("lose", n, "X", "lift").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_dropW_cancel_run = disruption(18, stim("cancel", n, "X", "dropW").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_dropW_die_run = disruption(18, stim("die", n, "X", "dropW").with("cause", "death").with("target", "process"))
  run boundary_X_dropW_lose_run = disruption(18, stim("lose", n, "X", "dropW").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_spawn_cancel_run = disruption(19, stim("cancel", n, "X", "spawn").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_spawn_die_run = disruption(19, stim("die", n, "X", "spawn").with("cause", "death").with("target", "process"))
  run boundary_X_spawn_lose_run = disruption(19, stim("lose", n, "X", "spawn").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_wait_cancel_run = disruption(20, stim("cancel", n, "X", "wait").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_wait_die_run = disruption(20, stim("die", n, "X", "wait").with("cause", "death").with("target", "process"))
  run boundary_X_wait_lose_run = disruption(20, stim("lose", n, "X", "wait").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_group_cancel_run = disruption(30, stim("cancel", n, "X", "group").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_group_die_run = disruption(30, stim("die", n, "X", "group").with("cause", "death").with("target", "process"))
  run boundary_X_group_lose_run = disruption(30, stim("lose", n, "X", "group").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_read_cancel_run = disruption(31, stim("cancel", n, "X", "read").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_read_die_run = disruption(31, stim("die", n, "X", "read").with("cause", "death").with("target", "process"))
  run boundary_X_read_lose_run = disruption(31, stim("lose", n, "X", "read").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_eof_cancel_run = disruption(32, stim("cancel", n, "X", "eof").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_eof_die_run = disruption(32, stim("die", n, "X", "eof").with("cause", "death").with("target", "process"))
  run boundary_X_eof_lose_run = disruption(32, stim("lose", n, "X", "eof").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_decode_cancel_run = disruption(33, stim("cancel", n, "X", "decode").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_decode_die_run = disruption(33, stim("die", n, "X", "decode").with("cause", "death").with("target", "process"))
  run boundary_X_decode_lose_run = disruption(33, stim("lose", n, "X", "decode").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_dropR_cancel_run = disruption(34, stim("cancel", n, "X", "dropR").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_dropR_die_run = disruption(34, stim("die", n, "X", "dropR").with("cause", "death").with("target", "process"))
  run boundary_X_dropR_lose_run = disruption(34, stim("lose", n, "X", "dropR").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_join_cancel_run = disruption(35, stim("cancel", n, "X", "join").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_join_die_run = disruption(35, stim("die", n, "X", "join").with("cause", "death").with("target", "process"))
  run boundary_X_join_lose_run = disruption(35, stim("lose", n, "X", "join").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_manifest_cancel_run = disruption(36, stim("cancel", n, "X", "manifest").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_manifest_die_run = disruption(36, stim("die", n, "X", "manifest").with("cause", "death").with("target", "process"))
  run boundary_X_manifest_lose_run = disruption(36, stim("lose", n, "X", "manifest").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_after_cancel_run = disruption(37, stim("cancel", n, "X", "after").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_after_die_run = disruption(37, stim("die", n, "X", "after").with("cause", "death").with("target", "process"))
  run boundary_X_after_lose_run = disruption(37, stim("lose", n, "X", "after").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_removeX_cancel_run = disruption(38, stim("cancel", n, "X", "removeX").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_removeX_die_run = disruption(38, stim("die", n, "X", "removeX").with("cause", "death").with("target", "process"))
  run boundary_X_removeX_lose_run = disruption(38, stim("lose", n, "X", "removeX").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_parentCheck_cancel_run = disruption(39, stim("cancel", n, "X", "parentCheck").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_parentCheck_die_run = disruption(39, stim("die", n, "X", "parentCheck").with("cause", "death").with("target", "process"))
  run boundary_X_parentCheck_lose_run = disruption(39, stim("lose", n, "X", "parentCheck").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_send_cancel_run = disruption(40, stim("cancel", n, "X", "send").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_send_die_run = disruption(40, stim("die", n, "X", "send").with("cause", "death").with("target", "process"))
  run boundary_X_send_lose_run = disruption(40, stim("lose", n, "X", "send").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_dropC_cancel_run = disruption(41, stim("cancel", n, "X", "dropC").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_dropC_die_run = disruption(41, stim("die", n, "X", "dropC").with("cause", "death").with("target", "process"))
  run boundary_X_dropC_lose_run = disruption(41, stim("lose", n, "X", "dropC").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_X_exit_cancel_run = disruption(42, stim("cancel", n, "X", "exit").with("cause", "cancelled").with("target", "signal"))
  run boundary_X_exit_die_run = disruption(42, stim("die", n, "X", "exit").with("cause", "death").with("target", "process"))
  run boundary_X_exit_lose_run = disruption(42, stim("lose", n, "X", "exit").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_adopt_cancel_run = disruption(21, stim("cancel", n, "Y", "adopt").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_adopt_die_run = disruption(21, stim("die", n, "Y", "adopt").with("cause", "death").with("target", "process"))
  run boundary_Y_adopt_lose_run = disruption(21, stim("lose", n, "Y", "adopt").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_execCheck_cancel_run = disruption(22, stim("cancel", n, "Y", "execCheck").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_execCheck_die_run = disruption(22, stim("die", n, "Y", "execCheck").with("cause", "death").with("target", "process"))
  run boundary_Y_execCheck_lose_run = disruption(22, stim("lose", n, "Y", "execCheck").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_measure_cancel_run = disruption(23, stim("cancel", n, "Y", "measure").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_measure_die_run = disruption(23, stim("die", n, "Y", "measure").with("cause", "death").with("target", "process"))
  run boundary_Y_measure_lose_run = disruption(23, stim("lose", n, "Y", "measure").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_finishY_cancel_run = disruption(24, stim("cancel", n, "Y", "finishY").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_finishY_die_run = disruption(24, stim("die", n, "Y", "finishY").with("cause", "death").with("target", "process"))
  run boundary_Y_finishY_lose_run = disruption(24, stim("lose", n, "Y", "finishY").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_parentCheck_cancel_run = disruption(25, stim("cancel", n, "Y", "parentCheck").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_parentCheck_die_run = disruption(25, stim("die", n, "Y", "parentCheck").with("cause", "death").with("target", "process"))
  run boundary_Y_parentCheck_lose_run = disruption(25, stim("lose", n, "Y", "parentCheck").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_send_cancel_run = disruption(26, stim("cancel", n, "Y", "send").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_send_die_run = disruption(26, stim("die", n, "Y", "send").with("cause", "death").with("target", "process"))
  run boundary_Y_send_lose_run = disruption(26, stim("lose", n, "Y", "send").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_dropC_cancel_run = disruption(27, stim("cancel", n, "Y", "dropC").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_dropC_die_run = disruption(27, stim("die", n, "Y", "dropC").with("cause", "death").with("target", "process"))
  run boundary_Y_dropC_lose_run = disruption(27, stim("lose", n, "Y", "dropC").with("cause", "lostContainment").with("target", "boundary"))
  run boundary_Y_exit_cancel_run = disruption(28, stim("cancel", n, "Y", "exit").with("cause", "cancelled").with("target", "signal"))
  run boundary_Y_exit_die_run = disruption(28, stim("die", n, "Y", "exit").with("cause", "death").with("target", "process"))
  run boundary_Y_exit_lose_run = disruption(28, stim("lose", n, "Y", "exit").with("cause", "lostContainment").with("target", "boundary"))

  // E acquisition, identity, stream, wait and interference challenges.
  run E_configure_R_setNonblocking_run = disruption(6, cleanScript[6].with("cause", "flagsError").with("handle", "R").with("target", "setNonblocking"))
  run E_configure_R_verifyNonblocking_run = disruption(6, cleanScript[6].with("cause", "flagsError").with("handle", "R").with("target", "verifyNonblocking"))
  run E_configure_R_verifyCloexec_run = disruption(6, cleanScript[6].with("cause", "flagsError").with("handle", "R").with("target", "verifyCloexec"))
  run E_configure_W_setNonblocking_run = disruption(6, cleanScript[6].with("cause", "flagsError").with("handle", "W").with("target", "setNonblocking"))
  run E_configure_W_verifyNonblocking_run = disruption(6, cleanScript[6].with("cause", "flagsError").with("handle", "W").with("target", "verifyNonblocking"))
  run E_configure_W_verifyCloexec_run = disruption(6, cleanScript[6].with("cause", "flagsError").with("handle", "W").with("target", "verifyCloexec"))
  run E_spawn_childBirth_run = disruption(9, cleanScript[9].with("cause", "changedBirth").with("source", "B").with("target", "childBirth"))
  run E_spawn_childGroup_run = disruption(9, cleanScript[9].with("cause", "changedGroup").with("source", "B").with("target", "childGroup"))
  run E_spawn_childParent_run = disruption(9, cleanScript[9].with("cause", "wrongParent").with("source", "B").with("target", "childParent"))
  run E_spawn_physicalInterpreter_run = disruption(9, cleanScript[9].with("cause", "checkError").with("source", "B").with("target", "physicalInterpreter"))
  run E_spawn_argv_run = disruption(9, cleanScript[9].with("cause", "checkError").with("source", "B").with("target", "argv"))
  run E_spawn_env_run = disruption(9, cleanScript[9].with("cause", "checkError").with("source", "B").with("target", "env"))
  run E_spawn_cwd_run = disruption(9, cleanScript[9].with("cause", "checkError").with("source", "B").with("target", "cwd"))
  run E_spawn_log_run = disruption(9, cleanScript[9].with("cause", "checkError").with("source", "B").with("target", "log"))
  run E_parentCheck_wrongParent_run = disruption(39, cleanScript[39].with("cause", "wrongParent").with("source", "B").with("target", "immediateParent"))
  run E_parentCheck_changedBirth_run = disruption(39, cleanScript[39].with("cause", "changedBirth").with("source", "B").with("target", "birth"))
  run E_parentCheck_changedGroup_run = disruption(39, cleanScript[39].with("cause", "changedGroup").with("source", "B").with("target", "group"))
  run E_parentCheck_badScript_run = disruption(39, cleanScript[39].with("cause", "badScript").with("source", "B").with("target", "physicalInterpreter"))
  run E_onward_run = disruption(12, cleanScript[12].with("cause", "onward").with("target", "passSet"))
  run E_missingCloexec_run = disrupted(cleanScript.slice(0, 11).append(cleanScript[11].with("cause", "missingCloexec").with("target", "verifyCloexec")), cleanScript[12])
  run E_badFrame_empty_run = disrupted(cleanScript.slice(0, 11).append(cleanScript[11].with("cause", "missing").with("source", n).with("target", "slot60")).concat(cleanScript.slice(42, 45)).append(cleanScript[46].with("site", "read")),
    cleanScript[47].with("shape", "empty").with("cause", "badFrame").with("target", "exactFrame"))
  run E_badFrame_prefix_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("shape", "prefix")).append(cleanScript[46]),
    cleanScript[47].with("shape", "prefix").with("cause", "badFrame").with("target", "exactFrame"))
  run E_badFrame_extra_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("shape", "extra")).append(cleanScript[46]),
    cleanScript[47].with("shape", "extra").with("cause", "badFrame").with("target", "exactFrame"))
  run E_badFrame_malformed_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("shape", "malformed")).append(cleanScript[46]),
    cleanScript[47].with("shape", "malformed").with("cause", "badFrame").with("target", "exactFrame"))
  run E_badFrame_other_kind_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("shape", "other-kind")).append(cleanScript[46]),
    cleanScript[47].with("shape", "other-kind").with("cause", "badFrame").with("target", "exactFrame"))
  run E_overflow_run = disruption(45, cleanScript[45].with("shape", "extra").with("progress", "overflow").with("target", "capPlusOne"))
  run E_continued_overflow_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("shape", "extra").with("progress", "partial")),
    cleanScript[45].with("shape", "extra").with("progress", "overflow").with("target", "capPlusOne"))
  run E_continuation_expired_before_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("progress", "partial")),
    cleanScript[45].with("site", "readContinuation").with("cause", "expired").with("target", "before").with("shape", n).with("progress", n))
  run E_continuation_expired_after_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("progress", "partial")),
    cleanScript[45].with("site", "readContinuation").with("cause", "expired").with("target", "after").with("shape", n).with("progress", n))
  run E_continuation_wouldBlock_read_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("progress", "partial")),
    cleanScript[45].with("site", "readContinuation").with("cause", "wouldBlock").with("target", "read").with("shape", n).with("progress", n))
  run E_continuation_readError_read_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("progress", "partial")),
    cleanScript[45].with("site", "readContinuation").with("cause", "readError").with("target", "read").with("shape", n).with("progress", n))
  run E_continuation_interruptedIO_read_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("progress", "partial")),
    cleanScript[45].with("site", "readContinuation").with("cause", "interruptedIO").with("target", "read").with("shape", n).with("progress", n))
  run E_missingEOF_run = disruption(46, cleanScript[46].with("cause", "missingEOF"))
  run E_wrongObject_run = disruption(45, cleanScript[45].with("cause", "wrongObject").with("source", "B"))
  run E_live_wait_challenge_run = disruption(42, cleanScript[45].with("site", "exit"))
  run E_join_substituted_run = disrupted(cleanScript.slice(0, 45).append(cleanScript[45].with("cause", "substituted").with("shape", "foreign-valid"))
    .append(cleanScript[46]).append(cleanScript[47].with("shape", "foreign-valid")).concat(cleanScript.slice(48, 50)),
    cleanScript[50].with("source", "B").with("cause", "substituted").with("target", "heldFacts"))
  run E_nonzero_run = disrupted(cleanScript.slice(0, 42).append(cleanScript[42].with("target", "nonzero")).append(cleanScript[43].with("target", "nonzero")),
    cleanScript[44].with("target", "nonzero/assured"))
  run E_nonzero_waitGap_run = disrupted(cleanScript.slice(0, 42).append(cleanScript[42].with("target", "nonzero")).append(cleanScript[43].with("target", "nonzero").with("cause", "waitGap")).append(cleanScript[43].with("target", "publish/nonzero")),
    cleanScript[44].with("target", "nonzero/assured"))
  run E_signal_run = disrupted(cleanScript.slice(0, 42).append(cleanScript[42].with("target", "signal")).append(cleanScript[43].with("target", "signal")),
    cleanScript[44].with("target", "signal/assured"))
  run E_signal_waitGap_run = disrupted(cleanScript.slice(0, 42).append(cleanScript[42].with("target", "signal")).append(cleanScript[43].with("target", "signal").with("cause", "waitGap")).append(cleanScript[43].with("target", "publish/signal")),
    cleanScript[44].with("target", "signal/assured"))
  run E_stray_open_run = disrupted(cleanScript.slice(0, 41).append(stim("leak", "E", "X", "dropC").with("handle", "C").with("source", "B").with("cause", "strayOpen").with("target", "writer"))
    .concat(cleanScript.slice(41, 46)), cleanScript[46].with("cause", "wouldBlock"))
  run E_stray_gone_run = disrupted(cleanScript.slice(0, 41).append(stim("leak", "E", "X", "dropC").with("handle", "C").with("source", "B").with("cause", "strayOpen").with("target", "writer"))
    .append(stim("leak", "E", "X", "dropC").with("handle", "C").with("source", "B").with("cause", "strayGone").with("target", "writer")).concat(cleanScript.slice(41, 59)), cleanScript[59])
  run E_stale_W_run = disrupted(cleanScript.slice(0, 9).append(stim("reuse", "E", "L", "release").with("handle", "W").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "E", "L", "release").with("handle", "W").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run E_stale_T_run = disrupted(cleanScript.slice(0, 11).append(stim("reuse", "E", "L", "release").with("handle", "T").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "E", "L", "release").with("handle", "T").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run E_stale_C_run = disrupted(cleanScript.slice(0, 42).append(stim("reuse", "E", "X", "release").with("handle", "C").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "E", "X", "release").with("handle", "C").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run E_stale_R_run = disrupted(cleanScript.slice(0, 49).append(stim("reuse", "E", "L", "release").with("handle", "R").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "E", "L", "release").with("handle", "R").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run E_duplicate_spawn_run = disruption(10, stim("repeat", "E", "L", "spawn").with("cause", "duplicate").with("source", "A"))
  run E_duplicate_send_run = disruption(41, stim("repeat", "E", "X", "send").with("cause", "duplicate").with("source", "A"))
  run E_duplicate_wait_run = disruption(44, stim("repeat", "E", "L", "wait").with("cause", "duplicate").with("source", "A"))
  run E_duplicate_read_run = disruption(46, stim("repeat", "E", "L", "read").with("cause", "duplicate").with("source", "A"))
  run E_duplicate_join_run = disruption(51, stim("repeat", "E", "L", "join").with("cause", "duplicate").with("source", "A"))
  run E_release_R_closeError_run = disrupted(cleanScript.slice(0, 6).append(lateCancel("L", "configure")),
    stim("release", "E", "L", "unwind").with("handle", "R").with("cause", "closeError"))
  run E_release_R_closeInterrupted_run = disrupted(cleanScript.slice(0, 6).append(lateCancel("L", "configure")),
    stim("release", "E", "L", "unwind").with("handle", "R").with("cause", "closeInterrupted"))
  run E_release_W_closeError_run = disrupted(cleanScript.slice(0, 6).append(lateCancel("L", "configure")),
    stim("release", "E", "L", "unwind").with("handle", "W").with("cause", "closeError"))
  run E_release_W_closeInterrupted_run = disrupted(cleanScript.slice(0, 6).append(lateCancel("L", "configure")),
    stim("release", "E", "L", "unwind").with("handle", "W").with("cause", "closeInterrupted"))
  run E_release_T_closeError_run = disrupted(cleanScript.slice(0, 8).append(lateCancel("L", "dropW")),
    stim("release", "E", "L", "unwind").with("handle", "T").with("cause", "closeError"))
  run E_release_T_closeInterrupted_run = disrupted(cleanScript.slice(0, 8).append(lateCancel("L", "dropW")),
    stim("release", "E", "L", "unwind").with("handle", "T").with("cause", "closeInterrupted"))
  run E_release_C_closeError_run = disrupted(cleanScript.slice(0, 11).append(lateCancel("X", "adopt")),
    stim("release", "E", "X", "unwind").with("handle", "C").with("cause", "closeError"))
  run E_release_C_closeInterrupted_run = disrupted(cleanScript.slice(0, 11).append(lateCancel("X", "adopt")),
    stim("release", "E", "X", "unwind").with("handle", "C").with("cause", "closeInterrupted"))

  // D acquisition, identity, stream, wait and interference challenges.
  run D_configure_R_setNonblocking_run = disruption(16, cleanScript[16].with("cause", "flagsError").with("handle", "R").with("target", "setNonblocking"))
  run D_configure_R_verifyNonblocking_run = disruption(16, cleanScript[16].with("cause", "flagsError").with("handle", "R").with("target", "verifyNonblocking"))
  run D_configure_R_verifyCloexec_run = disruption(16, cleanScript[16].with("cause", "flagsError").with("handle", "R").with("target", "verifyCloexec"))
  run D_configure_W_setNonblocking_run = disruption(16, cleanScript[16].with("cause", "flagsError").with("handle", "W").with("target", "setNonblocking"))
  run D_configure_W_verifyNonblocking_run = disruption(16, cleanScript[16].with("cause", "flagsError").with("handle", "W").with("target", "verifyNonblocking"))
  run D_configure_W_verifyCloexec_run = disruption(16, cleanScript[16].with("cause", "flagsError").with("handle", "W").with("target", "verifyCloexec"))
  run D_spawn_childBirth_run = disruption(19, cleanScript[19].with("cause", "changedBirth").with("source", "B").with("target", "childBirth"))
  run D_spawn_childGroup_run = disruption(19, cleanScript[19].with("cause", "changedGroup").with("source", "B").with("target", "childGroup"))
  run D_spawn_childParent_run = disruption(19, cleanScript[19].with("cause", "wrongParent").with("source", "B").with("target", "childParent"))
  run D_spawn_physicalInterpreter_run = disruption(19, cleanScript[19].with("cause", "checkError").with("source", "B").with("target", "physicalInterpreter"))
  run D_spawn_argv_run = disruption(19, cleanScript[19].with("cause", "checkError").with("source", "B").with("target", "argv"))
  run D_spawn_env_run = disruption(19, cleanScript[19].with("cause", "checkError").with("source", "B").with("target", "env"))
  run D_spawn_cwd_run = disruption(19, cleanScript[19].with("cause", "checkError").with("source", "B").with("target", "cwd"))
  run D_spawn_log_run = disruption(19, cleanScript[19].with("cause", "checkError").with("source", "B").with("target", "log"))
  run D_parentCheck_wrongParent_run = disruption(25, cleanScript[25].with("cause", "wrongParent").with("source", "B").with("target", "immediateParent"))
  run D_parentCheck_changedBirth_run = disruption(25, cleanScript[25].with("cause", "changedBirth").with("source", "B").with("target", "birth"))
  run D_parentCheck_changedGroup_run = disruption(25, cleanScript[25].with("cause", "changedGroup").with("source", "B").with("target", "group"))
  run D_parentCheck_badScript_run = disruption(25, cleanScript[25].with("cause", "badScript").with("source", "B").with("target", "physicalInterpreter"))
  run D_onward_run = disruption(22, cleanScript[22].with("cause", "onward").with("target", "passSet"))
  run D_missingCloexec_run = disrupted(cleanScript.slice(0, 21).append(cleanScript[21].with("cause", "missingCloexec").with("target", "verifyCloexec")), cleanScript[22])
  run D_badFrame_empty_run = disrupted(cleanScript.slice(0, 21).append(cleanScript[21].with("cause", "missing").with("source", n).with("target", "slot61")).concat(cleanScript.slice(28, 31)).append(cleanScript[32].with("site", "read")),
    cleanScript[33].with("shape", "empty").with("cause", "badFrame").with("target", "exactFrame"))
  run D_badFrame_prefix_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("shape", "prefix")).append(cleanScript[32]),
    cleanScript[33].with("shape", "prefix").with("cause", "badFrame").with("target", "exactFrame"))
  run D_badFrame_extra_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("shape", "extra")).append(cleanScript[32]),
    cleanScript[33].with("shape", "extra").with("cause", "badFrame").with("target", "exactFrame"))
  run D_badFrame_malformed_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("shape", "malformed")).append(cleanScript[32]),
    cleanScript[33].with("shape", "malformed").with("cause", "badFrame").with("target", "exactFrame"))
  run D_badFrame_other_kind_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("shape", "other-kind")).append(cleanScript[32]),
    cleanScript[33].with("shape", "other-kind").with("cause", "badFrame").with("target", "exactFrame"))
  run D_overflow_run = disruption(31, cleanScript[31].with("shape", "extra").with("progress", "overflow").with("target", "capPlusOne"))
  run D_continued_overflow_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("shape", "extra").with("progress", "partial")),
    cleanScript[31].with("shape", "extra").with("progress", "overflow").with("target", "capPlusOne"))
  run D_continuation_expired_before_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("progress", "partial")),
    cleanScript[31].with("site", "readContinuation").with("cause", "expired").with("target", "before").with("shape", n).with("progress", n))
  run D_continuation_expired_after_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("progress", "partial")),
    cleanScript[31].with("site", "readContinuation").with("cause", "expired").with("target", "after").with("shape", n).with("progress", n))
  run D_continuation_wouldBlock_read_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("progress", "partial")),
    cleanScript[31].with("site", "readContinuation").with("cause", "wouldBlock").with("target", "read").with("shape", n).with("progress", n))
  run D_continuation_readError_read_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("progress", "partial")),
    cleanScript[31].with("site", "readContinuation").with("cause", "readError").with("target", "read").with("shape", n).with("progress", n))
  run D_continuation_interruptedIO_read_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("progress", "partial")),
    cleanScript[31].with("site", "readContinuation").with("cause", "interruptedIO").with("target", "read").with("shape", n).with("progress", n))
  run D_missingEOF_run = disruption(32, cleanScript[32].with("cause", "missingEOF"))
  run D_wrongObject_run = disruption(31, cleanScript[31].with("cause", "wrongObject").with("source", "B"))
  run D_live_wait_challenge_run = disruption(28, cleanScript[31].with("site", "exit"))
  run D_join_substituted_run = disrupted(cleanScript.slice(0, 31).append(cleanScript[31].with("cause", "substituted").with("shape", "foreign-valid"))
    .append(cleanScript[32]).append(cleanScript[33].with("shape", "foreign-valid")).concat(cleanScript.slice(34, 35)),
    cleanScript[35].with("source", "B").with("cause", "substituted").with("target", "heldFacts"))
  run D_nonzero_run = disrupted(cleanScript.slice(0, 28).append(cleanScript[28].with("target", "nonzero")).append(cleanScript[29].with("target", "nonzero")),
    cleanScript[30].with("target", "nonzero/assured"))
  run D_nonzero_waitGap_run = disrupted(cleanScript.slice(0, 28).append(cleanScript[28].with("target", "nonzero")).append(cleanScript[29].with("target", "nonzero").with("cause", "waitGap")).append(cleanScript[29].with("target", "publish/nonzero")),
    cleanScript[30].with("target", "nonzero/assured"))
  run D_signal_run = disrupted(cleanScript.slice(0, 28).append(cleanScript[28].with("target", "signal")).append(cleanScript[29].with("target", "signal")),
    cleanScript[30].with("target", "signal/assured"))
  run D_signal_waitGap_run = disrupted(cleanScript.slice(0, 28).append(cleanScript[28].with("target", "signal")).append(cleanScript[29].with("target", "signal").with("cause", "waitGap")).append(cleanScript[29].with("target", "publish/signal")),
    cleanScript[30].with("target", "signal/assured"))
  run D_stray_open_run = disrupted(cleanScript.slice(0, 27).append(stim("leak", "D", "Y", "dropC").with("handle", "C").with("source", "B").with("cause", "strayOpen").with("target", "writer"))
    .concat(cleanScript.slice(27, 32)), cleanScript[32].with("cause", "wouldBlock"))
  run D_stray_gone_run = disrupted(cleanScript.slice(0, 27).append(stim("leak", "D", "Y", "dropC").with("handle", "C").with("source", "B").with("cause", "strayOpen").with("target", "writer"))
    .append(stim("leak", "D", "Y", "dropC").with("handle", "C").with("source", "B").with("cause", "strayGone").with("target", "writer")).concat(cleanScript.slice(27, 59)), cleanScript[59])
  run D_stale_W_run = disrupted(cleanScript.slice(0, 19).append(stim("reuse", "D", "X", "release").with("handle", "W").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "D", "X", "release").with("handle", "W").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run D_stale_T_run = disrupted(cleanScript.slice(0, 21).append(stim("reuse", "D", "X", "release").with("handle", "T").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "D", "X", "release").with("handle", "T").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run D_stale_C_run = disrupted(cleanScript.slice(0, 28).append(stim("reuse", "D", "Y", "release").with("handle", "C").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "D", "Y", "release").with("handle", "C").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run D_stale_R_run = disrupted(cleanScript.slice(0, 35).append(stim("reuse", "D", "X", "release").with("handle", "R").with("source", "B").with("cause", "reusedNumber").with("target", "number")),
    stim("repeat", "D", "X", "release").with("handle", "R").with("source", "B").with("cause", "staleUse").with("target", "number"))
  run D_duplicate_spawn_run = disruption(20, stim("repeat", "D", "X", "spawn").with("cause", "duplicate").with("source", "A"))
  run D_duplicate_send_run = disruption(27, stim("repeat", "D", "Y", "send").with("cause", "duplicate").with("source", "A"))
  run D_duplicate_wait_run = disruption(30, stim("repeat", "D", "X", "wait").with("cause", "duplicate").with("source", "A"))
  run D_duplicate_read_run = disruption(32, stim("repeat", "D", "X", "read").with("cause", "duplicate").with("source", "A"))
  run D_duplicate_join_run = disruption(36, stim("repeat", "D", "X", "join").with("cause", "duplicate").with("source", "A"))
  run D_release_R_closeError_run = disrupted(cleanScript.slice(0, 16).append(lateCancel("X", "configure")),
    stim("release", "D", "X", "unwind").with("handle", "R").with("cause", "closeError"))
  run D_release_R_closeInterrupted_run = disrupted(cleanScript.slice(0, 16).append(lateCancel("X", "configure")),
    stim("release", "D", "X", "unwind").with("handle", "R").with("cause", "closeInterrupted"))
  run D_release_W_closeError_run = disrupted(cleanScript.slice(0, 16).append(lateCancel("X", "configure")),
    stim("release", "D", "X", "unwind").with("handle", "W").with("cause", "closeError"))
  run D_release_W_closeInterrupted_run = disrupted(cleanScript.slice(0, 16).append(lateCancel("X", "configure")),
    stim("release", "D", "X", "unwind").with("handle", "W").with("cause", "closeInterrupted"))
  run D_release_T_closeError_run = disrupted(cleanScript.slice(0, 18).append(lateCancel("X", "dropW")),
    stim("release", "D", "X", "unwind").with("handle", "T").with("cause", "closeError"))
  run D_release_T_closeInterrupted_run = disrupted(cleanScript.slice(0, 18).append(lateCancel("X", "dropW")),
    stim("release", "D", "X", "unwind").with("handle", "T").with("cause", "closeInterrupted"))
  run D_release_C_closeError_run = disrupted(cleanScript.slice(0, 21).append(lateCancel("Y", "adopt")),
    stim("release", "D", "Y", "unwind").with("handle", "C").with("cause", "closeError"))
  run D_release_C_closeInterrupted_run = disrupted(cleanScript.slice(0, 21).append(lateCancel("Y", "adopt")),
    stim("release", "D", "Y", "unwind").with("handle", "C").with("cause", "closeInterrupted"))

  // A signal request races child work. Observe a real send and exit
  // before the failed parent publishes the kernel outcome during cleanup.
  pure def race(e: Lane, index: int, outcome: str): List[Stimulus] = {
    val cancel = lateCancel(e.parent, "wait")
    val stop = stim("stop", e.edge, e.parent, "unwind").with("source", "A")
      .with("target", if (e.edge == "E") "TERM" else "KILL")
    val reap = stim("reap", e.edge, e.parent, "unwind").with("source", "A")
    cleanScript.slice(0, index).append(cancel).append(cancel).append(stop)
      .concat(cleanScript.slice(index, index + 2)).append(cleanScript[index + 2].with("target", outcome))
      .append(reap.with("cause", "waitGap").with("target", outcome))
  }
  action racingGap(e: Lane, index: int, outcome: str): bool =
    init.then(play(race(e, index, outcome), n))
      .expect(safe and full.state.get(ed(e, "waitDebt"))._1 == yes
        and full.state.get(ed(e, "fullWrite"))._1 == yes and full.state.get(ed(e, "status"))._1 == n
        and full.state.get(ed(e, "reapCount"))._1 == "1")
      .then(cleanupTail).expect(safe and full.state.get(g("disposition"))._1 == refused
        and full.state.get(ed(e, "status"))._1 == outcome and full.state.get(ed(e, "drained"))._1 == yes)
  run race_D_zero_run = racingGap(D, 26, "zero")
  run race_D_nonzero_run = racingGap(D, 26, "nonzero")
  run race_D_signal_run = racingGap(D, 26, "signal")
  run race_E_zero_run = racingGap(E, 40, "zero")
  run race_E_nonzero_run = racingGap(E, 40, "nonzero")
  run race_E_signal_run = racingGap(E, 40, "signal")
  run delayed_export_transfer_run = init.then(play(cleanScript.slice(0, 10)
    .concat(cleanScript.slice(11, 43)).append(cleanScript[10]).concat(cleanScript.slice(43, 60)), n))
    .expect(safe and matched)
  run nested_stop_run = disruption(24, lateCancel("L", "wait"))
  run unknown_E_run = disrupted(cleanScript.slice(0, 11).append(stim("lose", n, "L", "wait")
    .with("cause", "lostContainment").with("target", "boundary")),
    stim("reap", "E", "L", "unwind").with("source", "B").with("cause", "waitError").with("target", "ownerUnavailable"))
  run unknown_D_run = disrupted(cleanScript.slice(0, 21).append(stim("lose", n, "X", "wait")
    .with("cause", "lostContainment").with("target", "boundary")),
    stim("reap", "D", "X", "unwind").with("source", "B").with("cause", "waitError").with("target", "ownerUnavailable"))

  run maximum_D_wrongObject_run = disrupted(throughFinish.concat(returnScript(D, "maximum").slice(0, 6)),
    returnScript(D, "maximum")[6].with("source", "B").with("cause", "wrongObject"))
  run maximum_D_live_run = disrupted(throughFinish.concat(returnScript(D, "maximum").slice(0, 3)),
    returnScript(D, "maximum")[6].with("site", "exit"))
  run maximum_E_wrongObject_run = disrupted(cleanScript.slice(0, 39).concat(returnScript(E, "maximum").slice(0, 6)),
    returnScript(E, "maximum")[6].with("source", "B").with("cause", "wrongObject"))
  run maximum_E_live_run = disrupted(cleanScript.slice(0, 39).concat(returnScript(E, "maximum").slice(0, 3)),
    returnScript(E, "maximum")[6].with("site", "exit"))
}
