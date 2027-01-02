// Two independent workflows with finite history fences, a revocable author
// grant, exact retries, failed commits, external publication and restart.
module definitionEdit {
  type Flow = { branch: List[int], index: int, revision: int }
  type Receipt = { wf: str, kind: str, version: int, revision: int, outVersion: int, outRevision: int }
  type Event = { op: str, wf: str, kind: str, version: int, revision: int, request: int, status: str, outVersion: int, outRevision: int }

  pure val MAX_REVISION = 2147483647

  var flows: str -> Flow
  var author: bool
  var receipts: int -> Receipt
  var audit: int
  var observed: Event

  pure def decide(f: Flow, kind: str, version: int, revision: int): { status: str, next: Flow, outVersion: int } =
    val refused = { status: "Stale", next: f, outVersion: f.branch[f.index] }
    if (revision != f.revision or version != f.branch[f.index]) refused
    else if (kind == "Undo" and f.index == 0) refused.with("status", "Empty")
    else if (kind == "Redo" and f.index + 1 >= f.branch.length()) refused.with("status", "Empty")
    else if (f.revision >= MAX_REVISION) refused.with("status", "Full")
    else
      val fresh = f.revision + 1
      val index = if (kind == "Undo") f.index - 1 else f.index + 1
      val branch = if (kind == "Update") f.branch.slice(0, f.index + 1).append(fresh) else f.branch
      { status: "Applied", next: { branch: branch, index: index, revision: fresh }, outVersion: branch[index] }

  pure def event(op: str, wf: str, kind: str, version: int, revision: int, request: int, status: str, outVersion: int, outRevision: int): Event =
    { op: op, wf: wf, kind: kind, version: version, revision: revision, request: request, status: status, outVersion: outVersion, outRevision: outRevision }

  pure val quiet = event("init", "a", "Update", 0, 0, 0, "Applied", 0, 0)

  action initAt(start: int): bool = all {
    flows' = Map("a" -> { branch: [start], index: 0, revision: start }, "b" -> { branch: [1], index: 0, revision: 1 }),
    author' = true,
    receipts' = Map(),
    audit' = 0,
    observed' = quiet,
  }

  action init = initAt(1)
  action initFull = initAt(MAX_REVISION)

  action edit(wf: str, kind: str, version: int, revision: int, request: int): bool =
    val f = flows.get(wf)
    val d = decide(f, kind, version, revision)
    val known = receipts.keys().contains(request)
    val blank = { wf: wf, kind: kind, version: version, revision: revision, outVersion: 0, outRevision: 0 }
    val prior = if (known) receipts.get(request) else blank
    val same = prior.wf == wf and prior.kind == kind and prior.version == version and prior.revision == revision
    val status =
      if (not(author)) "Denied"
      else if (known) (if (same) "Replayed" else "Conflict")
      else d.status
    val applied = status == "Applied"
    val outVersion = if (status == "Replayed") prior.outVersion else if (applied) d.outVersion else 0
    val outRevision = if (status == "Replayed") prior.outRevision else if (applied) d.next.revision else 0
    val stored = blank.with("outVersion", outVersion).with("outRevision", outRevision)
    all {
      flows' = if (applied) flows.set(wf, d.next) else flows,
      author' = author,
      receipts' = if (applied) receipts.put(request, stored) else receipts,
      audit' = if (applied) audit + 1 else audit,
      observed' = event("edit", wf, kind, version, revision, request, status, outVersion, outRevision),
    }

  action preview(wf: str, kind: str, version: int, revision: int): bool =
    val d = decide(flows.get(wf), kind, version, revision)
    val status = if (not(author)) "Denied" else d.status
    val applied = status == "Applied"
    all {
      flows' = flows, author' = author, receipts' = receipts, audit' = audit,
      observed' = event("preview", wf, kind, version, revision, 0, status, if (applied) d.outVersion else 0, if (applied) d.next.revision else 0),
    }

