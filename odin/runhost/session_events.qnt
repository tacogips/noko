// Page accumulation and confirmation for `noko session events`
// (docs/migration/noko-session-events.md). The model observes consecutive
// revisions of one journal, may be invalidated by a failed confirmation or by
// an observer anomaly, and publishes exactly one page only after every
// revision through the head. A published call may be followed by the next
// call of the pagination.
//
// Every state records the decoded input of the action that produced it, so a
// replay can drive the production decisions from inputs alone and compare
// each observable at init and after every step. The row alphabet is fixed:
// revisions 3 and 4 share ticket serial 7 with attempts 1 and 2, every other
// revision has its own serial and attempt 1.
module session_events {
  pure val HEAD = 5
  pure val MAX_LIMIT = 3

  type Input = { op: str, after: int, limit: int }
  type Row = { rev: int, serial: int, attempt: int }

  var inp: Input
  var started: bool
  var failed: bool
  var published: bool
  var ready: bool
  var last: int
  var count: int
  var after: int
  var limit: int
  var nextAfter: int
  var hasMore: bool
  var rows: List[Row]

  pure def base(a: int): int = if (a > 1) a else 1
  pure def want(a: int, l: int): int = {
    val room = HEAD - base(a)
    if (l < room) l else room
  }
  pure def serialOf(r: int): int = if (r == 3 or r == 4) 7 else r
  pure def attemptOf(r: int): int = if (r == 4) 2 else 1
  // A finish decision is possible only for a live, fully observed call.
  pure def readyOf(s: bool, f: bool, p: bool, l: int, a: int): bool =
    s and not(f) and not(p) and l == HEAD and a <= HEAD

  action init = all {
    inp' = { op: "init", after: 0, limit: 0 },
    started' = false,
    failed' = false,
    published' = false,
    ready' = false,
    last' = 0,
    count' = 0,
    after' = 0,
    limit' = 0,
    nextAfter' = 0,
    hasMore' = false,
    rows' = [],
  }

  // A new call. The first call, or any call after a published page.
  action begin(a: int, l: int): bool = all {
    not(started) or published,
    a >= 0, a <= HEAD, l >= 1, l <= MAX_LIMIT,
    inp' = { op: "begin", after: a, limit: l },
    started' = true,
    failed' = false,
    published' = false,
    ready' = readyOf(true, false, false, 1, a),
    last' = 1,
    count' = 0,
    after' = a,
    limit' = l,
    nextAfter' = 0,
    hasMore' = false,
    rows' = [],
  }

  // The next consecutive revision is inside the requested page when it follows
  // the base and the page has room.
  action observe: bool = {
    val observedRevision = last + 1
    val included = observedRevision > base(after) and count < limit
    all {
      started, not(failed), not(published), last < HEAD,
      inp' = { op: "observe", after: 0, limit: 0 },
      last' = observedRevision,
      count' = if (included) count + 1 else count,
      rows' = if (included) rows.append({ rev: observedRevision, serial: serialOf(observedRevision), attempt: attemptOf(observedRevision) }) else rows,
      ready' = readyOf(started, failed, published, observedRevision, after),
      started' = started,
      failed' = failed,
      published' = published,
      after' = after,
      limit' = limit,
      nextAfter' = nextAfter,
      hasMore' = hasMore,
    }
  }

  // A failed final confirmation, a stale receipt, a rebind, replaced files or
  // changed ownership fail the call for good.
  action invalidate: bool = all {
    started, not(published),
    inp' = { op: "invalidate", after: 0, limit: 0 },
    failed' = true,
    ready' = false,
    started' = started,
    published' = published,
    last' = last,
    count' = count,
    after' = after,
    limit' = limit,
    nextAfter' = nextAfter,
    hasMore' = hasMore,
    rows' = rows,
  }

  // A gap or duplicate in the observed revisions also fails the call for good.
  action glitch: bool = all {
    started, not(published),
    inp' = { op: "glitch", after: 0, limit: 0 },
    failed' = true,
    ready' = false,
    started' = started,
    published' = published,
    last' = last,
    count' = count,
    after' = after,
    limit' = limit,
    nextAfter' = nextAfter,
    hasMore' = hasMore,
    rows' = rows,
  }

  action finish: bool = all {
    started, not(failed), not(published), last == HEAD, after <= HEAD,
    inp' = { op: "finish", after: 0, limit: 0 },
    published' = true,
    ready' = false,
    nextAfter' = if (count > 0) base(after) + count else after,
    hasMore' = base(after) + count < HEAD,
    started' = started,
    failed' = failed,
    last' = last,
    count' = count,
    after' = after,
    limit' = limit,
    rows' = rows,
  }

  action step = any {
    nondet a = oneOf(0.to(HEAD))
    nondet l = oneOf(1.to(MAX_LIMIT))
    begin(a, l),
    observe,
    invalidate,
    glitch,
    finish,
  }

