module providers {
  // Local provider metadata of two private namespaces. Each namespace holds
  // two possible registrations, alpha (id 1) and beta (id 2), one built-in
  // codex observation (id 3 is the reserved built-in) and one bounded head.
  // Drivers: 1 codex (declares the default model, code 9), 2 openai (none).
  // Model codes 1 and 2 are custom declarations. A view entry is
  // code * 10 + tags with tag 1 for default and 2 for custom. Observation
  // states: 0 none, 1 unknown, 2 configured, 3 unavailable, 4 failed. Revision
  // 100 stands for the largest stored revision. Every step records its inputs
  // in `inp` so a production replay can follow the trace alone.
  type R = { on: bool, driver: int, custom: List[int], obs: int }
  type N = { rev: int, a: R, b: R, bobs: int, va: List[int], vb: List[int], ord: List[int] }
  type S = { x: N, y: N, reason: str }
  type Inp = { op: str, n: int, id: int, driver: int, ms: List[int], hasm: bool, ex: int, g: bool, st: int }
  var s: S
  var inp: Inp

  pure val noreg: R = { on: false, driver: 0, custom: [], obs: 0 }
  pure def has(l: List[int], v: int): bool = l.indices().exists(i => l[i] == v)
  pure def uniq(l: List[int]): List[int] = l.foldl([], (acc, v) => if (has(acc, v)) acc else acc.append(v))
  pure def view(r: R): List[int] =
    if (not(r.on)) []
    else uniq((if (r.driver == 1) [9] else []).concat(r.custom)).foldl([], (acc, c) =>
      acc.append(c * 10 + (if (r.driver == 1 and c == 9) 1 else 0) + (if (has(r.custom, c)) 2 else 0)))
  pure def shown(c: N): N = {
    ...c, va: view(c.a), vb: view(c.b),
    ord: (if (c.a.on) [1] else []).concat(if (c.b.on) [2] else [])
  }
  pure def reg(c: N, id: int): R = if (id == 1) c.a else c.b
  pure def storeReg(c: N, id: int, r: R): N = if (id == 1) { ...c, a: r } else { ...c, b: r }

  pure def guard(c: N, ex: int, g: bool): str =
    if (not(g)) "forbidden"
    else if (ex != c.rev) "stale_revision"
    else if (c.rev >= 100) "revision_exhausted"
    else "ok"

  pure def bumped(c: N): N = shown({ ...c, rev: c.rev + 1 })

  pure val blank: N = { rev: 0, a: noreg, b: noreg, bobs: 0, va: [], vb: [], ord: [] }
  pure def mk(o: str): Inp = { op: o, n: 1, id: 0, driver: 0, ms: [], hasm: false, ex: 0, g: true, st: 0 }

  def ns(n: int): N = if (n == 1) s.x else s.y
  pure def place(cur: S, n: int, c: N, why: str): S =
    if (n == 1) { ...cur, x: c, reason: why } else { ...cur, y: c, reason: why }

  action init: bool = all {
    s' = { x: blank, y: blank, reason: "ok" },
    inp' = mk("start")
  }

  pure def addWhy(c: N, id: int, ex: int, g: bool): str =
    if (guard(c, ex, g) != "ok") guard(c, ex, g)
    else if (id == 3) "reserved"
    else if (reg(c, id).on) "exists"
    else "ok"

  action addEntry(n: int, id: int, driver: int, ms: List[int], hasm: bool, ex: int, g: bool): bool = {
    val c = ns(n)
    val why = addWhy(c, id, ex, g)
    val made = { on: true, driver: driver, custom: if (hasm) uniq(ms) else [], obs: 0 }
    all {
      s' = place(s, n, if (why == "ok") bumped(storeReg(c, id, made)) else c, why),
      inp' = { ...mk("add"), n: n, id: id, driver: driver, ms: ms, hasm: hasm, ex: ex, g: g }
    }
  }

  pure def targetWhy(c: N, id: int, ex: int, g: bool): str =
    if (guard(c, ex, g) != "ok") guard(c, ex, g)
    else if (id == 3) "reserved"
    else if (not(reg(c, id).on)) "missing"
    else "ok"

  pure def updated(old: R, driver: int, ms: List[int], hasm: bool): R = {
    val d = if (driver == 0) old.driver else driver
    val cust = if (hasm) uniq(ms) else old.custom
    val same = d == old.driver and cust == old.custom
    { on: true, driver: d, custom: cust, obs: if (same) old.obs else 0 }
  }

  action changeEntry(n: int, id: int, driver: int, ms: List[int], hasm: bool, ex: int, g: bool): bool = {
    val c = ns(n)
    val why = targetWhy(c, id, ex, g)
    all {
      s' = place(s, n, if (why == "ok") bumped(storeReg(c, id, updated(reg(c, id), driver, ms, hasm))) else c, why),
      inp' = { ...mk("update"), n: n, id: id, driver: driver, ms: ms, hasm: hasm, ex: ex, g: g }
    }
  }

  action removeEntry(n: int, id: int, ex: int, g: bool): bool = {
    val c = ns(n)
    val why = targetWhy(c, id, ex, g)
    all {
      s' = place(s, n, if (why == "ok") bumped(storeReg(c, id, noreg)) else c, why),
      inp' = { ...mk("remove"), n: n, id: id, ex: ex, g: g }
    }
  }

  pure def refreshWhy(c: N, id: int, ex: int, g: bool): str =
    if (guard(c, ex, g) != "ok") guard(c, ex, g)
    else if ((id == 1 or id == 2) and not(reg(c, id).on)) "missing"
    else "ok"

