// Bounded model of one local loop read publication
// (docs/migration/noko-loop-read-commands.md).
//
// Slots 0, 1 and 2 hold run IDs 30, 10 and 20, so page order is slot 1, 2, 0.
// Run kinds: 0 clean, 1 repaired, 2 passed only, 3 rejected twice. Every action
// records its name and inputs. A refused read step is absorbing. A refused
// publish changes nothing. odin/loopcli is replayed from these inputs alone by
// tests/loop_cli/replay.
module loop_cli {
  var op: str
  var ok: bool
  var inSlot: int
  var inKind: int
  var inId: bool
  var inDef: bool
  var inRev: bool
  var inFlag: bool
  var begun: bool
  var n: int
  var limit: int
  var filt: int
  var sel: int
  var confirmed: int
  var refused: bool
  var fenced: bool
  var settled: bool
  var published: bool
  var publications: int
  var k0: int
  var k1: int
  var k2: int
  var selected: int
  var sessions: int
  var gates: int
  var checkExit: int

  pure def bit(s: int): int = if (s == 0) 1 else if (s == 1) 2 else 4
  pure def has(mask: int, s: int): bool = (mask / bit(s)) % 2 == 1
  pure def full(count: int): int = if (count == 1) 1 else if (count == 2) 3 else 7
  pure def gateCount(k: int): int = if (k == 1) 3 else if (k == 2) 1 else 2
  pure def matches(f: int, k: int): bool =
    or { f == 0, and { f == 1, or { k == 1, k == 3 } }, and { f == 2, or { k == 0, k == 1 } } }
  // --check exit by kind and selector (0 both roles, 1 review, 2 accept).
  pure def exitOf(k: int, s: int): int =
    if (k == 0) 0
    else if (k == 1) (if (s == 2) 0 else 3)
    else if (k == 2) (if (s == 1) 0 else 1)
    else (if (s == 2) 1 else 3)

  action init = all {
    op' = "init", ok' = true, inSlot' = 0, inKind' = 0, inId' = true, inDef' = true, inRev' = true, inFlag' = true,
    begun' = false, n' = 0, limit' = 1, filt' = 0, sel' = 0, confirmed' = 0, refused' = false, fenced' = false,
    settled' = false, published' = false, publications' = 0, k0' = 0, k1' = 0, k2' = 0,
    selected' = 0, sessions' = 0, gates' = 0, checkExit' = 0,
  }

