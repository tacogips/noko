// One read of the confirmed session directory
// (docs/migration/noko-session-directory.md): admission, candidate
// confirmation, filter, page, latest and finish. Every state keeps the decoded
// input of the action that produced it, so a replay drives the public
// sessiondirectory decisions from inputs alone. Order, cursor and limit are
// written here independently of the Odin code.
module session_directory {
  type Input = { op: str, ok: bool, id: int, wf: str, startMs: int, boot: int, status: str, limit: int, after: int }
  type Row = { id: int, wf: str, startMs: int, boot: int, status: str }

  var inp: Input
  var phase: str
  var rows: List[Row]
  var failed: bool
  var matched: List[int]
  var filterWf: str
  var filterStatus: str
  var published: bool
  var result: List[int]

  pure def blank(o: str): Input =
    { op: o, ok: false, id: 0, wf: "", startMs: 0, boot: 0, status: "", limit: 0, after: 0 }

  pure def before(a: Row, b: Row): bool =
    a.boot < b.boot or (a.boot == b.boot and (a.startMs > b.startMs or (a.startMs == b.startMs and a.id < b.id)))

  pure def place(sorted: List[Row], r: Row): List[Row] =
    sorted.select(x => before(x, r)).append(r).concat(sorted.select(x => not(before(x, r))))

  pure def ordered(xs: List[Row], wf: str, status: str): List[Row] =
    xs.select(r => (wf == "" or r.wf == wf) and (status == "" or r.status == status))
      .foldl(List(), (acc, r) => place(acc, r))

  pure def idsOf(xs: List[Row]): List[int] = xs.foldl(List(), (acc, r) => acc.append(r.id))

  pure def suffixAfter(xs: List[int], cursor: int): { seen: bool, rest: List[int] } =
    if (cursor == 0) { seen: true, rest: xs }
    else xs.foldl({ seen: false, rest: List() }, (acc, x) =>
      if (acc.seen) { seen: true, rest: acc.rest.append(x) }
      else { seen: x == cursor, rest: acc.rest })

  pure def takeFirst(xs: List[int], limit: int): List[int] =
    xs.foldl(List(), (acc, x) => if (acc.length() < limit) acc.append(x) else acc)

  pure def oneBoot(xs: List[Row]): bool =
    xs.foldl(true, (acc, r) => acc and r.boot == xs[0].boot)

  action init = all {
    inp' = blank("init"),
    phase' = "start",
    rows' = List(),
    failed' = false,
    matched' = List(),
    filterWf' = "",
    filterStatus' = "",
    published' = false,
    result' = List(),
  }

  // A denied request reads nothing and ends.
  action admitRead(ok: bool): bool = all {
    phase == "start",
    inp' = { op: "admit", ok: ok, id: 0, wf: "", startMs: 0, boot: 0, status: "", limit: 0, after: 0 },
    phase' = if (ok) "scan" else "done",
    rows' = rows, failed' = failed, matched' = matched,
    filterWf' = filterWf, filterStatus' = filterStatus,
    published' = published, result' = result,
  }

  action confirmRow(id: int, wf: str, startMs: int, boot: int, status: str): bool = all {
    phase == "scan",
    not(failed),
    rows.length() < 4,
    rows.select(r => r.id == id).length() == 0,
    inp' = { op: "confirm", ok: true, id: id, wf: wf, startMs: startMs, boot: boot, status: status, limit: 0, after: 0 },
    rows' = rows.append({ id: id, wf: wf, startMs: startMs, boot: boot, status: status }),
    phase' = phase, failed' = failed, matched' = matched,
    filterWf' = filterWf, filterStatus' = filterStatus,
    published' = published, result' = result,
  }

  action rejectRow: bool = all {
    phase == "scan",
    inp' = blank("reject"),
    failed' = true,
    phase' = phase, rows' = rows, matched' = matched,
    filterWf' = filterWf, filterStatus' = filterStatus,
    published' = published, result' = result,
  }

  action narrow(wf: str, status: str): bool = all {
    phase == "scan",
    inp' = { op: "filter", ok: false, id: 0, wf: wf, startMs: 0, boot: 0, status: status, limit: 0, after: 0 },
    phase' = "filtered",
    filterWf' = wf,
    filterStatus' = status,
    matched' = if (failed) List() else idsOf(ordered(rows, wf, status)),
    rows' = rows, failed' = failed,
    published' = false, result' = List(),
  }

  action fetchPage(limit: int, after: int): bool = all {
    phase == "filtered",
    inp' = { op: "page", ok: false, id: 0, wf: "", startMs: 0, boot: 0, status: "", limit: limit, after: after },
    published' = (not(failed) and suffixAfter(matched, after).seen),
    result' =
      if (not(failed) and suffixAfter(matched, after).seen) takeFirst(suffixAfter(matched, after).rest, limit)
      else List(),
    phase' = phase, rows' = rows, failed' = failed, matched' = matched,
    filterWf' = filterWf, filterStatus' = filterStatus,
  }

