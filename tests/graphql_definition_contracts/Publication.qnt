// The public definition contract over two workflows: fenced prompt, undo, redo
// and forced source import, exact retries, grants, retention and restart.
module definitionPublication {
  type Flow = { branch: List[int], index: int, revision: int }
  type Receipt = { wf: str, kind: str, version: int, revision: int, outVersion: int, outRevision: int }
  type Event = {
    op: str, wf: str, kind: str, version: int, revision: int, request: int,
    author: bool, source: bool, status: str, outVersion: int, outRevision: int,
  }

  pure val MAX_REVISION = 2147483647
  pure val KEEP = 1
  pure val KINDS = Set("Prompt", "Undo", "Redo", "Import")

  var flows: str -> Flow
  var author: bool
  var source: bool
  var receipts: int -> Receipt
  var published: int
  var observed: Event

  pure def decideMove(f: Flow, kind: str, version: int, revision: int): { status: str, after: Flow, outVersion: int } =
    val refused = { status: "Refused", after: f, outVersion: 0 }
    if (revision != f.revision or version != f.branch[f.index]) refused
    else if (kind == "Undo" and f.index == 0) refused
    else if (kind == "Redo" and f.index + 1 >= f.branch.length()) refused
    else
      val fresh = f.revision + 1
      val index = if (kind == "Undo") f.index - 1 else f.index + 1
      val replaces = kind == "Prompt" or kind == "Import"
      val branch = if (replaces) f.branch.slice(0, f.index + 1).append(fresh) else f.branch
      { status: "Applied", after: { branch: branch, index: index, revision: fresh }, outVersion: branch[index] }

  // Base, cursor and the last KEEP entries survive a cleanup.
  pure def survives(f: Flow, position: int): bool =
    position == 0 or position == f.index or position >= f.branch.length() - KEEP

  pure def cleaned(f: Flow): Flow =
    val branch = range(0, f.branch.length()).foldl(List(), (acc, i) => if (survives(f, i)) acc.append(f.branch[i]) else acc)
    val index = range(0, f.index).foldl(0, (n, i) => if (survives(f, i)) n + 1 else n)
    { branch: branch, index: index, revision: f.revision + 1 }

  pure val quiet = {
    op: "init", wf: "a", kind: "Prompt", version: 0, revision: 0, request: 0,
    author: true, source: true, status: "Applied", outVersion: 0, outRevision: 0,
  }

  action initAt(start: int): bool = all {
    flows' = Map("a" -> { branch: [start], index: 0, revision: start }, "b" -> { branch: [1], index: 0, revision: 1 }),
    author' = true,
    source' = true,
    receipts' = Map(),
    published' = 0,
    observed' = quiet,
  }

  action init = initAt(1)
  action initFull = initAt(MAX_REVISION)

