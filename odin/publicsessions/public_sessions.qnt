// Status filtering and the bounded child walk of the public session reads
// (docs/migration/noko-legacy-graphql-public-sessions.md). Every state keeps the
// input of the action that produced it, so a replay drives the production
// publicsessions decisions from inputs alone. The lifecycle, order and walk
// are written here independently of the Odin code.
module public_sessions {
  type Input = { op: str, id: int, parent: int, startMs: int, cause: str, rev: int, wait: bool, text: str, limit: int }
  type Saved = { id: int, parent: int, startMs: int, cause: str, rev: int, wait: bool }
  type Frame = { id: int, above: int }
  type Walk = { stack: List[Frame], seen: List[int], cut: Set[int], over: bool }

  var inp: Input
  var runs: List[Saved]
  var accepted: bool
  var matched: List[int]
  var visitOrder: List[int]
  var cutNodes: List[int]
  var truncated: bool

  pure def blank(o: str): Input =
    { op: o, id: 0, parent: 0, startMs: 0, cause: "", rev: 0, wait: false, text: "", limit: 0 }

  pure def lifecycle(r: Saved): str =
    if (r.cause == "succeeded") "completed"
    else if (r.cause == "cancelled") "cancelled"
    else if (r.cause != "none") "failed"
    else if (r.rev == 1) "created"
    else if (r.wait) "paused"
    else "running"

  pure def wanted(text: str): Set[str] =
    if (text == "created") Set("created")
    else if (text == "paused" or text == "suspended") Set("paused")
    else if (text == "running") Set("running")
    else if (text == "nonterminal") Set("created", "paused", "running")
    else if (text == "completed") Set("completed")
    else if (text == "cancelled") Set("cancelled")
    else if (text == "failed") Set("failed")
    else Set()

  pure def newer(a: Saved, b: Saved): bool =
    a.startMs > b.startMs or (a.startMs == b.startMs and a.id < b.id)

  pure def older(a: Saved, b: Saved): bool =
    a.startMs < b.startMs or (a.startMs == b.startMs and a.id < b.id)

  pure def newestFirst(xs: List[Saved]): List[Saved] =
    xs.foldl(List(), (sorted, r) =>
      sorted.select(x => newer(x, r)).append(r).concat(sorted.select(x => not(newer(x, r)))))

  pure def oldestFirst(xs: List[Saved]): List[Saved] =
    xs.foldl(List(), (sorted, r) =>
      sorted.select(x => older(x, r)).append(r).concat(sorted.select(x => not(older(x, r)))))

  pure def listed(xs: List[Saved], text: str, limit: int): List[int] =
    newestFirst(xs.select(r => wanted(text).contains(lifecycle(r))))
      .foldl(List(), (acc, r) => if (acc.length() < limit) acc.append(r.id) else acc)

  pure def childFrames(xs: List[Saved], above: int): List[Frame] =
    oldestFirst(xs.select(r => r.parent == above))
      .foldl(List(), (acc, r) => acc.append({ id: r.id, above: above }))

  pure def walkOne(xs: List[Saved], limit: int, w: Walk): Walk =
    if (w.stack.length() == 0) w
    else {
      val top = w.stack[0]
      val rest = w.stack.slice(1, w.stack.length())
      if (w.seen.foldl(false, (acc, x) => acc or x == top.id))
        { stack: rest, seen: w.seen, cut: w.cut, over: w.over }
      else if (w.seen.length() >= limit)
        { stack: rest, seen: w.seen, cut: w.cut.union(Set(top.above)), over: true }
      else
        { stack: childFrames(xs, top.id).concat(rest), seen: w.seen.append(top.id), cut: w.cut, over: w.over }
    }

  // Five runs allow at most twenty six pushes.
  pure def walked(xs: List[Saved], root: int, limit: int): Walk =
    range(0, 27).foldl({ stack: List({ id: root, above: 0 }), seen: List(), cut: Set(), over: false },
      (w, _) => walkOne(xs, limit, w))

  action init = all {
    inp' = blank("init"),
    runs' = List(),
    accepted' = false,
    matched' = List(),
    visitOrder' = List(),
    cutNodes' = List(),
    truncated' = false,
  }

  action declareRun(id: int, parent: int, startMs: int, cause: str, rev: int, wait: bool): bool = all {
    runs.length() < 5,
    runs.select(r => r.id == id).length() == 0,
    inp' = { op: "declare", id: id, parent: parent, startMs: startMs, cause: cause, rev: rev, wait: wait, text: "", limit: 0 },
    runs' = runs.append({ id: id, parent: parent, startMs: startMs, cause: cause, rev: rev, wait: wait }),
    accepted' = true,
    matched' = List(),
    visitOrder' = List(),
    cutNodes' = List(),
    truncated' = false,
  }

