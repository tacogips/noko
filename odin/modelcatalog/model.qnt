module modelcatalog {
  // The legacy model catalog over two private owners. Owner 0 is the anonymous
  // caller without a profile. Each owner holds three registration slots:
  // alpha (id 1), beta (id 2) and gamma (id 3).
  //
  // Drivers in canonical byte order: 1 antigravity, 2 claude-code, 3 codex,
  // 4 openai. Model codes in byte order: 1 "a", 2 the claude-code default,
  // 3 the antigravity default, 5 the codex default, 9 "z". Code 7 names no
  // model. A row holds its driver d, model m, tags t (1 default, 2 custom) and
  // effort count e. An instance view entry is code * 10 + tags.
  //
  // Filters: 0 absent, 1..4 a driver name, 5..7 the slot id 1..3, 8 empty,
  // 9 an absent instance, 10 "cursor". Every step records its inputs in `inp`
  // so a production replay can follow the trace alone.
  type Reg = { on: bool, driver: int, custom: List[int], obs: int, title: int }
  type Row = { d: int, m: int, t: int, e: int }
  type Owner = {
    rev: int, a: Reg, b: Reg, g: Reg,
    va: List[int], vb: List[int], vg: List[int], rows: List[Row]
  }
  type World = { x: Owner, y: Owner, reason: str, sel: List[Row] }
  type Inp = { op: str, n: int, id: int, driver: int, ms: List[int], hasm: bool, ex: int, st: int, f: int, m: int, lab: int, g: bool }
  var s: World
  var inp: Inp

  pure val noreg: Reg = { on: false, driver: 0, custom: [], obs: 0, title: 0 }
  pure val codes: List[int] = [1, 2, 3, 5, 9]

  pure def has(l: List[int], v: int): bool = l.indices().exists(i => l[i] == v)
  pure def uniq(l: List[int]): List[int] = l.foldl([], (acc, v) => if (has(acc, v)) acc else acc.append(v))
  pure def fallback(d: int): int = if (d == 1) 3 else if (d == 2) 2 else if (d == 3) 5 else 0

  pure def declares(r: Reg, d: int, m: int): bool = r.on and r.driver == d and has(r.custom, m)
  pure def declared(c: Owner, d: int, m: int): bool = declares(c.a, d, m) or declares(c.b, d, m) or declares(c.g, d, m)

  // A custom winner contributes no efforts. Only codex defaults carry one.
  pure def rowOf(c: Owner, d: int, m: int): Row = {
    val t = (if (m == fallback(d)) 1 else 0) + (if (declared(c, d, m)) 2 else 0)
    { d: d, m: m, t: t, e: if (d == 3 and t == 1) 1 else 0 }
  }

  pure def rowsOf(c: Owner): List[Row] =
    [1, 2, 3, 4].foldl([], (gathered, d) =>
      codes.select(m => m == fallback(d) or declared(c, d, m)).foldl(gathered, (acc, m) => acc.append(rowOf(c, d, m))))

  // The provider projection of one registration: stable unique defaults then
  // its own declarations.
  pure def viewOf(r: Reg): List[int] =
    if (not(r.on)) []
    else uniq((if (fallback(r.driver) > 0) [fallback(r.driver)] else []).concat(r.custom)).foldl([], (acc, m) =>
      acc.append(m * 10 + (if (m == fallback(r.driver)) 1 else 0) + (if (has(r.custom, m)) 2 else 0)))

  pure def shape(c: Owner): Owner = {
    val viewed = { ...c, va: viewOf(c.a), vb: viewOf(c.b), vg: viewOf(c.g) }
    { ...viewed, rows: rowsOf(viewed) }
  }

  pure val blank: Owner = shape({ rev: 0, a: noreg, b: noreg, g: noreg, va: [], vb: [], vg: [], rows: [] })

  pure def slot(c: Owner, id: int): Reg = if (id == 1) c.a else if (id == 2) c.b else c.g
  pure def store(c: Owner, id: int, r: Reg): Owner =
    if (id == 1) { ...c, a: r } else if (id == 2) { ...c, b: r } else { ...c, g: r }
  pure def bumped(c: Owner): Owner = shape({ ...c, rev: c.rev + 1 })

  pure def mk(o: str): Inp = { op: o, n: 1, id: 0, driver: 0, ms: [], hasm: false, ex: 0, st: 0, f: 0, m: 0, lab: 0, g: true }

  def owner(n: int): Owner = if (n == 1) s.x else if (n == 2) s.y else blank
  pure def place(cur: World, n: int, c: Owner, why: str): World =
    if (n == 1) { ...cur, x: c, reason: why, sel: [] } else { ...cur, y: c, reason: why, sel: [] }

  action init: bool = all {
    s' = { x: blank, y: blank, reason: "ok", sel: [] },
    inp' = mk("start")
  }

  pure def addWhy(c: Owner, id: int, ex: int): str =
    if (ex != c.rev) "stale_revision"
    else if (slot(c, id).on) "exists"
    else "ok"

  action addEntry(n: int, id: int, driver: int, ms: List[int], ex: int): bool = {
    val c = owner(n)
    val why = addWhy(c, id, ex)
    val made = { on: true, driver: driver, custom: uniq(ms), obs: 0, title: 0 }
    all {
      s' = place(s, n, if (why == "ok") bumped(store(c, id, made)) else c, why),
      inp' = { ...mk("add"), n: n, id: id, driver: driver, ms: ms, hasm: true, ex: ex }
    }
  }

  pure def targetWhy(c: Owner, id: int, ex: int): str =
    if (ex != c.rev) "stale_revision"
    else if (not(slot(c, id).on)) "missing"
    else "ok"

  // A changed registration loses its observation.
  pure def updated(old: Reg, driver: int, ms: List[int], hasm: bool): Reg = {
    val d = if (driver == 0) old.driver else driver
    val cust = if (hasm) uniq(ms) else old.custom
    val same = d == old.driver and cust == old.custom
    { on: true, driver: d, custom: cust, obs: if (same) old.obs else 0, title: old.title }
  }

  // The typed save of the loopback host. Driver 0, title 0 and absent models
  // are omitted and preserve prior data. Title 3 is blank and invalid.
  pure def typedWhy(c: Owner, id: int, driver: int, lab: int, ex: int, g: bool): str =
    if (not(g)) "forbidden"
    else if (ex != c.rev) "stale_revision"
    else if (not(slot(c, id).on)) "missing"
    else if (driver != 0 and driver != slot(c, id).driver) "mismatch"
    else if (lab == 3) "bad_value"
    else "ok"

  pure def overlaid(old: Reg, ms: List[int], hasm: bool, lab: int): Reg = {
    val cust = if (hasm) uniq(ms) else old.custom
    val shownTitle = if (lab == 0) old.title else lab
    val same = cust == old.custom and shownTitle == old.title
    { on: true, driver: old.driver, custom: cust, obs: if (same) old.obs else 0, title: shownTitle }
  }

  action typedEntry(n: int, id: int, driver: int, ms: List[int], hasm: bool, lab: int, ex: int, g: bool): bool = {
    val c = owner(n)
    val why = typedWhy(c, id, driver, lab, ex, g)
    all {
      s' = place(s, n, if (why == "ok") bumped(store(c, id, overlaid(slot(c, id), ms, hasm, lab))) else c, why),
      inp' = { ...mk("save"), n: n, id: id, driver: driver, ms: ms, hasm: hasm, lab: lab, ex: ex, g: g }
    }
  }

  action changeEntry(n: int, id: int, driver: int, ms: List[int], hasm: bool, ex: int): bool = {
    val c = owner(n)
    val why = targetWhy(c, id, ex)
    all {
      s' = place(s, n, if (why == "ok") bumped(store(c, id, updated(slot(c, id), driver, ms, hasm))) else c, why),
      inp' = { ...mk("update"), n: n, id: id, driver: driver, ms: ms, hasm: hasm, ex: ex }
    }
  }

  action removeEntry(n: int, id: int, ex: int): bool = {
    val c = owner(n)
    val why = targetWhy(c, id, ex)
    all {
      s' = place(s, n, if (why == "ok") bumped(store(c, id, noreg)) else c, why),
      inp' = { ...mk("remove"), n: n, id: id, ex: ex }
    }
  }

  pure def observe(r: Reg, st: int): Reg = if (r.on) { ...r, obs: st } else r

  action refreshEntry(n: int, id: int, st: int, ex: int): bool = {
    val c = owner(n)
    val why = if (ex != c.rev) "stale_revision" else if (id != 0 and not(slot(c, id).on)) "missing" else "ok"
    val seen = {
      ...c,
      a: if (id == 0 or id == 1) observe(c.a, st) else c.a,
      b: if (id == 0 or id == 2) observe(c.b, st) else c.b,
      g: if (id == 0 or id == 3) observe(c.g, st) else c.g
    }
    all {
      s' = place(s, n, if (why == "ok") bumped(seen) else c, why),
      inp' = { ...mk("refresh"), n: n, id: id, st: st, ex: ex }
    }
  }

  pure def filterWhy(c: Owner, f: int): str =
    if (f == 8) "provider_instance_invalid"
    else if (f >= 9) "provider_unknown"
    else if (f >= 5 and not(slot(c, f - 4).on)) "provider_unknown"
    else "ok"

  // The driver selected by a filter, 0 for every driver.
  pure def chosen(c: Owner, f: int): int = if (f >= 5 and f <= 7) slot(c, f - 4).driver else f

  action listRead(n: int, f: int): bool = {
    val c = owner(n)
    val why = filterWhy(c, f)
    val d = if (why == "ok") chosen(c, f) else 0
    val picked = if (why != "ok") [] else c.rows.select(r => d == 0 or r.d == d)
    all {
      s' = { ...s, reason: why, sel: picked },
      inp' = { ...mk("list"), n: n, f: f }
    }
  }

  action showRead(n: int, m: int): bool = {
    val found = owner(n).rows.select(r => r.m == m)
    all {
      s' = { ...s, reason: if (found.length() == 0) "model_unknown" else "ok",
             sel: if (found.length() == 0) [] else [found[0]] },
      inp' = { ...mk("show"), n: n, m: m }
    }
  }

  action reopenStore: bool = all {
    s' = { ...s, reason: "ok", sel: [] },
    inp' = mk("reopen")
  }

  action step: bool = {
    nondet n = Set(1, 2).oneOf()
    nondet reader = Set(0, 1, 2).oneOf()
    nondet id = Set(1, 2, 3).oneOf()
    nondet sel = Set(0, 1, 2, 3).oneOf()
    nondet driver = Set(1, 3, 4).oneOf()
    nondet keep = Set(0, 1, 3, 4).oneOf()
    nondet ms = Set([], [1], [9, 1], [1, 1, 9], [5, 1]).oneOf()
    nondet hasm = Set(true, false).oneOf()
    nondet st = Set(1, 2, 3, 4).oneOf()
    nondet f = Set(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10).oneOf()
    nondet m = Set(1, 2, 3, 5, 7, 9).oneOf()
    nondet off = Set(0, 0, 0, 1).oneOf()
    nondet lab = Set(0, 1, 2, 3).oneOf()
    nondet g = Set(true, true, false).oneOf()
    val ex = owner(n).rev + off
    any {
      addEntry(n, id, driver, ms, ex),
      addEntry(n, id, driver, ms, ex),
      typedEntry(n, id, keep, ms, hasm, lab, ex, g),
      changeEntry(n, id, keep, ms, hasm, ex),
      removeEntry(n, id, ex),
      refreshEntry(n, sel, st, ex),
      listRead(reader, f),
      listRead(reader, f),
      showRead(reader, m),
      reopenStore
    }
  }

  pure def sortedRows(l: List[Row]): bool =
    l.indices().forall(i => l.indices().forall(j => i >= j or l[i].d < l[j].d or (l[i].d == l[j].d and l[i].m < l[j].m)))
  val ordered: bool = sortedRows(s.x.rows) and sortedRows(s.y.rows) and sortedRows(s.sel)
  val trustedEffort: bool = Set(s.x.rows, s.y.rows).forall(l => l.indices().forall(i => l[i].e == 0 or (l[i].d == 3 and l[i].t == 1)))
  val inv: bool = ordered and trustedEffort

  // A custom declaration of the codex default wins the row and drops efforts.
  run precedence_run = init
    .then(listRead(0, 0))
    .then(addEntry(1, 1, 3, [5, 1], 0))
    .then(listRead(1, 0))
    .expect(s.sel.indices().exists(i => s.sel[i] == { d: 3, m: 5, t: 3, e: 0 }))

  run show_run = init
    .then(addEntry(1, 1, 1, [1], 0))
    .then(addEntry(1, 2, 3, [9, 1], 1))
    .then(showRead(1, 1))
    .expect(s.sel == [{ d: 1, m: 1, t: 2, e: 0 }])
    .then(showRead(1, 5))
    .expect(s.sel == [{ d: 3, m: 5, t: 1, e: 1 }])
    .then(showRead(1, 7))
    .expect(s.reason == "model_unknown")

  run filter_run = init
    .then(addEntry(1, 1, 1, [1], 0))
    .then(addEntry(1, 2, 3, [9], 1))
    .then(addEntry(1, 3, 3, [1], 2))
    .then(listRead(1, 6))
    .expect(s.sel.length() == 3)
    .then(listRead(1, 3))
    .then(listRead(1, 2))
    .then(listRead(1, 4))
    .expect(s.reason == "ok" and s.sel == [])
    .then(listRead(1, 8))
    .expect(s.reason == "provider_instance_invalid")
    .then(listRead(1, 9))
    .then(listRead(1, 10))
    .expect(s.reason == "provider_unknown")

  run private_run = init
    .then(addEntry(1, 1, 3, [9], 0))
    .then(listRead(2, 5))
    .expect(s.reason == "provider_unknown")
    .then(listRead(0, 5))
    .then(addEntry(2, 1, 4, [1], 0))
    .then(listRead(2, 0))
    .then(listRead(1, 0))

  run stale_run = init
    .then(addEntry(1, 1, 3, [1], 0))
    .then(addEntry(1, 2, 3, [9], 0))
    .expect(s.reason == "stale_revision")
    .then(addEntry(1, 1, 1, [], 1))
    .then(changeEntry(1, 2, 0, [], false, 1))
    .then(removeEntry(1, 1, 0))
    .then(removeEntry(1, 3, 1))
    .then(refreshEntry(1, 2, 2, 1))
    .then(listRead(1, 0))

  run typed_run = init
    .then(addEntry(1, 1, 3, [1], 0))
    .then(typedEntry(1, 1, 0, [], false, 1, 1, true))
    .then(refreshEntry(1, 1, 2, 2))
    .then(typedEntry(1, 1, 0, [], false, 0, 3, true))
    .expect(s.x.a.obs == 2 and s.x.a.title == 1)
    .then(typedEntry(1, 1, 3, [9], true, 0, 4, true))
    .expect(s.x.a.custom == [9] and s.x.a.title == 1 and s.x.a.obs == 0)
    .then(typedEntry(1, 1, 4, [], false, 2, 5, true))
    .expect(s.reason == "mismatch")
    .then(typedEntry(1, 1, 0, [], false, 3, 5, true))
    .expect(s.reason == "bad_value")
    .then(typedEntry(1, 1, 0, [], false, 2, 4, true))
    .expect(s.reason == "stale_revision")
    .then(typedEntry(1, 1, 0, [], false, 2, 5, false))
    .expect(s.reason == "forbidden")
    .then(typedEntry(1, 2, 0, [], false, 2, 5, true))
    .expect(s.reason == "missing")
    .then(addEntry(1, 1, 1, [], 5))
    .expect(s.reason == "exists")
    .then(reopenStore)
    .then(typedEntry(1, 1, 0, [], true, 0, 5, true))
    .expect(s.x.a.custom == [] and s.x.a.title == 1 and s.x.rev == 6)

  run lifecycle_run = init
    .then(addEntry(1, 1, 3, [9, 9, 1], 0))
    .then(addEntry(1, 2, 3, [1], 1))
    .then(refreshEntry(1, 0, 2, 2))
    .then(changeEntry(1, 1, 0, [], false, 3))
    .then(changeEntry(1, 1, 4, [5], true, 4))
    .then(removeEntry(1, 1, 5))
    .then(showRead(1, 9))
    .then(addEntry(1, 1, 3, [], 6))
    .then(reopenStore)
    .then(listRead(1, 5))
}
