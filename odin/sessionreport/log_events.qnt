// Stored backend events of `noko session logs`
// (docs/migration/noko-stored-session-log-events.md). Two dispatched attempts
// share one bounded pending batch that belongs to the bound one. A record of
// the bound attempt commits it, the reader joins sequences and publishes one
// value for each attempt with events, in Dispatch order. Every state keeps the
// decoded input of its action so a replay drives the production sessionreport
// decisions from inputs alone.
//
// Classes are 1 output, 2 snapshot, 3 warning, 4 usage, 5 other. Attempt 1 was
// dispatched before attempt 2. Attempt 0 means no bound attempt.
module log_events {
  type Input = { op: str, attempt: int, cls: int, count: int, previous: int, last: int, flag: bool }

  var inp: Input
  var live: int
  var pending: List[int]
  var first: List[int]
  var second: List[int]
  var failed: bool
  var confirmed: bool
  var published: int
  var logs: List[List[int]]
  var owned: bool

  pure val LIMIT = 20

  pure def mkInput(o: str, a: int, c: int, n: int, p: int, l: int, f: bool): Input =
    { op: o, attempt: a, cls: c, count: n, previous: p, last: l, flag: f }

  pure def plain(o: str): Input = mkInput(o, 0, 0, 0, 0, 0, false)

  pure def suffix(xs: List[int]): List[int] =
    if (length(xs) > LIMIT) xs.slice(length(xs) - LIMIT, length(xs)) else xs

  pure def copies(c: int, n: int): List[int] = range(0, n).foldl([], (acc, i) => acc.append(c))

  pure def followsOf(previous: int, last: int, count: int): bool =
    and {
      count >= 1,
      count <= LIMIT,
      last >= count,
      or { last - count == previous, and { last - count > previous, count == LIMIT } }
    }

  pure def present(a: List[int], b: List[int]): List[List[int]] =
    [a, b].select(xs => length(xs) > 0)

  action init = all {
    inp' = plain("init"),
    live' = 0, pending' = [], first' = [], second' = [], failed' = false,
    confirmed' = false, published' = 0, logs' = [], owned' = true,
  }

  // A new or replacement attempt starts with nothing pending.
  action bindAttempt(a: int): bool = all {
    owned, not(failed), published == 0, not(confirmed),
    inp' = mkInput("bind", a, 0, 0, 0, 0, false),
    live' = a, pending' = [],
    first' = first, second' = second, failed' = failed, confirmed' = confirmed,
    published' = published, logs' = logs, owned' = owned,
  }

  action admitClasses(c: int, n: int): bool = all {
    owned, live != 0, not(failed), published == 0, not(confirmed),
    inp' = mkInput("admit", 0, c, n, 0, 0, false),
    pending' = suffix(pending.concat(copies(c, n))),
    live' = live, first' = first, second' = second, failed' = failed, confirmed' = confirmed,
    published' = published, logs' = logs, owned' = owned,
  }

  // A record of attempt a commits only the batch of the bound attempt a.
  action commitBatch(a: int): bool = all {
    owned, not(failed), published == 0, not(confirmed),
    inp' = mkInput("commit", a, 0, 0, 0, 0, false),
    first' = if (a == 1 and live == 1) suffix(first.concat(pending)) else first,
    second' = if (a == 2 and live == 2) suffix(second.concat(pending)) else second,
    pending' = if (a == live) [] else pending,
    live' = live, failed' = failed, confirmed' = confirmed,
    published' = published, logs' = logs, owned' = owned,
  }

  action joinBatch(previous: int, last: int, n: int): bool = all {
    owned, not(failed), published == 0, not(confirmed),
    inp' = mkInput("join", 0, 0, n, previous, last, false),
    failed' = not(followsOf(previous, last, n)),
    live' = live, pending' = pending, first' = first, second' = second, confirmed' = confirmed,
    published' = published, logs' = logs, owned' = owned,
  }