  action queryStatus(text: str, limit: int): bool = all {
    inp' = { op: "query", id: 0, parent: 0, startMs: 0, cause: "", rev: 0, wait: false, text: text, limit: limit },
    runs' = runs,
    accepted' = (wanted(text) != Set() and limit <= 64),
    matched' = if (wanted(text) != Set() and limit <= 64) listed(runs, text, limit) else List(),
    visitOrder' = List(),
    cutNodes' = List(),
    truncated' = false,
  }

  action walkTree(root: int, limit: int): bool = all {
    runs.select(r => r.id == root).length() == 1,
    inp' = { op: "walk", id: root, parent: 0, startMs: 0, cause: "", rev: 0, wait: false, text: "", limit: limit },
    runs' = runs,
    accepted' = (limit >= 1),
    matched' = List(),
    visitOrder' = if (limit >= 1) walked(runs, root, limit).seen else List(),
    cutNodes' =
      if (limit >= 1) walked(runs, root, limit).seen.select(x => walked(runs, root, limit).cut.contains(x))
      else List(),
    truncated' = (limit >= 1 and walked(runs, root, limit).over),
  }

  action step = any {
    all {
      nondet id = Set(1, 2, 3, 4, 5).oneOf()
      nondet parent = Set(0, 1, 2, 3).oneOf()
      nondet startMs = Set(1, 2).oneOf()
      nondet cause = Set("none", "succeeded", "failed", "cancelled").oneOf()
      nondet rev = Set(1, 3).oneOf()
      nondet wait = Set(true, false).oneOf()
      declareRun(id, parent, startMs, cause, rev, wait)
    },
    all {
      nondet text = Set("created", "paused", "suspended", "running", "nonterminal", "completed", "cancelled", "failed", "Running", "").oneOf()
      nondet limit = Set(0, 1, 2, 64, 65).oneOf()
      queryStatus(text, limit)
    },
    all {
      nondet root = Set(1, 2, 3).oneOf()
      nondet limit = Set(0, 1, 2, 3, 1000).oneOf()
      walkTree(root, limit)
    },
  }

  val visitsAreUnique =
    visitOrder.indices().forall(i => visitOrder.indices().forall(j => i == j or visitOrder[i] != visitOrder[j]))
  val cutMeansTruncated = truncated iff (cutNodes.length() > 0)
  val boundedByLimit = inp.op == "walk" implies visitOrder.length() <= inp.limit
  val refusedShowsNothing =
    (inp.op != "init" and not(accepted)) implies (matched.length() == 0 and visitOrder.length() == 0)
  val inv = visitsAreUnique and cutMeansTruncated and boundedByLimit and refusedShowsNothing

  // Deterministic witnesses.
  run pausedFilterTest =
    init.then(declareRun(1, 0, 1, "none", 3, true)).then(declareRun(2, 0, 2, "none", 3, false))
      .then(queryStatus("running", 10))
      .expect(matched == List(2))
      .then(queryStatus("suspended", 10))
      .expect(matched == List(1))
  run nonterminalFilterTest =
    init.then(declareRun(1, 0, 1, "none", 1, false)).then(declareRun(2, 0, 2, "succeeded", 3, false))
      .then(declareRun(3, 0, 2, "none", 3, false)).then(queryStatus("nonterminal", 1))
      .expect(matched == List(3))
      .then(queryStatus("completed", 10))
      .expect(matched == List(2))
  run unknownStatusTest =
    init.then(declareRun(1, 0, 1, "none", 3, false)).then(queryStatus("Running", 10))
      .expect(not(accepted) and matched == List())
  run treeTest =
    init.then(declareRun(1, 0, 1, "succeeded", 3, false)).then(declareRun(3, 1, 3, "succeeded", 3, false))
      .then(declareRun(2, 1, 2, "failed", 3, false)).then(declareRun(4, 2, 4, "none", 3, false))
      .then(walkTree(1, 1000))
      .expect(visitOrder == List(1, 2, 4, 3) and not(truncated))
  run cycleTest =
    init.then(declareRun(1, 2, 1, "succeeded", 3, false)).then(declareRun(2, 1, 2, "succeeded", 3, false))
      .then(walkTree(1, 1000))
      .expect(visitOrder == List(1, 2) and not(truncated))
  run capCutTest =
    init.then(declareRun(1, 0, 1, "succeeded", 3, false)).then(declareRun(2, 1, 2, "succeeded", 3, false))
      .then(declareRun(3, 1, 3, "succeeded", 3, false)).then(walkTree(1, 2))
      .expect(visitOrder == List(1, 2) and cutNodes == List(1) and truncated)
  run zeroLimitTest =
    init.then(declareRun(1, 0, 1, "succeeded", 3, false)).then(walkTree(1, 0))
      .expect(not(accepted) and visitOrder == List())
}
