// Version histories of two workflows whose sequence numbers collide: append
// after a cursor move, stale edits, retention removal, owned lookup, cursor
// paging, failed commits and restart.
module definitionCli {
  type Flow = { owned: List[int], listed: List[int], cursor: int, revision: int }
  type Event = { op: str, wf: str, arg: int, expected: int, scope: str, status: str, result: List[int] }

  var flows: str -> Flow
  var observed: Event

  pure def event(op: str, wf: str, arg: int, expected: int, scope: str, status: str, result: List[int]): Event =
    { op: op, wf: wf, arg: arg, expected: expected, scope: scope, status: status, result: result }

  pure def member(items: List[int], value: int): bool =
    items.indices().exists(i => items[i] == value)

  pure def newestFirst(items: List[int]): List[int] =
    items.foldl(List(), (acc, x) => List(x).concat(acc))

  pure val fresh = { owned: List(1), listed: List(1), cursor: 1, revision: 1 }

  action init = all {
    flows' = Map("a" -> fresh, "b" -> fresh),
    observed' = event("init", "a", 0, 0, "Listed", "Applied", List()),
  }

  // The adapter fence refuses a stale revision before the production append.
  action appendVersion(wf: str, expected: int): bool =
    val f = flows.get(wf)
    val mintedVersion = f.revision + 1
    val applied = expected == f.revision
    val kept = f.listed.select(x => x <= f.cursor)
    val updated = { owned: f.owned.append(mintedVersion), listed: kept.append(mintedVersion), cursor: mintedVersion, revision: mintedVersion }
    all {
      flows' = if (applied) flows.set(wf, updated) else flows,
      observed' = event("append", wf, 0, expected, "Listed", if (applied) "Applied" else "Stale", if (applied) List(mintedVersion) else List()),
    }

  action moveCursor(wf: str, target: int): bool =
    val f = flows.get(wf)
    val applied = member(f.listed, target)
    all {
      flows' = if (applied) flows.set(wf, f.with("cursor", target).with("revision", f.revision + 1)) else flows,
      observed' = event("move", wf, target, 0, "Listed", if (applied) "Applied" else "Missing", List()),
    }

  action retainEntry(wf: str, target: int): bool =
    val f = flows.get(wf)
    val applied = member(f.listed, target) and target != f.cursor
    val updated = f.with("listed", f.listed.select(x => x != target)).with("revision", f.revision + 1)
    all {
      flows' = if (applied) flows.set(wf, updated) else flows,
      observed' = event("retain", wf, target, 0, "Listed", if (applied) "Applied" else "Missing", List()),
    }

  action lookupVersion(wf: str, target: int, scope: str): bool =
    val f = flows.get(wf)
    val found = member(if (scope == "Owned") f.owned else f.listed, target)
    all {
      flows' = flows,
      observed' = event("lookup", wf, target, 0, scope, if (found) "Found" else "Missing", if (found) List(target) else List()),
    }

  // before is exclusive and zero starts at the newest.
  action pageVersions(wf: str, before: int, limit: int): bool =
    val f = flows.get(wf)
    val known = before == 0 or member(f.listed, before)
    val older = newestFirst(f.listed.select(x => before == 0 or x < before))
    val size_ = if (older.length() < limit) older.length() else limit
    all {
      flows' = flows,
      observed' = event("page", wf, before, limit, "Listed", if (known) "Found" else "UnknownCursor", if (known) older.slice(0, size_) else List()),
    }

  action failedCommit(wf: str): bool = all {
    flows' = flows,
    observed' = event("fail", wf, 0, 0, "Listed", "Failed", List()),
  }

  action restart = all {
    flows' = flows,
    observed' = event("restart", "a", 0, 0, "Listed", "Applied", List()),
  }

  action step =
    nondet wf = Set("a", "b").oneOf()
    nondet target = 1.to(8).oneOf()
    nondet limit = 1.to(3).oneOf()
    nondet skew = Set(0, 0, 0, 1).oneOf()
    nondet scope = Set("Listed", "Owned").oneOf()
    val f = flows.get(wf)
    any {
      appendVersion(wf, f.revision - skew),
      moveCursor(wf, target),
      retainEntry(wf, target),
      lookupVersion(wf, target, scope),
      pageVersions(wf, target, limit),
      pageVersions(wf, 0, limit),
      failedCommit(wf),
      restart,
    }

  val safe = flows.keys().forall(wf => {
    val f = flows.get(wf)
    and {
      member(f.listed, f.cursor),
      f.listed.indices().forall(i => member(f.owned, f.listed[i])),
      f.revision >= f.cursor,
    }
  })

  run isolation_run =
    init
      .then(appendVersion("a", 1))
      .then(appendVersion("a", 2))
      .then(lookupVersion("b", 3, "Owned"))
      .expect(observed.status == "Missing")

  run paging_run =
    init
      .then(appendVersion("a", 1))
      .then(appendVersion("a", 2))
      .then(appendVersion("a", 3))
      .then(pageVersions("a", 0, 2))
      .then(pageVersions("a", 3, 3))
      .then(pageVersions("a", 1, 3))
      .then(pageVersions("a", 7, 3))
      .expect(observed.status == "UnknownCursor")

  run replacement_run =
    init
      .then(appendVersion("a", 1))
      .then(appendVersion("b", 1))
      .then(appendVersion("a", 2))
      .then(moveCursor("a", 1))
      .then(restart)
      .then(appendVersion("a", 4))
      .then(lookupVersion("a", 3, "Listed"))
      .then(lookupVersion("a", 3, "Owned"))
      .expect(observed.status == "Found" and flows.get("a").listed == List(1, 5) and flows.get("b").listed == List(1, 2))

  run stale_run =
    init
      .then(appendVersion("a", 1))
      .then(appendVersion("a", 1))
      .then(failedCommit("a"))
      .then(pageVersions("a", 0, 3))
      .expect(observed.result == List(2, 1))

  run retention_run =
    init
      .then(appendVersion("a", 1))
      .then(appendVersion("a", 2))
      .then(retainEntry("a", 2))
      .then(retainEntry("a", 3))
      .then(restart)
      .then(lookupVersion("a", 2, "Listed"))
      .expect(observed.status == "Missing" and flows.get("a").listed == List(1, 3))
}