  pure def observe(r: R, st: int): R = if (r.on) { ...r, obs: st } else r
  pure def refreshed(c: N, id: int, st: int): N = {
    ...c,
    a: if (id == 0 or id == 1) observe(c.a, st) else c.a,
    b: if (id == 0 or id == 2) observe(c.b, st) else c.b,
    bobs: if (id == 0 or id == 3) st else c.bobs
  }

  action refreshEntry(n: int, id: int, st: int, ex: int, g: bool): bool = {
    val c = ns(n)
    val why = refreshWhy(c, id, ex, g)
    all {
      s' = place(s, n, if (why == "ok") bumped(refreshed(c, id, st)) else c, why),
      inp' = { ...mk("refresh"), n: n, id: id, st: st, ex: ex, g: g }
    }
  }

  action readEntry(n: int, id: int, g: bool): bool = {
    val c = ns(n)
    val why = if (not(g)) "forbidden" else if (id != 3 and not(reg(c, id).on)) "missing" else "ok"
    all {
      s' = place(s, n, c, why),
      inp' = { ...mk("read"), n: n, id: id, g: g }
    }
  }

  action reopenStore: bool = all {
    s' = { ...s, reason: "ok" },
    inp' = mk("reopen")
  }

  // Move one head to the largest stored revision.
  action exhaustHead(n: int): bool = all {
    s' = place(s, n, { ...ns(n), rev: 100 }, "ok"),
    inp' = { ...mk("exhaust"), n: n }
  }

  action step: bool = {
    nondet n = Set(1, 2).oneOf()
    nondet id = Set(1, 2, 3).oneOf()
    nondet sel = Set(0, 1, 2, 3).oneOf()
    nondet driver = Set(1, 2).oneOf()
    nondet keep = Set(0, 1, 2).oneOf()
    nondet ms = Set([], [1], [2, 1], [1, 1, 2], [9, 1]).oneOf()
    nondet hasm = Set(true, false).oneOf()
    nondet st = Set(1, 2, 3, 4).oneOf()
    nondet g = Set(true, true, false).oneOf()
    nondet off = Set(0, 0, 0, 1).oneOf()
    val ex = ns(n).rev + off
    any {
      addEntry(n, id, driver, ms, hasm, ex, g),
      addEntry(n, id, driver, ms, hasm, ex, g),
      changeEntry(n, id, keep, ms, hasm, ex, g),
      removeEntry(n, id, ex, g),
      refreshEntry(n, sel, st, ex, g),
      readEntry(n, id, g),
      reopenStore
    }
  }

  val boundedHead: bool = s.x.rev <= 100 and s.y.rev <= 100
  val viewsUnique: bool =
    Set(s.x.va, s.x.vb, s.y.va, s.y.vb).forall(v => v.indices().forall(i => v.indices().forall(j => i == j or v[i] / 10 != v[j] / 10)))
  val inv: bool = boundedHead and viewsUnique

  run ordered_run = init
    .then(addEntry(1, 2, 1, [2, 1, 1], true, 0, true))
    .then(addEntry(1, 1, 1, [9, 1], true, 1, true))
    .then(addEntry(2, 1, 1, [2], true, 0, true))
    .then(readEntry(1, 1, true))
    .then(reopenStore)

  run update_run = init
    .then(addEntry(1, 1, 1, [1, 1], true, 0, true))
    .then(changeEntry(1, 1, 0, [1, 2, 2], true, 1, true))
    .then(refreshEntry(1, 1, 2, 2, true))
    .then(changeEntry(1, 1, 0, [], false, 3, true))
    .then(changeEntry(1, 1, 2, [], false, 4, true))

  run denial_run = init
    .then(addEntry(1, 1, 1, [1], true, 0, true))
    .then(addEntry(1, 1, 2, [], false, 1, true))
    .then(addEntry(1, 3, 1, [], false, 1, true))
    .then(addEntry(1, 2, 1, [], false, 0, true))
    .then(removeEntry(1, 1, 1, false))
    .then(removeEntry(1, 3, 1, true))
    .then(removeEntry(1, 2, 1, true))
    .then(changeEntry(1, 2, 0, [], false, 1, true))
    .then(readEntry(1, 2, true))
    .then(readEntry(1, 1, false))

  run refresh_run = init
    .then(addEntry(1, 1, 1, [], false, 0, true))
    .then(refreshEntry(1, 1, 1, 1, true))
    .then(refreshEntry(1, 0, 2, 2, true))
    .then(refreshEntry(1, 2, 3, 3, true))
    .then(refreshEntry(1, 3, 4, 3, true))
    .then(changeEntry(1, 1, 0, [2], true, 4, true))

  run remove_run = init
    .then(addEntry(1, 1, 1, [9, 1], true, 0, true))
    .then(addEntry(1, 2, 1, [9, 2], true, 1, true))
    .then(refreshEntry(1, 0, 2, 2, true))
    .then(removeEntry(1, 1, 3, true))
    .then(addEntry(1, 1, 1, [], false, 4, true))
    .then(reopenStore)

  run exhaust_run = init
    .then(addEntry(1, 1, 1, [1], true, 0, true))
    .then(exhaustHead(1))
    .then(addEntry(1, 2, 1, [], false, 100, true))
    .then(removeEntry(1, 1, 100, true))
    .then(readEntry(1, 1, true))

  run private_run = init
    .then(addEntry(1, 1, 1, [1], true, 0, true))
    .then(readEntry(2, 1, true))
    .then(removeEntry(2, 1, 0, true))
    .then(addEntry(2, 1, 2, [2], true, 0, true))
    .then(removeEntry(1, 1, 1, true))
}
