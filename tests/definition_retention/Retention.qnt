// Two independent workflows with protected history, redo, stale plans, failed
// commits, exact retries, restart and an all or nothing batch.
module definitionRetention {
  type Flow = { branch: List[int], index: int, revision: int }
  type Plan = { status: str, planned: Flow, removed: List[int] }
  type Record = { wf: str, keep: int, version: int, revision: int, removed: List[int], outVersion: int, outRevision: int }
  type Event = { op: str, wf: str, keep: int, version: int, revision: int, otherVersion: int, otherRevision: int, request: int, status: str, removed: List[int], outVersion: int, outRevision: int }

  var flows: str -> Flow
  var pins: str -> List[int]
  var records: int -> Record
  var observed: Event

  pure val quiet = { op: "init", wf: "a", keep: 0, version: 0, revision: 0, otherVersion: 0, otherRevision: 0, request: 0, status: "Applied", removed: List(), outVersion: 0, outRevision: 0 }

  pure def stays(f: Flow, pinned: List[int], keep: int, position: int): bool = or {
    position == 0,
    position >= f.branch.length() - keep,
    position == f.index,
    pinned.select(p => p == f.branch[position]).length() > 0,
  }

  pure def plan(f: Flow, pinned: List[int], keep: int, version: int, revision: int): Plan =
    if (version != f.branch[f.index] or revision != f.revision) { status: "Stale", planned: f, removed: List() }
    else
      val positions = range(0, f.branch.length())
      val removed = positions.select(i => not(stays(f, pinned, keep, i))).foldl(List(), (acc, i) => acc.append(f.branch[i]))
      val survivors = positions.select(i => stays(f, pinned, keep, i)).foldl(List(), (acc, i) => acc.append(f.branch[i]))
      val cursor = range(0, f.index).select(i => stays(f, pinned, keep, i)).length()
      if (removed.length() == 0) { status: "Unchanged", planned: f, removed: List() }
      else { status: "Applied", planned: { branch: survivors, index: cursor, revision: f.revision + 1 }, removed: removed }

  action initWith(first: Flow, firstPins: List[int]): bool = all {
    flows' = Map("a" -> first, "b" -> { branch: [1], index: 0, revision: 1 }),
    pins' = Map("a" -> firstPins, "b" -> List()),
    records' = Map(),
    observed' = quiet,
  }

  action init = initWith({ branch: [1], index: 0, revision: 1 }, List())
  action initPinned = initWith({ branch: [1, 2, 3, 4, 5], index: 4, revision: 5 }, [2])

  action publishUpdate(wf: str): bool =
    val f = flows.get(wf)
    val fresh = f.revision + 1
    val updated = { branch: f.branch.slice(0, f.index + 1).append(fresh), index: f.index + 1, revision: fresh }
    all {
      flows' = flows.set(wf, updated), pins' = pins, records' = records,
      observed' = quiet.with("op", "update").with("wf", wf).with("outVersion", fresh).with("outRevision", fresh),
    }

  action moveBack(wf: str): bool =
    val f = flows.get(wf)
    val applied = f.index > 0
    val fresh = f.revision + 1
    all {
      flows' = if (applied) flows.set(wf, { branch: f.branch, index: f.index - 1, revision: fresh }) else flows,
      pins' = pins, records' = records,
      observed' = quiet.with("op", "undo").with("wf", wf)
        .with("status", if (applied) "Applied" else "Empty")
        .with("outVersion", if (applied) f.branch[f.index - 1] else 0)
        .with("outRevision", if (applied) fresh else 0),
    }

  action cleanupOne(wf: str, keep: int, version: int, revision: int, request: int): bool =
    val f = flows.get(wf)
    val d = plan(f, pins.get(wf), keep, version, revision)
    val known = records.keys().contains(request)
    val blank = { wf: wf, keep: keep, version: version, revision: revision, removed: List(), outVersion: 0, outRevision: 0 }
    val prior = if (known) records.get(request) else blank
    val same = prior.wf == wf and prior.keep == keep and prior.version == version and prior.revision == revision
    val status = if (known) (if (same) "Replayed" else "Conflict") else d.status
    val applied = status == "Applied"
    val removed = if (status == "Replayed") prior.removed else if (applied) d.removed else List()
    val outVersion = if (status == "Replayed") prior.outVersion else if (applied) d.planned.branch[d.planned.index] else 0
    val outRevision = if (status == "Replayed") prior.outRevision else if (applied) d.planned.revision else 0
    val stored = blank.with("removed", removed).with("outVersion", outVersion).with("outRevision", outRevision)
    all {
      flows' = if (applied) flows.set(wf, d.planned) else flows,
      pins' = pins,
      records' = if (applied) records.put(request, stored) else records,
      observed' = { op: "cleanup", wf: wf, keep: keep, version: version, revision: revision, otherVersion: 0, otherRevision: 0, request: request, status: status, removed: removed, outVersion: outVersion, outRevision: outRevision },
    }