  action keepRequest = all { begun' = begun, n' = n, limit' = limit, filt' = filt, sel' = sel }
  action keepKinds = all { k0' = k0, k1' = k1, k2' = k2 }
  action keepAnswer = all {
    publications' = publications, selected' = selected, sessions' = sessions, gates' = gates, checkExit' = checkExit,
  }
  action noInputs(flag: bool): bool = all {
    inSlot' = 0, inKind' = 0, inId' = true, inDef' = true, inRev' = true, inFlag' = flag,
  }

  action begin(count: int, lim: int, f: int, s: int): bool = all {
    not(begun),
    op' = "begin", ok' = true, noInputs(true),
    begun' = true, n' = count, limit' = lim, filt' = f, sel' = s,
    confirmed' = confirmed, refused' = refused, fenced' = fenced, settled' = settled, published' = published,
    keepKinds, keepAnswer,
  }

  action admit(slot: int, kind: int, idOk: bool, defOk: bool, revOk: bool): bool = {
    val good = and {
      not(refused), not(fenced), not(published), slot < n, not(has(confirmed, slot)), idOk, defOk, revOk,
    }
    all {
      begun,
      op' = "admit", ok' = good,
      inSlot' = slot, inKind' = kind, inId' = idOk, inDef' = defOk, inRev' = revOk, inFlag' = true,
      confirmed' = if (good) confirmed + bit(slot) else confirmed,
      refused' = or { refused, not(good) },
      fenced' = fenced, settled' = settled, published' = published,
      k0' = if (good and slot == 0) kind else k0,
      k1' = if (good and slot == 1) kind else k1,
      k2' = if (good and slot == 2) kind else k2,
      keepRequest, keepAnswer,
    }
  }

  action fence(held: bool): bool = {
    val good = and { not(refused), not(fenced), confirmed == full(n), held }
    all {
      begun,
      op' = "fence", ok' = good, noInputs(held),
      fenced' = or { fenced, good }, refused' = or { refused, not(good) },
      confirmed' = confirmed, settled' = settled, published' = published,
      keepRequest, keepKinds, keepAnswer,
    }
  }

  action settle(closed: bool): bool = {
    val good = and { not(refused), fenced, not(settled), closed }
    all {
      begun,
      op' = "settle", ok' = good, noInputs(closed),
      settled' = or { settled, good }, refused' = or { refused, not(good) },
      confirmed' = confirmed, fenced' = fenced, published' = published,
      keepRequest, keepKinds, keepAnswer,
    }
  }

  action publish = {
    val good = and { not(refused), settled, not(published) }
    val take1 = 1 < n and matches(filt, k1)
    val c1 = if (take1) 1 else 0
    val take2 = 2 < n and matches(filt, k2) and c1 < limit
    val c2 = if (take2) c1 + 1 else c1
    val take0 = 0 < n and matches(filt, k0) and c2 < limit
    val c3 = if (take0) c2 + 1 else c2
    val total = (if (take1) gateCount(k1) else 0) + (if (take2) gateCount(k2) else 0)
      + (if (take0) gateCount(k0) else 0)
    val mask = (if (take0) 1 else 0) + (if (take1) 2 else 0) + (if (take2) 4 else 0)
    all {
      begun,
      op' = "publish", ok' = good, noInputs(true),
      published' = or { published, good },
      publications' = if (good) publications + 1 else publications,
      selected' = if (good) mask else selected,
      sessions' = if (good) c3 else sessions,
      gates' = if (good) total else gates,
      checkExit' = if (good) exitOf(k0, sel) else checkExit,
      confirmed' = confirmed, refused' = refused, fenced' = fenced, settled' = settled,
      keepRequest, keepKinds,
    }
  }

  action step = any {
    nondet count = 1.to(3).oneOf()
    nondet lim = 1.to(3).oneOf()
    nondet f = 0.to(2).oneOf()
    nondet s = 0.to(2).oneOf()
    begin(count, lim, f, s),
    nondet slot = 0.to(2).oneOf()
    nondet kind = 0.to(3).oneOf()
    nondet fault = 0.to(9).oneOf()
    admit(slot, kind, fault != 0, fault != 1, fault != 2),
    nondet held = 0.to(5).oneOf()
    fence(held != 0),
    nondet closed = 0.to(5).oneOf()
    settle(closed != 0),
    publish,
  }

  val safe = and {
    publications <= 1,
    published implies and { confirmed == full(n), fenced, settled },
    published implies sessions <= limit,
    published implies selected <= full(n),
    settled implies fenced,
  }

  run success_run = init.then(begin(2, 3, 0, 0)).then(admit(0, 0, true, true, true))
    .then(admit(1, 1, true, true, true)).then(fence(true)).then(settle(true)).then(publish)
    .expect(and { published, selected == 3, sessions == 2, gates == 5, checkExit == 0 })
  run skipped_grant_run = init.then(begin(2, 3, 0, 0)).then(admit(0, 0, true, true, true))
    .then(fence(true)).then(settle(true)).then(publish)
    .expect(and { refused, not(published), publications == 0 })
  run wrong_identity_run = init.then(begin(1, 3, 0, 0)).then(admit(0, 0, true, false, true))
    .then(fence(true)).then(settle(true)).then(publish)
    .expect(and { refused, not(published), publications == 0 })
  run stale_second_run = init.then(begin(2, 3, 0, 0)).then(admit(0, 0, true, true, true))
    .then(admit(1, 0, true, true, false)).then(fence(true)).then(settle(true)).then(publish)
    .expect(and { refused, not(published), publications == 0 })
  run late_fence_run = init.then(begin(1, 3, 0, 0)).then(admit(0, 0, true, true, true))
    .then(fence(false)).then(settle(true)).then(publish)
    .expect(and { refused, not(published), publications == 0 })
  run failed_close_run = init.then(begin(1, 3, 0, 0)).then(admit(0, 0, true, true, true))
    .then(fence(true)).then(settle(false)).then(publish)
    .expect(and { refused, fenced, not(settled), not(published), publications == 0 })
  run repeated_publish_run = init.then(begin(1, 3, 0, 0)).then(admit(0, 0, true, true, true))
    .then(fence(true)).then(settle(true)).then(publish).then(publish)
    .expect(and { published, publications == 1, not(ok), not(refused) })
  run filter_then_limit_run = init.then(begin(3, 1, 1, 0)).then(admit(0, 0, true, true, true))
    .then(admit(1, 0, true, true, true)).then(admit(2, 1, true, true, true))
    .then(fence(true)).then(settle(true)).then(publish)
    .expect(and { published, selected == 4, sessions == 1, gates == 3 })
  run off_page_run = init.then(begin(2, 1, 0, 0)).then(admit(0, 0, true, true, true))
    .then(admit(1, 1, true, true, true)).then(fence(true)).then(settle(true)).then(publish)
    .expect(and { published, selected == 2, sessions == 1, gates == 3 })
  run pending_pass_run = init.then(begin(1, 3, 0, 0)).then(admit(0, 2, true, true, true))
    .then(fence(true)).then(settle(true)).then(publish)
    .expect(and { published, checkExit == 1 })
  run rejection_precedence_run = init.then(begin(1, 3, 0, 0)).then(admit(0, 1, true, true, true))
    .then(fence(true)).then(settle(true)).then(publish)
    .expect(and { published, checkExit == 3 })
}
