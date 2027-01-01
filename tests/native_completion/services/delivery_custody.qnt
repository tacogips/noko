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
    votes: List[Test], edits: List[Edit], audit: List[Test], result: str
  }
  type Request = { input: Stimulus, offered: List[Test], cases: List[Case] }
  type Lane = { edge: str, parent: str, child: str, slot: str, occupied: str }
  type Proof = { tag: Tag, row: Cell, error: bool }

  pure val n = "none"
  pure val yes = "yes"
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
  pure def g(field: str): Tag = ("global", n, field)
  pure def own(actor: str, field: str): Tag = (actor, n, field)
  pure def ed(e: Lane, field: str): Tag = (e.edge, n, field)
  pure def h(e: Lane, handle: str, field: str): Tag = (e.edge, handle, field)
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
  pure def put(k: Tag, v: str): Edit = { tag: k, mode: "put", value: cell(v) }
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
  pure def advance(actor: str, next: str): Edit = put(own(actor, "cut"), next)
  pure def markFailure(i: Stimulus, cause: str): List[Edit] = [
    put(g("veto"), yes), put(own(i.actor, "failed"), yes),
    { tag: g("firstFailure"), mode: "first", value: ("failed", i.site, cause) }
  ]
  pure def branch(votes: List[Test], edits: List[Edit], audit: List[Test], result: str): Case =
    { votes: votes, edits: edits, audit: audit, result: result }
  pure def fixed(i: Stimulus, offered: List[Test], edits: List[Edit], audit: List[Test], outcome: str): Request =
    { input: i, offered: offered, cases: [branch([], edits, audit, outcome)] }
  pure def fail(i: Stimulus, offered: List[Test], edits: List[Edit], outcome: str): Request =
    fixed(i, offered, edits.concat(markFailure(i, i.cause))
      .concat(if (outcome == unavailable) [put(g("unavailable"), yes)] else [])
      .concat(if (i.cause == "cleanupError" or i.cause == "closeError" or i.cause == "closeInterrupted")
        [put(g("cleanupError"), yes)] else []), [], outcome)

  // The complement is partitioned by the first false vote in declaration order.
  // The audit list is kept even when a control deletes a vote. A rejected
  // operation never carries its admitted effect or its effect audit.
  pure def guarded(i: Stimulus, offered: List[Test], votes: List[(str, Test)],
                   edits: List[Edit], audit: List[Test], deletion: str): Request = {
    val active = votes.select(pair => pair._1 == n or pair._1 != deletion)
    val checks = active.foldl([], (ps, pair) => ps.append(pair._2))
    val alternatives = checks.foldl({ prefix: [], rows: [] }, (out, check) => {
      val denial = branch(out.prefix.append(neg(check)),
        markFailure(i, if (i.cause == n) "checkError" else i.cause), [], refused)
      { prefix: out.prefix.append(check), rows: out.rows.append(denial) }
    }).rows
    // Build in index order: the ordering of a set cannot be used as a priority.
    { input: i, offered: offered,
      cases: [branch(checks, edits, audit, ok)].concat(alternatives) }
  }
  pure def ordinary(i: Stimulus, offered: List[Test], ps: List[Test], es: List[Edit], audit: List[Test]): Request =
    guarded(i, offered, ps.foldl([], (vs, p) => vs.append((n, p))), es, audit, n)
  pure def live(e: Lane, ref: str): List[Test] =
    [is(h(e, ref, "life"), "owned"), is(h(e, ref, "number"), "original")]
  pure def flagged(e: Lane, ref: str, flag: str): Test = is(h(e, ref, flag), yes)
  pure def acquire(e: Lane, ref: str, nb: str, clo: str): List[Edit] = [
    put(h(e, ref, "life"), "owned"), put(h(e, ref, "number"), "original"),
    put(h(e, ref, "nonblocking"), nb), put(h(e, ref, "cloexec"), clo)
  ]
  pure def closeRef(e: Lane, ref: str, cause: str): List[Edit] = [
    put(h(e, ref, "life"), if (cause == n) "released" else "close-uncertain"),
    put(h(e, ref, "number"), if (cause == n) "free" else "original"),
    put(h(e, ref, "nonblocking"), n), put(h(e, ref, "cloexec"), n),
    put(h(e, ref, "attempted"), yes),
    put(h(e, ref, "closePhase"), if (cause == n) "settled" else "uncertain")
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
      val extra = if (cause == n) [] else markFailure(j, cause).append(put(g("cleanupError"), yes))
      rows.append(fixed(j, offered.concat(canClose), es.concat(extra), canClose, result))
    })
  }
  pure def probe(i: Stimulus, offered: List[Test], pin: Tag, occupied: str, next: str): List[Request] = [
    fixed(i, offered.append(is(pin, n)), [put(pin, "free"), advance(i.actor, next)], [is(pin, n)], absent),
    fail(i.with("cause", occupied), offered.append(is(pin, n)), [put(pin, "occupied")], refused),
    fail(i.with("cause", "probeError"), offered.append(is(pin, n)), [put(pin, "error")], refused)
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
      rows.append(fail(i.with("cause", cause).with("target", fact)
        .with("source", if (cause == "mismatch") "B" else i.source),
        offered, edits, if (cause == "readerUnavailable") unavailable else refused))))
  pure def facts(i: Stimulus, offered: List[Test], ps: List[Test], es: List[Edit],
                 names: List[str], alternatives: List[str]): List[Request] =
    [ordinary(i, offered, ps, es, ps)].concat(factFaults(i, offered, names, alternatives, []))

  pure def entryRows(): List[Request] = {
    val select = lone("select", "L")
    val freeze = lone("freezeL", "L").with("source", "A")
    ["armed", "legacy", "uncontrolled"].foldl([], (rows, route) =>
      rows.append(fixed(select.with("selection", route), at("L", "select").append(is(g("route"), n)),
        [put(g("route"), route), advance("L", if (route == "legacy") "terminal" else "entry60")]
          .concat(if (route == "legacy") [put(g("disposition"), "legacy")] else []),
        [is(g("route"), n)], ok)))
    .concat(probe(lone("entryProbe", "L").with("site", "entry60").with("target", "slot60"),
      at("L", "entry60"), g("entry60"), "occupied60", "entry61"))
    .concat(probe(lone("entryProbe", "L").with("site", "entry61").with("target", "slot61"),
      at("L", "entry61"), g("entry61"), "occupied61", "freezeL"))
    .concat(facts(freeze, at("L", "freezeL"), [is(g("entry60"), "free"), is(g("entry61"), "free"),
      is(g("approval"), n)], [put(g("approval"), "A"), put(own("L", "inputs"), yes),
      advance("L", "setupProbe")], freezeLFacts, ["mismatch", "checkError"]))
  }

  pure def allocationRows(e: Lane): List[Request] = {
    val p = e.parent
    val allocate = cut("allocate", e, p)
    val acquired = acquire(e, "R", n, yes).concat(acquire(e, "W", n, yes))
    val allocationAudit = [is(h(e, "R", "life"), n), is(h(e, "W", "life"), n)]
    val allocation = [fixed(allocate, at(p, "allocate").concat(allocationAudit),
      acquired.append(advance(p, "configure")), allocationAudit, ok)]
      .concat(["limit", "pipeError", "interruptedBefore"].foldl([], (rows, cause) =>
        rows.append(fail(allocate.with("cause", cause).with("target", "pipe/before"),
          at(p, "allocate"), [], refused))))
      .append(fail(allocate.with("cause", "interruptedAfter").with("target", "pipe/after"),
        at(p, "allocate"), acquired, refused))
      .concat(["R", "W"].foldl([], (rows, ref) =>
        ["slot60", "slot61"].foldl(rows, (rs, slot) => rs.append(fail(
          allocate.with("cause", "reservedEnd").with("handle", ref).with("target", slot),
          at(p, "allocate"), acquired.append(put(h(e, ref, "landing"), slot)), refused)))))
    val configured = [put(h(e, "R", "nonblocking"), yes), put(h(e, "W", "nonblocking"), yes)]
    val configure = cut("configure", e, p)
    val cfg = [ordinary(configure, at(p, "configure"), live(e, "R").concat(live(e, "W")),
      configured.append(advance(p, "lift")), live(e, "R").concat(live(e, "W")))]
      .concat(["R", "W"].foldl([], (rows, ref) =>
        ["setNonblocking", "verifyNonblocking", "verifyCloexec"].foldl(rows, (rs, target) =>
          rs.append(fail(configure.with("cause", "flagsError").with("handle", ref).with("target", target),
            at(p, "configure"), if (ref == "W" and target == "setNonblocking") [configured[0]]
              else if (ref == "W") configured else if (target == "setNonblocking") [] else [configured[0]],
            refused)))))
    val lift = cut("lift", e, p).with("handle", "T")
    val lifted = acquire(e, "T", yes, yes)
    val liftRows = [ordinary(lift, at(p, "lift"),
        live(e, "W").append(is(ed(e, "setup"), "free")).append(is(h(e, "T", "life"), n)),
        lifted.append(advance(p, "dropW")), [is(h(e, "T", "life"), n)])]
      .concat(["liftError", "limit", "interruptedBefore"].foldl([], (rows, cause) =>
        rows.append(fail(lift.with("cause", cause).with("target", "duplicate/before"),
          at(p, "lift"), [], refused))))
      .append(fail(lift.with("cause", "wrongLift").with("target", "duplicate/differentNumber"),
        at(p, "lift"), lifted.append(put(h(e, "T", "landing"), "differentNumber")), refused))
      .append(fail(lift.with("cause", "interruptedAfter").with("target", "duplicate/after"),
        at(p, "lift"), lifted, refused))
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
      flagged(e, "R", "cloexec"), flagged(e, "T", "cloexec"),
      is(h(e, "T", "landing"), n), is(h(e, "W", "life"), "released"),
      is(ed(e, "childState"), n), is(ed(e, "spawnCount"), "0")])
    val created = acquire(e, "C", yes, n).concat([
      put(ed(e, "creator"), "A"), put(ed(e, "childBirth"), "A"),
      put(ed(e, "popen"), "A"), put(ed(e, "pipe"), "A"),
      put(ed(e, "spawnPass"), "sole"), put(ed(e, "groupBirth"), "A"), bump(ed(e, "spawnCount")),
      put(ed(e, "childState"), "registered"), put(ed(e, "transferDebt"), yes),
      advance(c, "adopt"), advance(p, "wait")])
    val samples = ["childBirth", "childGroup", "childParent", "physicalInterpreter", "argv", "env", "cwd", "log"]
    [ordinary(i, offered, custody, created, custody)]
      .concat(["spawnError", "interruptedBefore"].foldl([], (rows, cause) => rows.append(
        fail(i.with("cause", cause).with("source", n).with("target", "creation/before"), offered, [], refused))))
      .append(fixed(i.with("cause", "interruptedAfter").with("target", "creation/after"),
        offered.concat(custody), created.concat(markFailure(i, "interruptedAfter")), custody, refused))
      .concat(samples.foldl([], (rows, target) => {
        val bad = i.with("cause", if (target == "childBirth") "changedBirth" else
          if (target == "childGroup") "changedGroup" else if (target == "childParent") "wrongParent" else "checkError")
          .with("source", "B").with("target", target)
        rows.append(fixed(bad, offered.concat(custody), created
          .append(put(ed(e, "spawnSample"), "B")).concat(markFailure(bad, bad.cause)), custody, refused))
      }))
      .concat(closeRows(e, cut("dropT", e, p).with("handle", "T"),
        [is(ed(e, "transferDebt"), yes)], [put(ed(e, "transferDebt"), n)]))
  }

  pure def adoptionRows(e: Lane, deletion: str): List[Request] = {
    val c = e.child
    val i = cut("adopt", e, c).with("handle", "C").with("source", "A")
    val offered = at(c, "adopt")
    val adopt = [put(ed(e, "adopted"), yes), put(ed(e, "writerOrigin"), "A"),
      put(ed(e, "adoptParent"), "A"), advance(c, "execCheck")]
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
    val dispatch = [put(ed(e, "execProtected"), yes),
      advance(c, if (e.edge == "E") "freezeX" else "measure")]
    val execRow = guarded(exec, at(c, "execCheck"),
      execConditions.foldl([("Cloexec", protection)], (vs, test) => vs.append((n, test))),
      dispatch, execConditions.append(protection), deletion)
    [ordinary(i, offered, live(e, "C"), adopt.append(put(h(e, "C", "cloexec"), yes)), live(e, "C")),
     fixed(i.with("cause", "missingCloexec").with("target", "verifyCloexec"),
       offered.concat(live(e, "C")), adopt, live(e, "C"), ok),
     fixed(i.with("cause", "missing").with("source", n).with("target", e.slot),
       offered.concat(live(e, "C")), [
         put(h(e, "C", "life"), "released"), put(h(e, "C", "number"), "free"),
         advance(c, "exit")], [], absent),
     execRow,
     fail(exec.with("cause", "onward").with("target", "passSet"),
       at(c, "execCheck"), [put(ed(e, "onwardAttempt"), yes)], refused)]
    .concat(identityFaults.foldl([], (rows, pair) => rows.append(fail(
      i.with("cause", pair._1).with("source", "B").with("target", pair._2), offered,
      [put(ed(e, if (pair._1 == "wrongPipe") "writerOrigin" else "adoptSample"), "B")], refused))))
  }

  pure def childFacts(): List[Request] =
    facts(lone("freezeX", "X").with("source", "A"), at("X", "freezeX"),
      [is(g("exportRoots"), n)], [
        put(g("exportRoots"), "A"), put(own("X", "inputs"), yes), advance("X", "setupProbe")],
      freezeXFacts, ["mismatch", "checkError"])
    .concat(facts(lone("measure", "Y").with("source", "A"), at("Y", "measure"),
      [is(g("measurement"), n)], [put(g("measurement"), "A"), put(own("Y", "inputs"), yes),
        advance("Y", "finishY")], measureFacts, ["mismatch", "checkError", "syncError"]))
    .concat(facts(lone("finishY", "Y").with("source", "A"), at("Y", "finishY"),
      [is(g("measurement"), "A")], [put(g("finishY"), yes), put(ed(D, "ready"), yes),
        put(own("Y", "inputs"), n), advance("Y", "parentCheck")], finishFacts,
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
      at(c, "exit").append(is(ed(e, "childState"), "registered")).append(is(ed(e, "spawnCount"), "1")),
      [put(ed(e, "childState"), "exited"), put(ed(e, "kernelStatus"), outcome), advance(c, "done")],
      [is(ed(e, "spawnCount"), "1")], ok)))
    [ordinary(parent, at(c, "parentCheck"), live(e, "C"),
      [put(ed(e, "parentSample"), "A"), advance(c, "send")], live(e, "C"))]
      .concat([("wrongParent", "immediateParent"), ("changedBirth", "birth"),
        ("changedGroup", "group"), ("badScript", "physicalInterpreter")].foldl([], (rows, pair) =>
        rows.append(fail(parent.with("cause", pair._1).with("source", "B").with("target", pair._2),
          at(c, "parentCheck"), [put(ed(e, "parentSample"), "B")], refused))))
      .concat(["one", "maximum"].foldl([], (rows, shape) => rows.append(
        ordinary(send.with("shape", shape), at(c, "send"), canSend.concat(readiness)
          .concat(if (e.edge == "D") [] else [is(g("forwarded"), "A")]),
          attempt.concat([put(ed(e, "fullWrite"), yes), put(ed(e, "stream"), shape),
            put(ed(e, "streamSource"), "A")]), canSend.concat(readiness)))))
      .concat(if (e.edge == "D") [] else [
        ordinary(send.with("shape", "foreign-valid"), at(c, "send"),
          canSend.concat(readiness).append(is(g("forwarded"), "B")),
          attempt.concat([put(ed(e, "fullWrite"), yes), put(ed(e, "stream"), "foreign-valid"),
            put(ed(e, "streamSource"), "B")]),
          canSend.concat(readiness).append(is(g("forwarded"), "B")))])
      .concat(faults.foldl([], (rows, pair) => {
        val i = send.with("cause", pair._1).with("target", pair._2)
          .with("shape", if (pair._2 == "before") n else "one")
        val output = if (pair._2 == "before") []
          else attempt.concat(if (pair._1 == "shortWrite") [put(ed(e, "stream"), "prefix"), put(ed(e, "streamSource"), "A")]
            else if (pair._2 == "after") [put(ed(e, "fullWrite"), yes), put(ed(e, "stream"), "one"),
              put(ed(e, "streamSource"), "A")] else [])
        rows.append(fixed(i, at(c, "send").concat(canSend).concat(readiness),
          output.concat(markFailure(i, i.cause)), if (pair._2 == "before") [] else canSend.concat(readiness), refused))
      }))
      .concat(close).concat(exitRows)
  }

  pure def waitRows(e: Lane): List[Request] = {
    val p = e.parent
    val i = cut("wait", e, p).with("source", "A")
    val offered = at(p, "wait").append(is(ed(e, "transferDebt"), n))
    val canReap = [is(ed(e, "childState"), "exited"), is(ed(e, "popen"), "A"),
      is(ed(e, "reapCount"), "0"), is(ed(e, "spawnCount"), "1")]
    val reap = [bump(ed(e, "reapCount")), put(ed(e, "childState"), "reaped"),
      put(ed(e, "waited"), "A")]
    val group = cut("group", e, p).with("source", "A")
    // The target records actual returncode class and the independent
    // containment/group-lifetime observation. Wait alone cannot set drain.
    val groupOffer = at(p, "group")
    val groupAudit = [is(ed(e, "childState"), "reaped"), is(ed(e, "waited"), "A"),
      is(ed(e, "groupBirth"), "A")]
    statuses.foldl([], (rows, returned) => {
      val waitOffer = offered.concat(canReap).append(is(ed(e, "kernelStatus"), returned))
      val settleOffer = offered.concat([is(ed(e, "waitDebt"), yes), is(ed(e, "kernelStatus"), returned),
        is(ed(e, "reapCount"), "1"), is(ed(e, "status"), n)])
      rows.append(fixed(i.with("target", returned), waitOffer,
        reap.concat([put(ed(e, "status"), returned), advance(p, "group")]), canReap, ok))
      .append(fixed(i.with("cause", "waitGap").with("target", returned), waitOffer,
        reap.append(put(ed(e, "waitDebt"), yes)), canReap, skipped))
      .append(fixed(i.with("target", if (returned == "zero") "publish/zero"
          else if (returned == "nonzero") "publish/nonzero" else "publish/signal"), settleOffer,
        [put(ed(e, "waitDebt"), n), put(ed(e, "status"), returned), advance(p, "group")],
        [is(ed(e, "reapCount"), "1"), is(ed(e, "status"), n)], ok))
      .append(fixed(group.with("target", if (returned == "zero") "zero/assured"
          else if (returned == "nonzero") "nonzero/assured" else "signal/assured"), groupOffer.append(is(ed(e, "status"), returned))
          .concat(groupAudit).append(isnt(g("containment"), "lost")),
        [put(ed(e, "drained"), yes), put(g("containment"), "assured"),
          advance(p, if (returned == "zero") "read" else if (e.edge == "D") "manifest" else "exitChecks")]
          .concat(if (returned == "zero") [] else markFailure(group, returned)),
        groupAudit, if (returned == "zero") ok else refused))
    })
    .concat(["interruptedWait", "waitError"].foldl([], (rows, cause) => rows.append(fail(
      i.with("cause", cause).with("target", "before"), offered.append(is(ed(e, "waitDebt"), n)),
      [], if (cause == "waitError") unavailable else refused))))
    .concat(["groupAlive", "reusedPid", "lostContainment"].foldl([], (rows, cause) => rows.append(fail(
      group.with("cause", cause).with("source", if (cause == "reusedPid") "B" else "A").with("target", "groupLifetime"),
      groupOffer, [put(g("containment"), "lost")], unavailable))))
  }

  pure def consumed(e: Lane): List[Test] =
    [is(ed(e, "reapCount"), "1"), is(ed(e, "status"), "zero"), is(ed(e, "waited"), "A")]
  pure def readRow(e: Lane, i: Stimulus, offered: List[Test], first: bool, deletion: str): Request = {
    val generation = is(ed(e, "popen"), i.source)
    val actualWait = consumed(e)
    val liveReader = live(e, "R")
    val progress = if (i.progress == n) [] else [put(ed(e, "readProgress"), i.progress),
      put(ed(e, "readShape"), i.shape), put(ed(e, "receiveSource"), if (i.shape == "foreign-valid") "B" else "A")]
    val attempt = if (first) [bump(ed(e, "receiveCount")), put(ed(e, "receiveObject"), i.source)] else []
    val next = if (i.progress == "partial") "read" else "eof"
    val failedIO = i.progress == "overflow" or i.cause == "readError" or i.cause == "wouldBlock"
      or i.cause == "interruptedIO" or (i.cause == "expired" and i.target == "after")
    val beforeIO = i.cause == "expired" and i.target == "before"
    val effects = if (beforeIO) markFailure(i, i.cause) else attempt.concat(progress)
      .concat(if (failedIO) markFailure(i, if (i.cause == n) "badFrame" else i.cause)
        else [advance(e.parent, next)])
    val selected = guarded(i, offered,
      [( "Origin", generation )].concat(actualWait.foldl([], (vs, test) => vs.append(("Wait", test))))
        .concat(liveReader.foldl([], (vs, test) => vs.append((n, test)))),
      effects, if (beforeIO) [] else liveReader.concat(actualWait).append(
        is(ed(e, "popen"), i.source)), deletion)
    if (failedIO or beforeIO) selected.with("cases",
      [selected.cases[0].with("result", refused)].concat(selected.cases.slice(1, selected.cases.length())))
    else selected
  }

  pure def receiveRows(e: Lane, deletion: str): List[Request] = {
    val p = e.parent
    val i = cut("read", e, p).with("handle", "R").with("source", "A")
    val first = at(p, "read").append(is(ed(e, "receiveCount"), "0"))
    val continuation = at(p, "read").concat([is(ed(e, "receiveCount"), "1"), is(ed(e, "readProgress"), "partial")])
    val positives = shapes.foldl([], (rows, shape) => {
      val q = i.with("shape", shape).with("cause", if (shape == "foreign-valid") "substituted" else n)
      val progress = "complete"
      val source = if (shape == "foreign-valid") [] else [is(ed(e, "stream"), shape)]
      val extent = if (shape == "one" or shape == "maximum" or shape == "prefix") source else []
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
        at(p, "wait").concat(at(e.child, "exit")).concat([
          is(ed(e, "receiveCount"), "0"), is(ed(e, "stream"), shape)]), true, deletion)))
    val eof = cut("eof", e, p).with("handle", "R")
    val eofOffer = at(p, "eof")
    val noWriters = [is(ed(e, "transferDebt"), n), isnt(ed(e, "stray"), "open"),
      isnt(h(e, "C", "life"), "owned")]
    val observedZero = [put(ed(e, "eof"), yes), put(ed(e, "frameGate"), "real")]
    val accepted = [put(ed(e, "streamAccepted"), yes), advance(p, "decode")]
    // Zero comes from the scheduled syscall result. The exact-frame guard
    // has a separate vote. A stray affects that syscall, never local policy.
    val missing = guarded(eof.with("cause", "wouldBlock").with("target", "positiveRead"),
      eofOffer.concat([is(ed(e, "stray"), "open"), is(ed(e, "eof"), n)]),
      [("Eof", is(ed(e, "eof"), yes))],
      accepted.append(put(ed(e, "frameGate"), "withoutEOF")), [is(ed(e, "eof"), yes)], deletion)
    val decode = cut("decode", e, p).with("handle", "R")
    val decoded = [("one", "A"), ("maximum", "A"), ("foreign-valid", "B")].foldl([], (rows, pair) =>
      rows.append(ordinary(decode.with("shape", pair._1), at(p, "decode").append(is(ed(e, "readShape"), pair._1)),
        [is(ed(e, "streamAccepted"), yes), is(ed(e, "receiveSource"), pair._2)],
        [put(ed(e, "decoded"), yes), put(ed(e, "decodedSource"), pair._2), advance(p, "dropR")],
        [is(ed(e, "streamAccepted"), yes)])))
    val drop = cut("dropR", e, p).with("handle", "R")
    val published = generations.foldl([], (rows, source) => {
      val canPublish = closeAudit(e, "R").concat(consumed(e)).concat([
        is(ed(e, "decoded"), yes), is(ed(e, "decodedSource"), source),
        is(ed(e, "receiveObject"), "A"), is(ed(e, "pending"), n)])
      val independent = [is(ed(e, "frameGate"), "real"), is(ed(e, "streamAccepted"), yes)]
      rows.append(fixed(drop, at(p, "dropR").concat(canPublish).concat([
        inValues(ed(e, "frameGate"), Set("real", "withoutEOF")), is(ed(e, "streamAccepted"), yes)]),
        closeRef(e, "R", n).concat([put(ed(e, "readerReleased"), yes), put(ed(e, "pending"), source),
          advance(p, if (e.edge == "E") "log" else "join")]), canPublish.concat(independent), ok))
    })
    positives.concat(forwardedForeign).concat(overflows).concat(errorRows).concat(challengeOrigin).concat(challengeWait)
      .concat([
        fixed(eof.with("target", "positiveRead"), eofOffer.concat(noWriters).concat(live(e, "R")).concat(consumed(e)),
          observedZero.concat(accepted), consumed(e).concat(live(e, "R")), ok),
        missing,
        fail(eof.with("cause", "missingEOF").with("target", "positiveRead"), eofOffer, [], refused),
        fixed(eof.with("site", "read").with("target", "positiveRead"), first.concat(noWriters)
          .append(is(ed(e, "stream"), n)).concat(consumed(e)).concat(live(e, "R")),
          observedZero.concat(accepted).concat([bump(ed(e, "receiveCount")), put(ed(e, "receiveObject"), "A"),
            put(ed(e, "readShape"), "empty")]), consumed(e).concat(live(e, "R")), ok)
      ])
      .concat(decoded)
      .concat(["empty", "prefix", "extra", "malformed", "other-kind"].foldl([], (rows, shape) =>
        rows.append(fail(decode.with("cause", "badFrame").with("shape", shape).with("target", "exactFrame"),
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
      is(ed(e, "decoded"), yes), is(ed(e, "readerReleased"), yes), is(ed(e, "joinCount"), "0")])
    val effects = [bump(ed(e, "joinCount")), put(ed(e, "joined"), yes), put(ed(e, "joinedSource"), "A"),
      put(ed(e, "pending"), n), advance(p, if (e.edge == "D") "manifest" else "exitChecks")]
    val names = if (e.edge == "D") deliveryJoinFacts else launchJoinFacts
    // A valid substituted record is decoded before this owner compares its
    // independently retained facts. No read guard tests the wire value class.
    [ordinary(i, offered.append(is(ed(e, "pending"), "A")), local, effects,
       local.append(is(ed(e, "pending"), "A"))),
     ordinary(i.with("source", "B").with("target", "locallyEqual"),
       offered.append(is(ed(e, "pending"), "B")), local,
       effects.replaceAt(2, put(ed(e, "joinedSource"), "B")), local.append(is(ed(e, "pending"), "B"))),
     fail(i.with("source", "B").with("cause", "substituted").with("target", "heldFacts"),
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
    val safeX = [is(ed(D, "drained"), yes), is(ed(D, "joined"), yes), is(g("after"), yes),
      is(g("manifest"), yes), isnt(g("containment"), "lost")]
    val closeProof = [is(g("stack"), yes), is(ed(E, "drained"), yes), isnt(g("containment"), "lost")]
    [fixed(m, mOffer, [put(g("manifest"), yes), advance("X", "after")], xManifest, ok),
     fixed(m.with("target", "cleanup/zero"), mUnwind.append(is(dStatus, "zero")),
       [put(g("manifest"), yes)], xManifest, ok),
     fixed(m.with("target", "cleanup/nonzero"), mUnwind.append(is(dStatus, "nonzero")),
       [put(g("manifest"), yes)], xManifest, ok),
     fixed(lone("after", "X").with("source", "A").with("target", "cleanup/zero"),
       [is(own("X", "failed"), yes), inValues(g("manifest"), Set(yes, "failed")), is(g("after"), n), is(dStatus, "zero"),
         is(ed(D, "drained"), yes)], [put(g("after"), yes)], [is(ed(D, "drained"), yes)], ok)]
    .concat(factFaults(m, mOffer, ["appleManifest"], ["mismatch", "checkError"], [put(g("manifest"), "failed")]))
    .concat(facts(lone("after", "X").with("source", "A"), at("X", "after"),
      [is(dStatus, "zero"), is(g("manifest"), yes)], [put(g("after"), yes), advance("X", "removeX")],
      afterFacts, []))
    .concat(factFaults(lone("after", "X").with("source", "A"), at("X", "after"),
      afterFacts, ["mismatch", "checkError"], [put(g("after"), "failed")]))
    .concat(generations.foldl([], (rows, source) => {
      val operand = safeX.append(is(ed(D, "joinedSource"), source))
      rows.append(ordinary(if (source == "A") removeX else removeX.with("source", "B"),
        at("X", "removeX").append(is(ed(D, "joinedSource"), source)), operand,
        [put(g("removedX"), yes), put(own("X", "inputs"), n), put(g("forwarded"), source),
          put(ed(E, "ready"), yes), advance("X", "parentCheck")], operand))
    }))
    .concat(factFaults(removeX, at("X", "removeX"), ["heldCloses", "temporaryDirectory"],
      ["cleanupError", "checkError"], []))
    .concat(facts(lone("log", "L").with("source", "A"), at("L", "log"),
      [is(ed(E, "drained"), yes), is(g("log"), n)], [put(g("log"), "A"), put(g("logDrain"), yes),
        advance("L", "join")], logFacts, ["mismatch", "checkError", "syncError", "closeError"]))
    .concat(facts(lone("exitChecks", "L"), at("L", "exitChecks"),
      [], [put(g("exitChecks"), yes), advance("L", "stack")],
      ["exitHead", "aliases", "signal", "heldInputs"], ["mismatch", "checkError"]))
    .concat(facts(lone("stack", "L"), at("L", "stack"), [is(g("exitChecks"), yes)],
      [put(g("stack"), yes), advance("L", "removeL")],
      ["rechecks", "releaseOrder"], ["cleanupError", "checkError", "closeError", "closeInterrupted"]))
    .concat(facts(lone("removeL", "L"), at("L", "removeL"), closeProof,
      [put(g("removedL"), yes), put(own("L", "inputs"), n), advance("L", "retain")],
      ["scratch", "exportScratch", "bin"], ["cleanupError", "checkError"]))
    .concat(facts(lone("retain", "L").with("source", "A"), at("L", "retain"),
      [is(g("removedL"), yes), is(ed(E, "joined"), yes)],
      [put(g("retained"), "A"), put(g("retention"), yes), advance("L", "receipt")],
      ["exclusive", "writes", "sync", "close", "readback", "candidateCap"],
      ["mismatch", "checkError", "syncError", "closeError"]))
    .concat(facts(lone("receipt", "L"), at("L", "receipt"),
      [is(g("retained"), "A")], [put(g("receipt"), yes), advance("L", "outer")],
      ["receipt", "logs"], ["incomplete", "mismatch", "checkError"]))
    .concat(facts(lone("outer", "L"), at("L", "outer"), [],
      [put(g("outer"), yes), advance("L", "pins")], ["exit"], ["nonzero", "signal", "checkError"]))
    .concat(facts(lone("pins", "L").with("source", "A"), at("L", "pins"),
      [is(g("outer"), yes), is(g("retained"), "A")], [put(g("pins"), yes), advance("L", "reader")],
      ["coordinatorPins", "teardown"], ["mismatch", "checkError", "lostContainment"]))
    .concat(facts(lone("reader", "L"), at("L", "reader"), [is(g("pins"), yes)],
      [put(g("reader"), yes), advance("L", "decide")], ["LOG", "ANCHORS"],
      ["readerRefusal", "readerUnavailable", "mismatch", "checkError"]))
  }

  pure def referencesGone(e: Lane): List[Test] =
    handles.foldl([], (ps, ref) => ps.append(isnt(h(e, ref, "life"), "owned")))
  pure def confirmed(e: Lane): List[Test] =
    [isnt(ed(e, "childState"), "registered"), isnt(ed(e, "childState"), "exited"),
      isnt(ed(e, "childState"), "unknown"), is(ed(e, "transferDebt"), n), is(ed(e, "waitDebt"), n)]
  pure def noDebt(): List[Test] =
    lanes.foldl(owners.foldl([], (ps, actor) => ps.append(is(own(actor, "inputs"), n))),
      (ps, e) => ps.concat(confirmed(e)).concat(referencesGone(e)))
  pure def certain(): List[Test] =
    lanes.foldl([isnt(g("containment"), "lost"), is(g("cleanupError"), n)], (ps, e) =>
      handles.foldl(ps, (qs, ref) => qs.append(inValues(h(e, ref, "life"), Set(n, "owned", "released")))))
  pure def finish(i: Stimulus, disposition: str): List[Edit] =
    [put(g("disposition"), disposition), advance(i.actor, "terminal")]
  pure def eligibleEdge(e: Lane): List[Test] =
    ["creator", "childBirth", "popen", "pipe", "writerOrigin", "adoptParent",
      "parentSample", "waited", "receiveObject", "receiveSource", "decodedSource",
      "groupBirth", "joinedSource"].foldl([], (ps, field) => ps.append(is(ed(e, field), "A")))
    .concat(["adopted", "execProtected", "ready", "fullWrite", "eof", "decoded",
      "readerReleased", "joined", "drained"].foldl([], (ps, field) => ps.append(is(ed(e, field), yes))))
    .concat(["spawnCount", "sendCount", "reapCount", "receiveCount", "joinCount"].foldl([],
      (ps, field) => ps.append(is(ed(e, field), "1"))))
    .concat([is(ed(e, "spawnPass"), "sole"), is(ed(e, "status"), "zero"),
      is(ed(e, "stray"), n), is(ed(e, "onwardAttempt"), n), is(ed(e, "spawnSample"), n)])

  pure def decisionRows(deletion: str): List[Request] = {
    val i = lone("decide", "L")
    val offer = [is(own("L", "cut"), "decide"), is(g("disposition"), "pending")]
    val prior = ["finishY", "manifest", "after", "removedX", "logDrain", "exitChecks", "stack",
      "removedL", "retention", "receipt", "outer", "pins", "reader"].foldl([],
      (ps, field) => ps.append(is(g(field), yes)))
    val facts = ["approval", "exportRoots", "measurement", "forwarded", "log", "retained"].foldl(
      prior, (ps, field) => ps.append(is(g(field), "A")))
    val prerequisites = facts.concat(eligibleEdge(E)).concat(eligibleEdge(D))
      .concat(noDebt()).concat(certain()).append(is(g("unavailable"), n))
      .concat([is(g("route"), "armed"), is(g("containment"), "assured"), is(g("matches"), "0")])
    val vetoAudit = owners.foldl([is(g("veto"), n)], (ps, actor) => ps.append(is(own(actor, "cancelled"), n)))
    val selection = guarded(i, offer,
      vetoAudit.foldl([], (vs, p) => vs.append(("Veto", p)))
        .concat(prerequisites.foldl([], (vs, p) => vs.append((n, p)))),
      finish(i, "match").append(bump(g("matches"))), prerequisites.concat(vetoAudit), deletion)
    val reject = selection.cases.slice(1, selection.cases.length()).foldl([], (rows, row) =>
      rows.append(row.with("edits", row.edits.append(advance("L", "unwind")))))
    [selection.with("cases", [selection.cases[0]].concat(reject))]
  }

  pure def causesAt(site: str): List[(str, str)] =
    if (site == "decide") [("cancelled", "decision/before")]
    else [("cancelled", "signal"), ("death", "process"), ("lostContainment", "boundary")]
  pure def processLost(e: Lane, refs: List[str]): List[Edit] =
    refs.foldl([], (es, ref) => es.concat([
      put(h(e, ref, "life"), "process-lost"), put(h(e, ref, "nonblocking"), n),
      put(h(e, ref, "cloexec"), n)]))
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
          val edits = if (op == "cancel") [put(own(actor, "cancelled"), yes)]
            else if (op == "die") [put(own(actor, "dead"), yes), put(g("containment"), "lost")]
            else [put(g("containment"), "lost")]
          rs.append(fail(input, offered, edits, if (op == "cancel") refused else unavailable))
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
        [put(ed(e, "stray"), "open")], [], ok),
      fixed(leak.with("cause", "strayGone").with("target", "writer"),
        [is(ed(e, "stray"), "open"), is(own(c, "cut"), "dropC")],
        [put(ed(e, "stray"), "gone")], [], ok)]
    val reused = handles.foldl([], (rows, ref) => {
      val actor = if (ref == "C") c else p
      val i = stim("reuse", e.edge, actor, "release").with("handle", ref)
        .with("source", "B").with("cause", "reusedNumber").with("target", "number")
      val stale = i.with("op", "repeat").with("cause", "staleUse")
      rows.append(fixed(i, [is(h(e, ref, "life"), "released"), is(h(e, ref, "number"), "free")],
        [put(h(e, ref, "number"), "replacement")], [], ok))
      .append(fail(stale, [is(h(e, ref, "number"), "replacement")], [], refused))
    })
    val repeats = [("spawn", "spawnCount"), ("send", "sendCount"), ("wait", "reapCount"),
      ("read", "receiveCount"), ("join", "joinCount")].foldl([], (rows, pair) => rows.append(fail(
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
    val stopRows = [fixed(stop, failed.concat(stopAudit),
      [put(ed(e, "stopSent"), yes), put(own(c, "stopping"), yes)], stopAudit, ok),
      fail(delivered, [is(ed(e, "stopSent"), yes), is(ed(e, "childState"), "registered"),
        is(own(c, "cancelled"), n), is(own(c, "dead"), n)], [put(own(c, "cancelled"), yes)], refused)]
    val dying = owners.foldl([], (rows, actor) => {
      val refs = if (actor == p) ["R", "W", "T"] else if (actor == c) ["C"] else []
      refs.foldl(rows, (rs, ref) => rs.append(fixed(
        stim("release", e.edge, actor, "unwind").with("handle", ref).with("cause", "death").with("target", "processLost"),
        [is(own(actor, "dead"), yes), is(h(e, ref, "life"), "owned")],
        processLost(e, [ref]), [], unavailable)))
    })
    val releases = handles.foldl([], (rows, ref) => {
      val actor = if (ref == "C") c else p
      val i = stim("release", e.edge, actor, "unwind").with("handle", ref)
      val offered = [is(own(actor, "failed"), yes), is(own(actor, "dead"), n)]
      // T has its dedicated post-registration close independently of cursor.
      val withoutTransfer = if (ref == "T") [is(ed(e, "transferDebt"), n)] else []
      rows.concat(closeRows(e, i, offered.concat(withoutTransfer), []))
    })
    val interruptedExit = ["failed", "stopping"].foldl([], (rows, why) => rows.append(fixed(
      cut("exit", e, c).with("site", "unwind").with("source", "A")
        .with("target", if (why == "stopping") "cleanup/signal" else "cleanup/nonzero"),
      [is(own(c, why), yes), is(own(c, "dead"), n), is(ed(e, "childState"), "registered")]
        .concat(if (why == "stopping") [is(own(c, "cancelled"), yes)] else [])
        .concat(if (why == "failed") [is(own(c, "stopping"), n)] else [])
        .append(isnt(h(e, "C", "life"), "owned")).append(is(ed(e, "spawnCount"), "1")), [
          put(ed(e, "childState"), "exited"), put(ed(e, "kernelStatus"), if (why == "stopping") "signal" else "nonzero"),
          advance(c, "done")], [is(ed(e, "spawnCount"), "1")], ok)))
    val actual = [is(ed(e, "popen"), "A"), is(ed(e, "spawnCount"), "1")]
    val wait = stim("reap", e.edge, p, "unwind").with("source", "A")
    val reaps = statuses.foldl([], (rows, outcome) => {
      val kernel = [is(ed(e, "childState"), "exited"), is(ed(e, "reapCount"), "0")]
      val publication = [is(ed(e, "waitDebt"), yes), is(ed(e, "reapCount"), "1")]
      val es = [put(ed(e, "waited"), "A"), put(ed(e, "status"), outcome), put(ed(e, "waitDebt"), n)]
      val common = failed.concat(actual).append(is(ed(e, "transferDebt"), n)).append(is(ed(e, "kernelStatus"), outcome))
      rows.append(fixed(wait.with("target", outcome), common.concat(kernel),
        es.concat([put(ed(e, "childState"), "reaped"), bump(ed(e, "reapCount"))]), actual.concat(kernel), ok))
      .append(fixed(wait.with("cause", "waitGap").with("target", outcome), common.concat(kernel),
        [put(ed(e, "waited"), "A"), put(ed(e, "childState"), "reaped"), put(ed(e, "waitDebt"), yes),
          bump(ed(e, "reapCount"))], actual.concat(kernel), skipped))
      .append(fixed(wait.with("target", if (outcome == "zero") "publish/zero" else
        if (outcome == "nonzero") "publish/nonzero" else "publish/signal"),
        common.concat(publication), es, actual.concat(publication), ok))
    })
    val drain = stim("drain", e.edge, p, "unwind").with("source", "A").with("target", "assured")
    val drainAudit = [is(ed(e, "waited"), "A"), is(ed(e, "reapCount"), "1"),
      is(ed(e, "groupBirth"), "A"), isnt(g("containment"), "lost")]
    val drains = [fixed(drain, failed.concat(drainAudit)
       .concat([is(ed(e, "drained"), n), is(ed(e, "waitDebt"), n)]),
       [put(ed(e, "drained"), yes), put(g("containment"), "assured")], drainAudit, ok)]
    val unknown = [fail(stim("reap", e.edge, p, "unwind").with("source", "B")
      .with("cause", "waitError").with("target", "ownerUnavailable"),
      failed.append(is(g("containment"), "lost")).append(is(ed(e, "childState"), "registered")),
      [put(ed(e, "childState"), "unknown")], unavailable)]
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
      val normal = if (actor == "Y")
        [fixed(i, base, [put(own(actor, "inputs"), n)], base, ok)]
      else [
        fixed(i, base.append(is(ed(edge, "spawnCount"), "0")), [put(own(actor, "inputs"), n)],
          [is(ed(edge, "spawnCount"), "0")], ok),
        fixed(i, base.concat(post).append(is(ed(edge, "drained"), yes)),
          [put(own(actor, "inputs"), n)], [is(ed(edge, "drained"), yes)], ok)]
      rows.concat(normal)
    })
    val skipPost = statuses.foldl([], (rows, outcome) => {
      val offer = [is(own("X", "failed"), yes), is(ed(D, "status"), outcome),
        is(ed(D, "drained"), yes)]
      if (outcome == "zero") rows else rows.append(fixed(
        stim("after", n, "X", "unwind").with("target", outcome), offer.append(is(g("after"), n)),
        [put(g("after"), "skipped")], [], "skipped"))
    }).append(fixed(stim("manifest", n, "X", "unwind").with("target", "signal"),
      [is(own("X", "failed"), yes), is(ed(D, "status"), "signal"), is(g("manifest"), n)],
      [put(g("manifest"), "skipped")], [], "skipped"))
    val discard = lanes.foldl([], (rows, e) => rows.append(fixed(
      stim("discard", e.edge, e.parent, "unwind").with("target", "pendingValue"),
      [is(g("veto"), yes), isnt(ed(e, "pending"), n),
        isnt(own("L", "cut"), "decide")], [put(ed(e, "pending"), n)], [], ok)))
    val settle = stim("decide", n, "L", "unwind")
    val seal = [is(g("veto"), yes), isnt(own("L", "cut"), "decide"),
      is(ed(E, "pending"), n), is(ed(D, "pending"), n)]
    val sealed = [isnt(g("disposition"), "pending")]
    closeInputs.concat(skipPost).concat(discard)
      .concat([
        fixed(settle.with("target", "confirmed"), seal.concat(noDebt()).concat(certain()).append(is(g("unavailable"), n)),
          finish(settle, "refused"), noDebt().concat(certain()), refused),
        fixed(settle.with("target", "lost"), seal.append(is(g("containment"), "lost")),
          finish(settle, "unavailable"), [is(g("containment"), "lost")], unavailable),
        fixed(settle.with("target", "unavailable"), seal.concat(noDebt()).append(is(g("unavailable"), yes)),
          finish(settle, "unavailable"), [is(g("unavailable"), yes)], unavailable),
        fixed(settle.with("target", "cleanupError"), seal.concat(referencesGone(E)).concat(referencesGone(D))
          .concat(confirmed(E)).concat(confirmed(D)).append(is(g("cleanupError"), yes)),
          finish(settle, "unavailable"), [is(g("cleanupError"), yes)], unavailable),
        fixed(stim("idle", n, n, "terminal"), sealed, [], [], "skipped"),
        fixed(stim("decisionProbe", n, "L", "terminal"), sealed, [], [], ok)
      ])
  }

  // Closed dispatch table. A request is one fully populated input, an
  // applicability conjunction, and disjoint effect cases. Case votes are
  // over the old projection. Edits are the only writes. The effective label
  // includes the selected case and all its literal votes, independent of
  // result (e.g. a reap reported as interrupted still has a reap edit).
  pure def table(deletion: str): List[Request] =
    lanes.foldl(entryRows().concat(childFacts()).concat(postRows())
      .concat(decisionRows(deletion)).concat(boundaryRows()).concat(cleanupGlobal()), (rows, e) =>
      rows.concat(allocationRows(e)).concat(spawnRows(e)).concat(adoptionRows(e, deletion))
        .concat(writerRows(e)).concat(waitRows(e)).concat(receiveRows(e, deletion))
        .concat(joinRows(e)).concat(interferenceRows(e)).concat(cleanupRows(e)))
  pure val ordinaryTable = table(n)
  pure def readTags(ps: List[Test]): Set[Tag] = ps.foldl(Set(), (ks, p) => ks.union(Set(p.tag)))
  pure def editTags(es: List[Edit]): Set[Tag] = es.foldl(Set(), (ks, a) => ks.union(Set(a.tag)))
  pure val tagSet = ordinaryTable.foldl(Set(), (ks, r) => r.cases.foldl(
    ks.union(readTags(r.offered)), (acc, b) => acc.union(readTags(b.votes))
      .union(readTags(b.audit)).union(editTags(b.edits))))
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

  pure def applicability(r: Request): List[Test] =
    if (r.input.op == "idle" or r.input.op == "decisionProbe") r.offered
    else r.offered.append(is(g("disposition"), "pending"))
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
  pure def localBad(k: Tag, before: Cell, after: Cell, b: Case): bool =
    not(eligible(k, before, b.audit))
    or (countFields.contains(k._3) and after._1 == "2")
    or (Set("veto", "failed", "stopping", "cancelled", "dead", "attempted").contains(k._3)
      and before._1 == yes and after._1 != yes)
    or (k == g("containment") and before._1 == "lost" and after._1 != "lost")
    or (k == g("unavailable") and before._1 == yes and after._1 != yes)
    or (k == g("firstFailure") and before._1 != n and before != after)
    or (k == g("disposition") and before._1 != "pending" and before != after)
    or (Set("approval", "exportRoots", "measurement", "forwarded", "log", "retained",
        "entry60", "entry61", "setup").contains(k._3) and before._1 != n and before != after)
  pure def incident(r: Request, b: Case): Set[Tag] =
    readTags(applicability(r)).union(readTags(b.votes)).union(readTags(b.audit)).union(editTags(b.edits))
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
      val monitored = readTags(branch.audit).union(editTags(branch.edits))
      val failures = monitored.filter(k => localBad(k, old.state.get(k), state.get(k), branch))
        .map(k => (input.edge, violation(input, k)))
      { state: state, last: input, result: branch.result, violations: old.violations.union(failures),
        dispatchError: old.dispatchError }
    }
  }
  pure def fullSafe(r: FullRow): bool = not(r.dispatchError) and r.violations == Set()
  val safe = match machine { | Full(row) => fullSafe(row) | Local(row) => not(row.error) }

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
    branch(sameTag(k, guards), b.edits.select(e => e.tag == k), sameTag(k, b.audit), n)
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
      "waitDebt", "groupBirth", "drained", "stopSent").contains(k._3)) 3
    else if (Set("sendCount", "receiveCount", "stream", "streamSource", "fullWrite", "ready", "readProgress",
      "readShape", "receiveSource", "eof", "frameGate", "streamAccepted", "decoded", "decodedSource", "readerReleased",
      "pending").contains(k._3)) 4
    else if (Set("cut", "route", "entry60", "entry61", "setup", "transferDebt").contains(k._3)) 1
    else if (Set("veto", "failed", "stopping", "cancelled", "dead", "inputs", "containment", "cleanupError",
      "unavailable").contains(k._3)) 7
    else 5
  pure val familyLimits = [(32, 256), (96, 256), (48, 256), (32, 512), (128, 128),
    (1, 16384), (64, 128), (512, 64)]
  pure val proofLedger = tagSet.mapBy(k => { rows: written(k).size(), classes: projected.get(k).size() })
  pure val proofRows = tagSet.fold(2, (total, k) => total + proofLedger.get(k).rows)
  pure val proofBudget = proofRows <= 135170 and familyLimits.indices().forall(j => {
    val members = tagSet.filter(k => proofFamily(k) == j + 1)
    members.size() <= familyLimits[j]._1 and members.forall(k => written(k).size() <= familyLimits[j]._2)
  })
  // First-false complement truth table. A case with a false literal cannot
  // produce the admitted writes, and exactly one case resolves each value.
  pure def voteTable(a: bool, b: bool): bool =
    [a and b, not(a), a and not(b)].foldl(0, (count, pass) => count + (if (pass) 1 else 0)) == 1
  pure val resolverSafe = Set(false, true).forall(a => Set(false, true).forall(b => voteTable(a, b)))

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
        nondet next = successors.oneOf()
        machine' = Local(next)
      }
    }
  action useInput(i: Stimulus, deletion: str): bool =
    machine' = Full(reduce(full, i, if (deletion == n) ordinaryTable else table(deletion)))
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
      val next = journey.indices().filter(j => j + 1 < journey.length() and journey[j] == previous)
      if (next.size() == 1) journey[next.fold(0, (acc, j) => j + 1)]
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
    if (options(full.state, ordinaryTable).contains(preferred)) useInput(preferred, guide)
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
      if (options(full.state, ordinaryTable).contains(i)) useInput(i, deletion) else noInput
    })
  pure val cleanupOps = Set("dropT", "release", "stop", "exit", "wait", "reap", "group",
    "manifest", "after", "drain", "discard", "decide", "idle")
  action cleanupNext = {
    val candidates = ordinaryTable.select(r => supported(full.state, r) and cleanupOps.contains(r.input.op)
      and r.input.cause == n and chosen(full.state, r.input, ordinaryTable).length() == 1)
      .concat(ordinaryTable.select(r => supported(full.state, r) and r.input.op == "cancel"
        and Set("delivered/TERM", "delivered/KILL").contains(r.input.target)))
    if (candidates.length() > 0) useInput(candidates[0].input, n) else noInput
  }
  action cleanupTail = 32.reps(j => cleanupNext)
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

  // Each generated name denotes one fixed stimulus following its ordinary
  // prefix. The inventory includes the attempted cut and actual result,
  // even for faults whose cleanup must be explored in a separate journey.
  action disruption(index: int, input: Stimulus): bool =
    init.then(play(cleanScript.slice(0, index).append(input), n))
      .expect(safe and full.last == input and Set(refused, unavailable).contains(full.result))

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

}
