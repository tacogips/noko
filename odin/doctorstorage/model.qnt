module model {
  // Read-only storage accounting of one report. Roots are selected by scope,
  // each listed child spends its own visit budget, completed children become
  // rows and `finish` sums every row before taking the visible prefix. Names
  // are digits whose order is the path order. `inp` carries each step's
  // operation and inputs so the replay can drive the public production
  // decisions of odin/doctorstorage from the trace alone.
  type Row = { name: int, bytes: int }
  type S = {
    scope: str, isOpen: bool, name: int, remaining: int, pending: int,
    rows: List[Row], reason: str, result: str, total: int, shown: List[int]
  }
  type Inp = { op: str, scope: str, root: str, kind: str, len: int, depth: int, name: int, num: int }

  var s: S
  var inp: Inp

  // The model ceiling stays within signed 64-bit integers so every backend can
  // evaluate it. The replay maps sizes near this ceiling onto the u64 ceiling
  // with the same distance, so production overflows exactly when the model does.
  pure val MAX_SUM = 1000000000000
  pure val MAX_DEPTH = 64

  pure def mk(o: str): Inp = { op: o, scope: "user", root: "user", kind: "other", len: 0, depth: 0, name: 0, num: 0 }
  pure def empty(sc: str): S = {
    scope: sc, isOpen: false, name: 0, remaining: 0, pending: 0,
    rows: [], reason: "none", result: "open", total: 0, shown: []
  }

  pure def isSelected(sc: str, root: str): bool = sc == "all" or sc == root

  pure def before(a: Row, b: Row): bool = or {
    a.bytes > b.bytes,
    and { a.bytes == b.bytes, a.name < b.name }
  }

  pure def place(sorted: List[Row], row: Row): List[Row] = {
    val acc = sorted.foldl({ out: [], placed: false }, (st, cur) =>
      if (not(st.placed) and before(row, cur)) { out: st.out.append(row).append(cur), placed: true }
      else { out: st.out.append(cur), placed: st.placed })
    if (acc.placed) acc.out else acc.out.append(row)
  }

  pure def ranked(rows: List[Row]): List[Row] = rows.foldl([], (sorted, row) => place(sorted, row))
  pure def sumRows(rows: List[Row]): int = rows.foldl(0, (acc, row) => acc + row.bytes)

  action init: bool = all {
    s' = empty("user"),
    inp' = mk("start")
  }

  action beginReport(sc: str): bool = all {
    s' = empty(sc),
    inp' = { ...mk("begin"), scope: sc }
  }

  // A child of an unselected root is never opened.
  action openChild(rootName: str, childName: int, budget: int): bool = all {
    s.result == "open", not(s.isOpen), s.rows.length() < 4,
    s' = if (isSelected(s.scope, rootName))
           { ...s, isOpen: true, name: childName, remaining: budget, pending: 0, reason: "none" }
         else { ...s, reason: "wrong_scope" },
    inp' = { ...mk("open"), root: rootName, name: childName, num: budget }
  }

  // kind is "dir", "link", "other" or "missing" (a failed stat). The depth
  // limit is checked before the budget and a cut node is never charged.
  pure def added(kind: str, byteLen: int): int = if (kind == "other") byteLen else 0

  action visit(depth: int, kind: str, byteLen: int): bool = all {
    s.result == "open", s.isOpen,
    s' = if (depth > MAX_DEPTH) { ...s, reason: "depth_cutoff" }
         else if (s.remaining <= 0) { ...s, reason: "visit_cutoff" }
         else if (kind == "missing") { ...s, remaining: s.remaining - 1, reason: "stat_failed" }
         else if (s.pending + added(kind, byteLen) > MAX_SUM)
           { ...s, remaining: s.remaining - 1, result: "refused", reason: "overflow" }
         else { ...s, remaining: s.remaining - 1, pending: s.pending + added(kind, byteLen), reason: "none" },
    inp' = { ...mk("visit"), depth: depth, kind: kind, len: byteLen }
  }

  action interruptRead: bool = all {
    s.result == "open", s.isOpen,
    s' = { ...s, reason: "interrupted" },
    inp' = mk("interrupt")
  }

  action closeChild: bool = all {
    s.result == "open", s.isOpen,
    s' = { ...s, isOpen: false, rows: s.rows.append({ name: s.name, bytes: s.pending }), pending: 0, remaining: 0 },
    inp' = mk("close")
  }

  pure def visibleNames(rows: List[Row], top: int): List[int] = {
    val ordering = ranked(rows)
    val taken = if (top < ordering.length()) top else ordering.length()
    ordering.slice(0, taken).foldl([], (acc, row) => acc.append(row.name))
  }

  action finish(top: int): bool = all {
    s.result == "open", not(s.isOpen),
    s' = if (sumRows(s.rows) > MAX_SUM) { ...s, result: "refused", reason: "overflow" }
         else { ...s, result: "done", total: sumRows(s.rows), shown: visibleNames(s.rows, top) },
    inp' = { ...mk("finish"), num: top }
  }

  action step: bool = any {
    nondet sc = Set("user", "project", "all").oneOf()
    beginReport(sc),
    nondet rootName = Set("user", "project").oneOf()
    nondet childName = Set(1, 2, 3).oneOf()
    nondet budget = Set(0, 1, 3).oneOf()
    openChild(rootName, childName, budget),
    nondet depth = Set(0, 64, 65).oneOf()
    nondet kind = Set("dir", "link", "other", "missing").oneOf()
    nondet byteLen = Set(0, 3, 20, MAX_SUM).oneOf()
    visit(depth, kind, byteLen),
    interruptRead,
    closeChild,
    nondet top = Set(0, 1, 2, 20).oneOf()
    finish(top),
  }

  val safe: bool = and {
    s.remaining >= 0,
    s.pending <= MAX_SUM,
    s.result == "done" implies s.total == sumRows(s.rows),
    s.result == "done" implies s.shown.length() <= s.rows.length(),
    s.result != "done" implies s.shown.length() == 0,
  }

  run wrong_scope_run = init.then(beginReport("project")).then(openChild("user", 1, 3))
    .expect(s.reason == "wrong_scope" and not(s.isOpen))

  run link_run = init.then(beginReport("user")).then(openChild("user", 1, 3))
    .then(visit(0, "link", 20)).then(closeChild).then(finish(20))
    .expect(s.total == 0 and s.shown == [1])

  run missing_stat_run = init.then(beginReport("user")).then(openChild("user", 1, 3))
    .then(visit(0, "missing", 20)).then(closeChild).then(finish(20))
    .expect(s.total == 0 and s.rows.length() == 1)

  run interrupted_run = init.then(beginReport("user")).then(openChild("user", 1, 3))
    .then(visit(1, "other", 3)).then(interruptRead).then(closeChild).then(finish(20))
    .expect(s.total == 3)

  run depth_boundary_run = init.then(beginReport("user")).then(openChild("user", 1, 3))
    .then(visit(64, "other", 7)).then(visit(65, "other", 9))
    .expect(s.pending == 7 and s.remaining == 2 and s.reason == "depth_cutoff")

  run exhaustion_run = init.then(beginReport("user")).then(openChild("user", 1, 1))
    .then(visit(0, "other", 3)).then(visit(1, "other", 20))
    .expect(s.pending == 3 and s.reason == "visit_cutoff")

  run tie_run = init.then(beginReport("all"))
    .then(openChild("user", 2, 1)).then(visit(0, "other", 5)).then(closeChild)
    .then(openChild("project", 1, 1)).then(visit(0, "other", 5)).then(closeChild)
    .then(finish(2))
    .expect(s.shown == [1, 2])

  run duplicate_run = init.then(beginReport("all"))
    .then(openChild("user", 1, 1)).then(visit(0, "other", 3)).then(closeChild)
    .then(openChild("project", 1, 1)).then(visit(0, "other", 3)).then(closeChild)
    .then(finish(20))
    .expect(s.total == 6 and s.shown == [1, 1])

  run overflow_run = init.then(beginReport("user")).then(openChild("user", 1, 3))
    .then(visit(0, "other", MAX_SUM)).then(visit(1, "other", 1))
    .expect(s.result == "refused")

  run refusal_run = init.then(beginReport("user"))
    .then(openChild("user", 1, 1)).then(visit(0, "other", MAX_SUM)).then(closeChild)
    .then(openChild("user", 2, 1)).then(visit(0, "other", 1)).then(closeChild)
    .then(finish(1))
    .expect(s.result == "refused" and s.shown.length() == 0)

  run completion_run = init.then(beginReport("user"))
    .then(openChild("user", 1, 3)).then(visit(0, "dir", 96)).then(visit(1, "other", 1))
    .then(visit(1, "other", 2)).then(closeChild)
    .then(openChild("user", 2, 1)).then(visit(0, "other", 20)).then(closeChild)
    .then(finish(1))
    .expect(s.total == 23 and s.shown == [2])

  run zero_top_run = init.then(beginReport("user"))
    .then(openChild("user", 1, 1)).then(visit(0, "other", 3)).then(closeChild)
    .then(finish(0))
    .expect(s.total == 3 and s.shown.length() == 0)
}