  // Latest takes the workflow filter only.
  action fetchLatest: bool = all {
    phase == "filtered",
    filterStatus == "",
    inp' = blank("latest"),
    published' = (not(failed) and oneBoot(ordered(rows, filterWf, ""))),
    result' =
      if (not(failed) and oneBoot(ordered(rows, filterWf, ""))) takeFirst(matched, 1)
      else List(),
    phase' = phase, rows' = rows, failed' = failed, matched' = matched,
    filterWf' = filterWf, filterStatus' = filterStatus,
  }

  action finishRead: bool = all {
    phase == "filtered" or phase == "done",
    inp' = blank("finish"),
    phase' = "done",
    rows' = rows, failed' = failed, matched' = matched,
    filterWf' = filterWf, filterStatus' = filterStatus,
    published' = published, result' = result,
  }

  action step = any {
    all {
      nondet ok = Set(true, false).oneOf()
      admitRead(ok)
    },
    all {
      nondet id = Set(2, 3, 7, 10).oneOf()
      nondet wf = Set("a", "b").oneOf()
      nondet startMs = Set(5, 9).oneOf()
      nondet boot = Set(0, 1).oneOf()
      nondet status = Set("completed", "failed").oneOf()
      confirmRow(id, wf, startMs, boot, status)
    },
    rejectRow,
    all {
      nondet wf = Set("", "a").oneOf()
      nondet status = Set("", "failed").oneOf()
      narrow(wf, status)
    },
    all {
      nondet limit = Set(0, 1, 2, 4).oneOf()
      nondet after = Set(0, 2, 3, 10).oneOf()
      fetchPage(limit, after)
    },
    fetchLatest,
    finishRead,
  }

  val noPublishAfterFailure = failed implies (not(published) and result.length() == 0)
  val deniedReadsNothing = (phase == "start") implies rows.length() == 0
  val resultsAreMatched = result.indices().forall(i => matched.indices().exists(j => matched[j] == result[i]))
  val inv = noPublishAfterFailure and deniedReadsNothing and resultsAreMatched

  // Deterministic witnesses.
  run denialTest =
    init.then(admitRead(false)).then(finishRead)
      .expect(rows.length() == 0 and not(published))
  run deniedConfirmTest =
    init.then(admitRead(false)).then(confirmRow(2, "a", 5, 0, "completed")).fail()
  run staleTailTest =
    init.then(admitRead(true)).then(confirmRow(2, "a", 9, 0, "completed")).then(rejectRow)
      .then(narrow("", "")).then(fetchPage(1, 0)).then(finishRead)
      .expect(failed and not(published) and result == List())
  run tiedStartTest =
    init.then(admitRead(true)).then(confirmRow(10, "a", 5, 0, "completed")).then(confirmRow(2, "a", 5, 0, "completed"))
      .then(narrow("", "")).then(fetchPage(4, 0))
      .expect(matched == List(2, 10) and result == List(2, 10))
  run continuationTest =
    init.then(admitRead(true)).then(confirmRow(10, "a", 5, 0, "completed")).then(confirmRow(2, "a", 5, 0, "completed"))
      .then(narrow("", "")).then(fetchPage(1, 0)).then(fetchPage(1, 2)).then(fetchPage(1, 10))
      .expect(published and result == List())
  run emptySelectionTest =
    init.then(admitRead(true)).then(narrow("", "")).then(fetchPage(2, 0)).then(fetchLatest)
      .expect(published and result == List())
  run limitAfterFilterTest =
    init.then(admitRead(true)).then(confirmRow(2, "b", 9, 0, "completed")).then(confirmRow(10, "a", 5, 0, "completed"))
      .then(narrow("a", "")).then(fetchPage(1, 0))
      .expect(result == List(10))
  run latestWorkflowTest =
    init.then(admitRead(true)).then(confirmRow(2, "b", 9, 0, "completed")).then(confirmRow(10, "a", 5, 0, "completed"))
      .then(narrow("a", "")).then(fetchLatest)
      .expect(published and result == List(10))
  run crossBootLatestTest =
    init.then(admitRead(true)).then(confirmRow(2, "a", 9, 0, "completed")).then(confirmRow(10, "a", 5, 1, "failed"))
      .then(narrow("", "")).then(fetchLatest)
      .expect(not(published) and result == List())
  run missingCursorTest =
    init.then(admitRead(true)).then(confirmRow(2, "a", 9, 0, "completed")).then(narrow("", "")).then(fetchPage(0, 7))
      .expect(not(published))
}