  // A definite failure before commit leaves every durable value unchanged.
  action failedCommit(wf: str, kind: str, version: int, revision: int, request: int): bool = all {
    flows' = flows, author' = author, receipts' = receipts, audit' = audit,
    observed' = event("fail", wf, kind, version, revision, request, "Failed", 0, 0),
  }

  action publish(wf: str): bool =
    val fresh = flows.get(wf).revision + 1
    all {
      flows' = flows.set(wf, { branch: [fresh], index: 0, revision: fresh }),
      author' = author, receipts' = receipts, audit' = audit,
      observed' = event("ordinary", wf, "Update", 0, 0, 0, "Applied", fresh, fresh),
    }

  action grant(value: bool): bool = all {
    flows' = flows, author' = value, receipts' = receipts, audit' = audit,
    observed' = event(if (value) "grant" else "revoke", "a", "Update", 0, 0, 0, "Applied", 0, 0),
  }

  action restart = all {
    flows' = flows, author' = author, receipts' = receipts, audit' = audit,
    observed' = event("restart", "a", "Update", 0, 0, 0, "Applied", 0, 0),
  }

  action step =
    nondet wf = Set("a", "b").oneOf()
    nondet kind = Set("Update", "Undo", "Redo").oneOf()
    nondet request = 1.to(6).oneOf()
    nondet skew = Set(0, 0, 0, 1).oneOf()
    val f = flows.get(wf)
    any {
      edit(wf, kind, f.branch[f.index], f.revision - skew, request),
      preview(wf, kind, f.branch[f.index], f.revision - skew),
      failedCommit(wf, kind, f.branch[f.index], f.revision, request),
      publish(wf),
      grant(not(author)),
      restart,
    }

  val safe = flows.keys().forall(wf => {
    val f = flows.get(wf)
    and {
      f.index >= 0,
      f.index < f.branch.length(),
      f.revision >= f.branch[f.index],
    }
  })

  run both_directions_run =
    init
      .then(edit("a", "Update", 1, 1, 1))
      .then(edit("a", "Undo", 2, 2, 2))
      .then(restart)
      .then(edit("a", "Redo", 1, 3, 3))
      .then(edit("a", "Redo", 2, 4, 4))
      .expect(observed.status == "Empty" and flows.get("a").revision == 4)

  run branch_replacement_run =
    init
      .then(edit("a", "Update", 1, 1, 1))
      .then(edit("a", "Update", 2, 2, 2))
      .then(edit("a", "Undo", 3, 3, 3))
      .then(edit("a", "Undo", 2, 4, 4))
      .then(edit("a", "Update", 1, 5, 5))
      .then(edit("a", "Redo", 6, 6, 6))
      .expect(observed.status == "Empty" and flows.get("a").branch == [1, 6])

  run stale_aba_run =
    init
      .then(edit("a", "Update", 1, 1, 1))
      .then(edit("a", "Undo", 2, 2, 2))
      .then(edit("a", "Update", 1, 1, 3))
      .expect(observed.status == "Stale" and audit == 2)

  run exact_retry_run =
    init
      .then(edit("a", "Update", 1, 1, 1))
      .then(edit("b", "Update", 1, 1, 2))
      .then(edit("a", "Undo", 2, 2, 3))
      .then(edit("a", "Update", 1, 1, 1))
      .then(edit("b", "Update", 1, 1, 1))
      .expect(observed.status == "Conflict" and audit == 3)

  run revocation_run =
    init
      .then(edit("a", "Update", 1, 1, 1))
      .then(grant(false))
      .then(edit("a", "Update", 1, 1, 1))
      .then(preview("a", "Undo", 2, 2))
      .then(grant(true))
      .then(failedCommit("a", "Undo", 2, 2, 2))
      .then(preview("a", "Undo", 2, 2))
      .then(publish("a"))
      .then(edit("a", "Undo", 3, 3, 3))
      .expect(observed.status == "Empty" and audit == 1)

  run full_history_run =
    initFull
      .then(edit("a", "Update", MAX_REVISION, MAX_REVISION, 1))
      .expect(observed.status == "Full" and audit == 0)
}