  action editDefinition(wf: str, kind: str, version: int, revision: int, request: int): bool =
    val f = flows.get(wf)
    val d = decideMove(f, kind, version, revision)
    val known = receipts.keys().contains(request)
    val blank = { wf: wf, kind: kind, version: version, revision: revision, outVersion: 0, outRevision: 0 }
    val prior = if (known) receipts.get(request) else blank
    val same = prior.wf == wf and prior.kind == kind and prior.version == version and prior.revision == revision
    val allowed = author and (kind != "Import" or source)
    val status =
      if (not(allowed)) "Denied"
      else if (revision >= MAX_REVISION) "Full"
      else if (known) (if (same) "Replayed" else "Refused")
      else d.status
    val applied = status == "Applied"
    val outVersion = if (status == "Replayed") prior.outVersion else if (applied) d.outVersion else 0
    val outRevision = if (status == "Replayed") prior.outRevision else if (applied) d.after.revision else 0
    all {
      flows' = if (applied) flows.set(wf, d.after) else flows,
      author' = author,
      source' = source,
      receipts' = if (applied) receipts.put(request, blank.with("outVersion", outVersion).with("outRevision", outRevision)) else receipts,
      published' = if (applied) published + 1 else published,
      observed' = {
        op: "edit", wf: wf, kind: kind, version: version, revision: revision, request: request,
        author: author, source: source, status: status, outVersion: outVersion, outRevision: outRevision,
      },
    }

  action pruneHistory(wf: str): bool =
    val f = flows.get(wf)
    val trimmed = cleaned(f)
    val applied = trimmed.branch.length() < f.branch.length()
    all {
      flows' = if (applied) flows.set(wf, trimmed) else flows,
      author' = author,
      source' = source,
      receipts' = receipts,
      published' = if (applied) published + 1 else published,
      observed' = quiet.with("op", "prune").with("wf", wf).with("status", if (applied) "Applied" else "Refused"),
    }

  action changeGrants(mayAuthor: bool, maySource: bool): bool = all {
    flows' = flows,
    author' = mayAuthor,
    source' = maySource,
    receipts' = receipts,
    published' = published,
    observed' = quiet.with("op", "grants").with("author", mayAuthor).with("source", maySource),
  }

  action restartHost = all {
    flows' = flows,
    author' = author,
    source' = source,
    receipts' = receipts,
    published' = published,
    observed' = quiet.with("op", "restart"),
  }

  action step =
    nondet wf = Set("a", "b").oneOf()
    nondet kind = KINDS.oneOf()
    nondet request = 1.to(6).oneOf()
    nondet skew = Set(0, 0, 0, 1).oneOf()
    nondet mayAuthor = Set(true, false).oneOf()
    nondet maySource = Set(true, false).oneOf()
    val f = flows.get(wf)
    any {
      editDefinition(wf, kind, f.branch[f.index], f.revision - skew, request),
      pruneHistory(wf),
      changeGrants(mayAuthor, maySource),
      restartHost,
    }

  val safe = flows.keys().forall(wf => {
    val f = flows.get(wf)
    and {
      f.index >= 0,
      f.index < f.branch.length(),
      f.revision >= f.branch[f.index],
      f.revision <= MAX_REVISION,
    }
  })

  run both_directions_run =
    init
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .then(editDefinition("a", "Undo", 2, 2, 2))
      .then(restartHost)
      .then(editDefinition("a", "Redo", 1, 3, 3))
      .then(editDefinition("a", "Redo", 2, 4, 4))
      .expect(observed.status == "Refused" and flows.get("a").revision == 4)

  run stale_aba_run =
    init
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .then(editDefinition("a", "Undo", 2, 2, 2))
      .then(editDefinition("a", "Prompt", 1, 1, 3))
      .expect(observed.status == "Refused" and published == 2)

  run exact_retry_run =
    init
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .then(editDefinition("b", "Prompt", 1, 1, 2))
      .then(editDefinition("a", "Undo", 2, 2, 3))
      .then(restartHost)
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .expect(observed.status == "Replayed" and published == 3)
      .then(editDefinition("b", "Prompt", 1, 1, 1))
      .expect(observed.status == "Refused" and published == 3)

  run revocation_run =
    init
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .then(changeGrants(false, true))
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .then(changeGrants(true, false))
      .then(editDefinition("a", "Import", 2, 2, 4))
      .expect(observed.status == "Denied" and published == 1)
      .then(changeGrants(true, true))
      .then(editDefinition("a", "Import", 2, 2, 4))
      .expect(observed.status == "Applied" and flows.get("a").branch == [1, 2, 3])

  run retention_run =
    init
      .then(editDefinition("a", "Prompt", 1, 1, 1))
      .then(editDefinition("a", "Prompt", 2, 2, 2))
      .then(pruneHistory("a"))
      .then(editDefinition("a", "Undo", 3, 3, 3))
      .expect(observed.status == "Refused" and flows.get("a").branch == [1, 3])
      .then(editDefinition("a", "Undo", 3, 4, 3))
      .expect(observed.status == "Applied" and observed.outVersion == 1 and observed.outRevision == 5)

  run full_history_run =
    initFull
      .then(editDefinition("a", "Prompt", MAX_REVISION, MAX_REVISION, 1))
      .expect(observed.status == "Full" and published == 0)
}
