// Report request of `noko session export`, `logs` and `monitor`
// (docs/migration/noko-session-export-logs-monitor.md). The model covers
// parse, admit, enumerate with the workflow filter, the two status tables, log
// keys, the age bound, stage, recheck, publish, refuse and release. Every
// state keeps the decoded input of the action that produced it, so a replay
// drives the production sessionreport decisions from inputs alone.
//
// Causes are 0 none, 1 succeeded, 2 cancelled, 3 failed, 4 step limit,
// 5 timeout, 6 stalled, 7 ambiguous, 8 exhausted, 9 internal, 10 out of memory.
// Outcomes are 0 none, 1 success, 2 failed, 3 internal, 4 out of memory,
// 5 cancelled, 6 timeout, 7 lost. Dispositions are 0 completed, 1 replaced,
// 2 open, 3 closed uncertain. Session status is 0 created, 1 running,
// 2 suspended, 3 completed, 4 failed, 5 cancelled. Execution status is
// -1 refused, 0 running, 1 completed, 2 failed, 3 cancelled. A log value 0 is
// the JSON null.
module session_reports {
  type Input = {
    op: str, id: int, flag: bool, other: bool, cause: int, disposition: int,
    outcome: int, bound: int, age: int, value: int
  }

  var inp: Input
  var parsed: bool
  var admitted: bool
  var rows: List[int]
  var sessionCode: int
  var executionCode: int
  var staleRow: bool
  var logs: List[int]
  var staged: bool
  var confirmed: bool
  var failedLatch: bool
  var published: int
  var owned: bool
  var writes: int

  pure val MAXMS = 9223372036854775807

  pure def mkInput(o: str, id: int, f: bool, g: bool, c: int, d: int, u: int, b: int, a: int, v: int): Input =
    { op: o, id: id, flag: f, other: g, cause: c, disposition: d, outcome: u, bound: b, age: a, value: v }

  pure def plain(o: str): Input = mkInput(o, 0, false, false, 0, 0, 0, 0, 0, 0)

  pure def limitOf(s: int): int = if (s > MAXMS / 1000) MAXMS else s * 1000
  pure def staleOf(hasBound: bool, s: int, hasAge: bool, a: int): bool =
    hasBound and (not(hasAge) or a > limitOf(s))

  pure def sessionOf(c: int, headerOnly: bool, parked: bool): int =
    if (c == 1) 3 else if (c == 2) 5 else if (c > 2) 4
    else if (headerOnly) 0 else if (parked) 2 else 1

  pure def completedOf(c: int, u: int): int =
    if (u == 1) 1 else if (u == 5) 3 else if (u == 7) (if (c == 0) -1 else 0)
    else if (u == 0) -1 else 2

  pure def executionOf(d: int, u: int, c: int): int =
    if (d != 0 and u != 0) -1
    else if (d == 0) completedOf(c, u)
    else if (d == 1) 2
    else if (d == 2) (if (c == 0) 0 else -1)
    else (if (c == 0) -1 else 0)

  // Keep the list ascending without duplicates, whatever order ids arrive in.
  pure def insertSorted(xs: List[int], x: int): List[int] = {
    val below = xs.select(y => y < x)
    val above = xs.select(y => y > x)
    below.concat([x]).concat(above)
  }

  action init = all {
    inp' = plain("init"),
    parsed' = false, admitted' = false, rows' = [], sessionCode' = 0, executionCode' = -1,
    staleRow' = false, logs' = [], staged' = false, confirmed' = false, failedLatch' = false,
    published' = 0, owned' = false, writes' = 0,
  }

  action parse(ok: bool): bool = all {
    not(parsed), not(failedLatch), published == 0,
    inp' = mkInput("parse", 0, ok, false, 0, 0, 0, 0, 0, 0),
    parsed' = ok, failedLatch' = not(ok),
    admitted' = admitted, rows' = rows, sessionCode' = sessionCode, executionCode' = executionCode,
    staleRow' = staleRow, logs' = logs, staged' = staged, confirmed' = confirmed,
    published' = published, owned' = owned, writes' = writes,
  }

  action admit(ok: bool): bool = all {
    parsed, not(admitted), not(failedLatch), published == 0,
    inp' = mkInput("admit", 0, ok, false, 0, 0, 0, 0, 0, 0),
    admitted' = ok, failedLatch' = not(ok), owned' = ok,
    parsed' = parsed, rows' = rows, sessionCode' = sessionCode, executionCode' = executionCode,
    staleRow' = staleRow, logs' = logs, staged' = staged, confirmed' = confirmed,
    published' = published, writes' = writes,
  }