  action confirmRead(ok: bool): bool = all {
    owned, not(failed), published == 0, not(confirmed),
    inp' = mkInput("confirm", 0, 0, 0, 0, 0, ok),
    confirmed' = ok, failed' = not(ok),
    live' = live, pending' = pending, first' = first, second' = second,
    published' = published, logs' = logs, owned' = owned,
  }

  // Publication before confirmation or after a failure publishes nothing.
  action publishLogs = all {
    owned, published == 0,
    inp' = plain("publish"),
    published' = if (confirmed and not(failed)) 1 else 0,
    logs' = if (confirmed and not(failed)) present(first, second) else logs,
    live' = live, pending' = pending, first' = first, second' = second, failed' = failed,
    confirmed' = confirmed, owned' = owned,
  }

  action releaseRows = all {
    owned, published == 1 or failed,
    inp' = plain("release"),
    owned' = false, live' = 0, pending' = [], first' = [], second' = [], logs' = [],
    failed' = failed, confirmed' = confirmed, published' = published,
  }

  action step = any {
    nondet a = Set(1, 2).oneOf()
    bindAttempt(a),
    nondet c = 1.to(5).oneOf()
    nondet n = Set(1, 2, 19, 20, 21).oneOf()
    admitClasses(c, n),
    nondet a = Set(1, 2).oneOf()
    commitBatch(a),
    nondet p = Set(0, 3).oneOf()
    nondet l = Set(1, 4, 5, 40).oneOf()
    nondet n = Set(1, 2, 20).oneOf()
    joinBatch(p, l, n),
    nondet b = Bool.oneOf()
    confirmRead(b),
    publishLogs,
    releaseRows,
  }

  val inv = and {
    length(pending) <= LIMIT,
    length(first) <= LIMIT,
    length(second) <= LIMIT,
    published <= 1,
    published == 1 implies (confirmed and not(failed)),
    failed implies length(logs) == 0,
  }

  run absenceTest = init.then(confirmRead(true)).then(publishLogs)
    .expect(published == 1 and logs == [])

  run duplicateTest = init.then(bindAttempt(1)).then(admitClasses(1, 2)).then(commitBatch(1))
    .then(admitClasses(3, 1)).then(commitBatch(1)).then(confirmRead(true)).then(publishLogs)
    .expect(logs == [[1, 1, 3]])

  run overflowTest = init.then(bindAttempt(1)).then(admitClasses(5, 1)).then(admitClasses(2, 19))
    .then(commitBatch(1)).then(admitClasses(4, 1)).then(commitBatch(1))
    .expect(length(first) == 20 and first[0] == 2 and first[19] == 4)

  run changedAttemptTest = init.then(bindAttempt(1)).then(admitClasses(1, 1)).then(commitBatch(2))
    .expect(second == [] and pending == [1])

  run replacementTest = init.then(bindAttempt(1)).then(admitClasses(5, 1)).then(commitBatch(1))
    .then(bindAttempt(2)).then(admitClasses(1, 1)).then(commitBatch(1)).then(commitBatch(2))
    .then(confirmRead(true)).then(publishLogs)
    .expect(logs == [[5], [1]])

  run mismatchTest = init.then(bindAttempt(1)).then(admitClasses(1, 1)).then(commitBatch(1))
    .then(joinBatch(0, 1, 1)).then(joinBatch(1, 5, 2)).then(publishLogs)
    .expect(failed and published == 0 and logs == [])

  run driftTest = init.then(bindAttempt(1)).then(admitClasses(1, 1)).then(commitBatch(1))
    .then(confirmRead(false)).then(publishLogs).then(releaseRows)
    .expect(published == 0 and not(owned))

  run releaseTest = init.then(bindAttempt(2)).then(admitClasses(4, 2)).then(commitBatch(2))
    .then(publishLogs).then(confirmRead(true)).then(publishLogs).then(releaseRows)
    .expect(published == 1 and logs == [] and not(owned))
}