  action preview(wf: str, keep: int, version: int, revision: int): bool =
    val d = plan(flows.get(wf), pins.get(wf), keep, version, revision)
    val applied = d.status == "Applied"
    all {
      flows' = flows, pins' = pins, records' = records,
      observed' = { op: "preview", wf: wf, keep: keep, version: version, revision: revision, otherVersion: 0, otherRevision: 0, request: 0, status: d.status, removed: d.removed, outVersion: if (applied) d.planned.branch[d.planned.index] else 0, outRevision: if (applied) d.planned.revision else 0 },
    }

  // A definite failure before commit leaves every durable value unchanged.
  action failedCleanup(wf: str, keep: int, version: int, revision: int, request: int): bool = all {
    flows' = flows, pins' = pins, records' = records,
    observed' = quiet.with("op", "fail").with("wf", wf).with("keep", keep).with("version", version)
      .with("revision", revision).with("request", request).with("status", "Failed"),
  }

  // Both workflows are planned first. A stale later target refuses the batch.
  action batchCleanup(keep: int, version: int, revision: int, otherVersion: int, otherRevision: int): bool =
    val first = plan(flows.get("a"), pins.get("a"), keep, version, revision)
    val second = plan(flows.get("b"), pins.get("b"), keep, otherVersion, otherRevision)
    val accepted = first.status != "Stale" and second.status != "Stale"
    all {
      flows' = if (accepted) flows.set("a", first.planned).set("b", second.planned) else flows,
      pins' = pins, records' = records,
      observed' = quiet.with("op", "batch").with("keep", keep).with("version", version).with("revision", revision)
        .with("otherVersion", otherVersion).with("otherRevision", otherRevision)
        .with("status", if (accepted) "Applied" else "Stale")
        .with("removed", if (accepted) first.removed.concat(second.removed) else List()),
    }

  action restart = all {
    flows' = flows, pins' = pins, records' = records,
    observed' = quiet.with("op", "restart"),
  }

  action step =
    nondet wf = Set("a", "b").oneOf()
    nondet keep = Set(0, 1, 2).oneOf()
    nondet request = 1.to(4).oneOf()
    nondet skew = Set(0, 0, 0, 1).oneOf()
    val f = flows.get(wf)
    val a = flows.get("a")
    val b = flows.get("b")
    any {
      publishUpdate(wf),
      moveBack(wf),
      cleanupOne(wf, keep, f.branch[f.index], f.revision - skew, request),
      preview(wf, keep, f.branch[f.index], f.revision - skew),
      failedCleanup(wf, keep, f.branch[f.index], f.revision, request),
      batchCleanup(keep, a.branch[a.index], a.revision, b.branch[b.index], b.revision - skew),
      restart,
    }

  val safe = flows.keys().forall(wf => {
    val f = flows.get(wf)
    and {
      f.index >= 0,
      f.index < f.branch.length(),
      f.revision >= f.branch[f.branch.length() - 1],
      range(1, f.branch.length()).select(i => f.branch[i] <= f.branch[i - 1]).length() == 0,
    }
  })

  run pinned_history_run =
    initPinned
      .then(cleanupOne("a", 2, 5, 5, 1))
      .then(cleanupOne("a", 0, 5, 6, 2))
      .then(cleanupOne("a", 0, 5, 7, 3))
      .expect(observed.status == "Unchanged" and flows.get("a").branch == [1, 2, 5])

  run redo_removal_run =
    init
      .then(publishUpdate("a"))
      .then(publishUpdate("a"))
      .then(moveBack("a"))
      .then(cleanupOne("a", 0, 2, 4, 1))
      .then(restart)
      .then(cleanupOne("a", 0, 2, 4, 2))
      .expect(observed.status == "Stale" and flows.get("a").branch == [1, 2])

  run exact_retry_run =
    init
      .then(publishUpdate("a"))
      .then(publishUpdate("a"))
      .then(cleanupOne("a", 0, 3, 3, 1))
      .then(publishUpdate("a"))
      .then(cleanupOne("a", 0, 3, 3, 1))
      .then(cleanupOne("b", 0, 1, 1, 1))
      .expect(observed.status == "Conflict" and flows.get("a").branch == [1, 3, 5])

  run failure_run =
    init
      .then(publishUpdate("a"))
      .then(publishUpdate("a"))
      .then(failedCleanup("a", 0, 3, 3, 1))
      .then(preview("a", 0, 3, 3))
      .then(restart)
      .then(cleanupOne("a", 0, 3, 3, 1))
      .expect(observed.status == "Applied" and flows.get("a").branch == [1, 3])

  run late_batch_run =
    init
      .then(publishUpdate("a"))
      .then(publishUpdate("a"))
      .then(publishUpdate("b"))
      .then(publishUpdate("b"))
      .then(batchCleanup(0, 3, 3, 3, 2))
      .then(batchCleanup(0, 3, 3, 3, 3))
      .expect(observed.status == "Applied" and flows.get("a").branch == [1, 3] and flows.get("b").branch == [1, 3])
}