  // flag is "a workflow filter was given" and other is "the candidate equals it".
  action observe(id: int, hasFilter: bool, equal: bool): bool = all {
    admitted, not(staged), not(failedLatch),
    inp' = mkInput("observe", id, hasFilter, equal, 0, 0, 0, 0, 0, 0),
    rows' = if (not(hasFilter) or equal) insertSorted(rows, id) else rows,
    parsed' = parsed, admitted' = admitted, sessionCode' = sessionCode, executionCode' = executionCode,
    staleRow' = staleRow, logs' = logs, staged' = staged, confirmed' = confirmed,
    failedLatch' = failedLatch, published' = published, owned' = owned, writes' = writes,
  }

  // flag is header only and other is a pending question.
  action sessionRow(c: int, headerOnly: bool, parked: bool): bool = all {
    admitted, not(staged), not(failedLatch),
    inp' = mkInput("session", 0, headerOnly, parked, c, 0, 0, 0, 0, 0),
    sessionCode' = sessionOf(c, headerOnly, parked),
    parsed' = parsed, admitted' = admitted, rows' = rows, executionCode' = executionCode,
    staleRow' = staleRow, logs' = logs, staged' = staged, confirmed' = confirmed,
    failedLatch' = failedLatch, published' = published, owned' = owned, writes' = writes,
  }

  action executionRow(d: int, u: int, c: int): bool = all {
    admitted, not(staged), not(failedLatch),
    inp' = mkInput("execution", 0, false, false, c, d, u, 0, 0, 0),
    executionCode' = executionOf(d, u, c),
    failedLatch' = executionOf(d, u, c) == -1,
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    staleRow' = staleRow, logs' = logs, staged' = staged, confirmed' = confirmed,
    published' = published, owned' = owned, writes' = writes,
  }

  action logKey(present: bool, v: int): bool = all {
    admitted, not(staged), not(failedLatch),
    inp' = mkInput("log", 0, present, false, 0, 0, 0, 0, 0, v),
    logs' = if (present) logs.append(v) else logs,
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    executionCode' = executionCode, staleRow' = staleRow, staged' = staged, confirmed' = confirmed,
    failedLatch' = failedLatch, published' = published, owned' = owned, writes' = writes,
  }

  // flag is "a bound was given" and other is "an event time exists".
  action ageRow(hasBound: bool, s: int, hasAge: bool, a: int): bool = all {
    admitted, not(staged), not(failedLatch),
    inp' = mkInput("age", 0, hasBound, hasAge, 0, 0, 0, s, a, 0),
    staleRow' = staleOf(hasBound, s, hasAge, a),
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    executionCode' = executionCode, logs' = logs, staged' = staged, confirmed' = confirmed,
    failedLatch' = failedLatch, published' = published, owned' = owned, writes' = writes,
  }

  action stage(ok: bool): bool = all {
    admitted, not(staged), not(failedLatch),
    inp' = mkInput("stage", 0, ok, false, 0, 0, 0, 0, 0, 0),
    staged' = ok, failedLatch' = not(ok),
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    executionCode' = executionCode, staleRow' = staleRow, logs' = logs, confirmed' = confirmed,
    published' = published, owned' = owned, writes' = writes,
  }

  action recheck(ok: bool): bool = all {
    staged, not(confirmed), not(failedLatch),
    inp' = mkInput("recheck", 0, ok, false, 0, 0, 0, 0, 0, 0),
    confirmed' = ok, failedLatch' = not(ok),
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    executionCode' = executionCode, staleRow' = staleRow, logs' = logs, staged' = staged,
    published' = published, owned' = owned, writes' = writes,
  }

  action publish = all {
    staged, confirmed, not(failedLatch), published == 0,
    inp' = plain("publish"),
    published' = 1,
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    executionCode' = executionCode, staleRow' = staleRow, logs' = logs, staged' = staged,
    confirmed' = confirmed, failedLatch' = failedLatch, owned' = owned, writes' = writes,
  }

  // A publish request before the gate holds publishes nothing.
  action early = all {
    not(confirmed), published == 0, not(failedLatch),
    inp' = plain("early"),
    published' = published,
    parsed' = parsed, admitted' = admitted, rows' = rows, sessionCode' = sessionCode,
    executionCode' = executionCode, staleRow' = staleRow, logs' = logs, staged' = staged,
    confirmed' = confirmed, failedLatch' = failedLatch, owned' = owned, writes' = writes,
  }