  // No early publication and no publication after failure.
  val noEarlyPublish = published implies (last == HEAD and not(failed))
  // The published page has the exact exclusive-slice count and cursor.
  val exactPage = published implies (
    count == want(after, limit) and
    (count > 0 implies nextAfter == base(after) + count) and
    (count == 0 implies nextAfter == after) and
    hasMore == (base(after) + count < HEAD)
  )
  val bounded = count <= limit or not(started)
  val rowsExact = rows.length() == count
  val readyExact = ready == readyOf(started, failed, published, last, after)
  val inv = noEarlyPublish and exactPage and bounded and rowsExact and readyExact

  // Deterministic witnesses.
  // A fully read journal that fails confirmation never publishes.
  run fullThenCorruptTest =
    init.then(begin(0, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(invalidate).expect(failed and not(published) and not(ready) and last == HEAD)
  run fullThenCorruptDeniedTest =
    init.then(begin(0, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(invalidate).then(finish).fail()
  // A stale receipt fails after the first observation and stays failed.
  run staleReceiptTest =
    init.then(begin(1, 2)).then(observe).then(invalidate)
      .expect(failed and not(published) and not(ready) and last == 2)
  run staleReceiptObserveDeniedTest =
    init.then(begin(1, 2)).then(observe).then(invalidate).then(observe).fail()
  run staleReceiptFinishDeniedTest =
    init.then(begin(1, 2)).then(observe).then(invalidate).then(finish).fail()
  // A rebind or changed ownership is the same latched failure before finish.
  run rebindTest =
    init.then(begin(0, 3)).then(observe).then(observe).then(invalidate)
      .expect(failed and not(published) and not(ready) and last == 3)
  run rebindDeniedTest =
    init.then(begin(0, 3)).then(observe).then(observe).then(invalidate).then(finish).fail()
  // A gap after the header fails for good.
  run gapTest =
    init.then(begin(0, 2)).then(glitch)
      .expect(failed and not(published) and not(ready) and last == 1)
  run gapObserveDeniedTest =
    init.then(begin(0, 2)).then(glitch).then(observe).fail()
  run gapFinishDeniedTest =
    init.then(begin(0, 2)).then(glitch).then(finish).fail()
  // A gap after every revision was seen still blocks the page on its own.
  run lateGapTest =
    init.then(begin(0, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(glitch).expect(failed and not(published) and not(ready) and last == HEAD)
  run lateGapDeniedTest =
    init.then(begin(0, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(glitch).then(finish).fail()
  // A duplicate after the first record fails for good, even at the head.
  run duplicateTest =
    init.then(begin(0, 2)).then(observe).then(glitch)
      .expect(failed and not(published) and not(ready) and last == 2)
  run duplicateDeniedTest =
    init.then(begin(0, 2)).then(observe).then(glitch).then(observe).fail()
  // A reissued ticket with a new attempt keeps two rows.
  run changedAttemptTest =
    init.then(begin(2, 3)).then(observe).then(observe).then(observe).then(observe)
      .then(finish)
      .expect(published and count == 3 and rows.nth(0).serial == 7 and rows.nth(1).serial == 7 and
        rows.nth(0).attempt == 1 and rows.nth(1).attempt == 2 and nextAfter == 5 and not(hasMore))
  // The exact final page has no continuation.
  run exactFinalPageTest =
    init.then(begin(3, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(finish).expect(published and count == 2 and nextAfter == 5 and not(hasMore))
  // At the head the page is empty and echoes the input cursor.
  run emptyAtHeadTest =
    init.then(begin(5, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(finish).expect(published and count == 0 and nextAfter == 5 and not(hasMore))
  // H = 5 and limit 2 gives rows 2 and 3 first, with more to come.
  run firstPageHasMoreTest =
    init.then(begin(0, 2)).then(observe).then(observe).then(observe).then(observe)
      .then(finish).expect(published and count == 2 and nextAfter == 3 and hasMore)
  // H = 5 and limit 2 gives [2, 3], [4, 5], then [] with no gap or overlap.
  run contiguousPagesTest =
    init.then(begin(0, 2)).then(observe).then(observe).then(observe).then(observe).then(finish)
      .then(begin(3, 2)).then(observe).then(observe).then(observe).then(observe).then(finish)
      .then(begin(5, 2)).then(observe).then(observe).then(observe).then(observe).then(finish)
      .expect(published and count == 0 and nextAfter == 5 and not(hasMore) and rows.length() == 0)
  // Finish before the head is rejected.
  run earlyFinishTest =
    init.then(begin(0, 2)).then(observe)
      .expect(not(published) and not(ready) and not(failed) and last == 2)
  run earlyFinishDeniedTest =
    init.then(begin(0, 2)).then(observe).then(finish).fail()
}
