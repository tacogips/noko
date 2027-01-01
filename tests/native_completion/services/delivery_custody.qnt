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
      .concat(noDebt).concat(certain).append(is(g("unavailable"), n))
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
        fixed(settle.with("target", "confirmed"), seal.concat(noDebt).concat(certain).append(is(g("unavailable"), n)),
          finish(settle, "refused"), refused),
        fixed(settle.with("target", "lost"), seal.append(is(g("containment"), "lost")),
          finish(settle, "unavailable"), unavailable),
        fixed(settle.with("target", "unavailable"), seal.concat(noDebt).append(is(g("unavailable"), yes)),
          finish(settle, "unavailable"), unavailable),
        fixed(settle.with("target", "cleanupError"), seal.concat(noDebt).append(is(g("cleanupError"), yes)),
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
    lanes.foldl(entryRows.concat(childFacts).concat(postRows)
      .concat(decisionRows(deletion)).concat(boundaryRows).concat(cleanupGlobal), (rows, e) =>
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
}