  action release = all {
    owned, published == 1 or failedLatch,
    inp' = plain("release"),
    owned' = false, rows' = [], logs' = [],
    parsed' = parsed, admitted' = admitted, sessionCode' = sessionCode,
    executionCode' = executionCode, staleRow' = staleRow, staged' = staged,
    confirmed' = confirmed, failedLatch' = failedLatch, published' = published, writes' = writes,
  }

  action step = any {
    nondet b = Bool.oneOf()
    parse(b),
    nondet b = Bool.oneOf()
    admit(b),
    nondet id = Set(1, 2, 3, 10).oneOf()
    nondet f = Bool.oneOf()
    nondet e = Bool.oneOf()
    observe(id, f, e),
    nondet c = 0.to(10).oneOf()
    nondet h = Bool.oneOf()
    nondet p = Bool.oneOf()
    sessionRow(c, h, p),
    nondet d = 0.to(3).oneOf()
    nondet u = 0.to(7).oneOf()
    nondet c = Set(0, 2, 3).oneOf()
    executionRow(d, u, c),
    nondet p = Bool.oneOf()
    nondet v = 0.to(2).oneOf()
    logKey(p, v),
    nondet b = Bool.oneOf()
    nondet s = Set(0, 2, 18446744073709552).oneOf()
    nondet h = Bool.oneOf()
    nondet a = Set(0, 1000, 2000, 2001).oneOf()
    ageRow(b, s, h, a),
    nondet b = Bool.oneOf()
    stage(b),
    nondet b = Bool.oneOf()
    recheck(b),
    publish,
    early,
    release,
  }

  val strictlyAscending = rows.indices().forall(i => if (i == 0) true else rows[i - 1] < rows[i])

  val inv = and {
    writes == 0,
    published <= 1,
    published == 1 implies (parsed and admitted and staged and confirmed and not(failedLatch)),
    strictlyAscending,
    executionCode >= -1 and executionCode <= 3,
  }

  run orderedSuccessTest = init.then(parse(true)).then(admit(true))
    .then(observe(10, true, true)).then(observe(3, true, false)).then(observe(2, true, true))
    .then(stage(true)).then(recheck(true)).then(publish).then(release)
    .expect(published == 1 and rows == [] and not(owned))

  run sessionTableTest = init.then(parse(true)).then(admit(true))
    .then(sessionRow(0, true, false)).then(sessionRow(0, false, true)).then(sessionRow(0, false, false))
    .then(sessionRow(1, false, false)).then(sessionRow(2, false, false)).then(sessionRow(3, false, false))
    .then(sessionRow(4, false, false)).then(sessionRow(5, false, false)).then(sessionRow(6, false, false))
    .then(sessionRow(7, false, false)).then(sessionRow(8, false, false)).then(sessionRow(9, false, false))
    .then(sessionRow(10, false, false))

  run executionTableTest = init.then(parse(true)).then(admit(true))
    .then(executionRow(0, 1, 0)).then(executionRow(0, 2, 3)).then(executionRow(0, 3, 9))
    .then(executionRow(0, 4, 10)).then(executionRow(0, 6, 5)).then(executionRow(0, 5, 2))
    .then(executionRow(1, 0, 0)).then(executionRow(2, 0, 0)).then(executionRow(3, 0, 3))
    .then(executionRow(0, 7, 7))

  run parkedTest = init.then(parse(true)).then(admit(true)).then(sessionRow(0, false, true))

  run uncertainTest = init.then(parse(true)).then(admit(true)).then(executionRow(3, 0, 3))

  run logsTest = init.then(parse(true)).then(admit(true))
    .then(logKey(true, 0)).then(logKey(false, 1)).then(logKey(true, 2)).then(logKey(true, 2))

  run boundaryTest = init.then(parse(true)).then(admit(true))
    .then(ageRow(true, 2, true, 2000)).then(ageRow(true, 2, true, 2001))
    .then(ageRow(false, 0, false, 0))

  run missingAgeTest = init.then(parse(true)).then(admit(true)).then(ageRow(true, 2, false, 0))

  run saturationTest = init.then(parse(true)).then(admit(true))
    .then(ageRow(true, 18446744073709552, true, 1000))

  run earlyTest = init.then(parse(true)).then(admit(true)).then(stage(true)).then(early)

  run refusalTest = init.then(parse(true)).then(admit(true)).then(stage(true))
    .then(recheck(false)).then(release)

  run usageTest = init.then(parse(false))

  run damagedTest = init.then(parse(true)).then(admit(true)).then(executionRow(2, 0, 3)).then(release)
}
