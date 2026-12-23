module model {
  // Plan and commit decisions of one sweep category. Entries are observed,
  // planned, then changed, held busy or pinned before a preview or a commit.
  // `inp` carries each operation and its inputs from init onward so the replay
  // drives the public production decisions of odin/gcsweep from the trace.
  // Ages are whole days. An age of zero is inside the grace window.
  type Entry = { id: int, age: int, bytes: int, identity: int, pinned: bool, busy: bool }
  type S = {
    entries: List[Entry], planned: List[Entry], isPlanned: bool,
    maxAge: int, cap: int, verified: bool,
    selected: List[int], committed: List[int],
    before: int, remaining: int, current: int,
    protected: int, more: bool, owned: int, verdict: str
  }
  type Inp = { op: str, id: int, age: int, bytes: int, maxAge: int, cap: int, verified: bool }

  var s: S
  var inp: Inp

  pure val WORK_LIMIT = 2

  pure def mk(o: str): Inp = { op: o, id: 0, age: 0, bytes: 0, maxAge: 0, cap: 0, verified: false }
  pure val blank: S = {
    entries: [], planned: [], isPlanned: false, maxAge: 0, cap: 0, verified: false,
    selected: [], committed: [], before: 0, remaining: 0, current: 0,
    protected: 0, more: false, owned: 0, verdict: "none"
  }

  pure def holds(items: List[int], x: int): bool = items.foldl(false, (acc, y) => acc or y == x)
  pure def known(items: List[Entry], i: int): bool = items.foldl(false, (acc, e) => acc or e.id == i)
  pure def entryOf(items: List[Entry], i: int): Entry =
    items.foldl({ id: i, age: 0, bytes: 0, identity: 0, pinned: false, busy: false },
      (acc, e) => if (e.id == i) e else acc)

  // Oldest first, then identity.
  pure def earlier(a: Entry, b: Entry): bool = or {
    a.age > b.age,
    and { a.age == b.age, a.id < b.id }
  }

  pure def place(sorted: List[Entry], row: Entry): List[Entry] = {
    val acc = sorted.foldl({ out: [], placed: false }, (st, cur) =>
      if (not(st.placed) and earlier(row, cur)) { out: st.out.append(row).append(cur), placed: true }
      else { out: st.out.append(cur), placed: st.placed })
    if (acc.placed) acc.out else acc.out.append(row)
  }

  pure def ordered(items: List[Entry]): List[Entry] = items.foldl([], (sorted, row) => place(sorted, row))
  pure def totalBytes(items: List[Entry]): int = items.foldl(0, (acc, e) => acc + e.bytes)

  pure def reached(age: int, maxAge: int): bool = maxAge > 0 and age >= maxAge
  pure def over(remaining: int, cap: int): bool = cap > 0 and remaining > cap
  pure def active(maxAge: int, cap: int): bool = maxAge > 0 or cap > 0

  type Acc = { selected: List[int], remaining: int, protected: int, more: bool }

  pure def choose(items: List[Entry], maxAge: int, cap: int): Acc =
    ordered(items).foldl({ selected: [], remaining: totalBytes(items), protected: 0, more: false }, (acc, e) =>
      if (e.pinned or e.age < 1) { ...acc, protected: acc.protected + 1 }
      else if (not(active(maxAge, cap))) acc
      else if (not(reached(e.age, maxAge) or over(acc.remaining, cap))) acc
      else if (acc.selected.length() >= WORK_LIMIT) { ...acc, more: true }
      else { ...acc, selected: acc.selected.append(e.id), remaining: acc.remaining - e.bytes })

  action init: bool = all {
    s' = blank,
    inp' = mk("start")
  }

  action observeEntry(i: int, days: int, byteLen: int): bool = all {
    not(s.isPlanned), not(known(s.entries, i)),
    s' = { ...s, entries: s.entries.append(
      { id: i, age: days, bytes: byteLen, identity: i + 1, pinned: false, busy: false }) },
    inp' = { ...mk("observe"), id: i, age: days, bytes: byteLen }
  }

  action planSweep(maxDays: int, byteCap: int, proven: bool): bool = {
    val chosen = choose(s.entries, maxDays, byteCap)
    all {
      s' = { ...s, planned: s.entries, isPlanned: true, maxAge: maxDays, cap: byteCap, verified: proven,
             selected: chosen.selected, committed: [], before: totalBytes(s.entries),
             remaining: chosen.remaining, current: totalBytes(s.entries),
             protected: chosen.protected, more: chosen.more, verdict: "planned" },
      inp' = { ...mk("plan"), maxAge: maxDays, cap: byteCap, verified: proven }
    }
  }

  // The installed command: count what the rules would select, remove nothing.
  action surveyLogs(maxDays: int, byteCap: int): bool = {
    val unpinned = s.entries.foldl([], (acc, e) => acc.append({ ...e, pinned: false }))
    val picked = ordered(unpinned).foldl({ count: 0, remaining: totalBytes(unpinned) }, (acc, e) =>
      if (e.age >= 1 and active(maxDays, byteCap) and (reached(e.age, maxDays) or over(acc.remaining, byteCap)))
        { count: acc.count + 1, remaining: acc.remaining - e.bytes }
      else acc)
    all {
      not(s.isPlanned),
      s' = { ...s, owned: picked.count, before: totalBytes(s.entries), remaining: totalBytes(s.entries),
             verdict: "surveyed" },
      inp' = { ...mk("survey"), maxAge: maxDays, cap: byteCap }
    }
  }

  pure def updated(items: List[Entry], revised: Entry): List[Entry] =
    items.foldl([], (acc, e) => acc.append(if (e.id == revised.id) revised else e))

  action replaceEntry(i: int): bool = all {
    s.isPlanned, known(s.entries, i),
    s' = { ...s, entries: updated(s.entries, { ...entryOf(s.entries, i), identity: entryOf(s.entries, i).identity + 10 }),
           verdict: "replaced" },
    inp' = { ...mk("replace"), id: i }
  }

  action holdBusy(i: int): bool = all {
    s.isPlanned, known(s.entries, i),
    s' = { ...s, entries: updated(s.entries, { ...entryOf(s.entries, i), busy: true }), verdict: "held" },
    inp' = { ...mk("busy"), id: i }
  }

  action addPin(i: int): bool = all {
    s.isPlanned, known(s.entries, i),
    s' = { ...s, entries: updated(s.entries, { ...entryOf(s.entries, i), pinned: true }), verdict: "pinned" },
    inp' = { ...mk("pin"), id: i }
  }

  pure def decide(st: S, i: int): str = {
    val fresh = entryOf(st.entries, i)
    val seen = entryOf(st.planned, i)
    if (not(st.verified)) "unverified"
    else if (not(holds(st.selected, i))) "notSelected"
    else if (holds(st.committed, i)) "alreadyCommitted"
    else if (fresh.busy) "executionLocked"
    else if (fresh.identity != seen.identity or fresh.pinned != seen.pinned) "changed"
    else if (reached(fresh.age, st.maxAge) or over(st.current, st.cap)) "committed"
    else "changed"
  }

  action previewEntry(i: int): bool = all {
    s.isPlanned, known(s.entries, i),
    s' = { ...s, verdict: "preview" },
    inp' = { ...mk("preview"), id: i }
  }

  // Retry is a second commit of the same identity.
  action commitEntry(i: int): bool = {
    val verdict = decide(s, i)
    all {
      s.isPlanned, known(s.entries, i),
      s' = if (verdict == "committed")
             { ...s, verdict: verdict, committed: s.committed.append(i),
               current: s.current - entryOf(s.entries, i).bytes }
           else { ...s, verdict: verdict },
      inp' = { ...mk("commit"), id: i }
    }
  }

  action step: bool = any {
    nondet i = Set(0, 1, 2).oneOf()
    nondet days = Set(0, 1, 29, 30, 31).oneOf()
    nondet byteLen = Set(0, 3, 5).oneOf()
    observeEntry(i, days, byteLen),
    nondet maxDays = Set(0, 30).oneOf()
    nondet byteCap = Set(0, 4, 100).oneOf()
    nondet proven = Set(true, false).oneOf()
    planSweep(maxDays, byteCap, proven),
    nondet maxDays = Set(0, 30).oneOf()
    nondet byteCap = Set(0, 4, 100).oneOf()
    surveyLogs(maxDays, byteCap),
    nondet i = Set(0, 1, 2).oneOf()
    replaceEntry(i),
    nondet i = Set(0, 1, 2).oneOf()
    holdBusy(i),
    nondet i = Set(0, 1, 2).oneOf()
    addPin(i),
    nondet i = Set(0, 1, 2).oneOf()
    previewEntry(i),
    nondet i = Set(0, 1, 2).oneOf()
    commitEntry(i),
  }

  pure def committedBytes(st: S): int =
    st.committed.foldl(0, (acc, i) => acc + entryOf(st.planned, i).bytes)

  val safe: bool = and {
    s.committed.foldl(true, (acc, i) => acc and holds(s.selected, i)),
    s.committed.length() <= WORK_LIMIT,
    s.committed.length() > 0 implies s.verified,
    s.isPlanned implies s.current == s.before - committedBytes(s),
    s.remaining >= 0,
    s.current >= 0,
  }

  run boundary_run = init.then(observeEntry(0, 30, 5)).then(observeEntry(1, 29, 3))
    .then(planSweep(30, 0, true)).then(commitEntry(0)).then(commitEntry(1))
    .expect(s.committed == [0] and s.verdict == "notSelected")

  run stale_run = init.then(observeEntry(0, 31, 5)).then(planSweep(30, 0, true))
    .then(replaceEntry(0)).then(commitEntry(0))
    .expect(s.verdict == "changed" and s.committed.length() == 0)

  run busy_run = init.then(observeEntry(0, 31, 5)).then(planSweep(30, 0, true))
    .then(holdBusy(0)).then(commitEntry(0))
    .expect(s.verdict == "executionLocked" and s.committed.length() == 0)

  run pinned_run = init.then(observeEntry(0, 31, 5)).then(planSweep(30, 0, true))
    .then(addPin(0)).then(commitEntry(0))
    .expect(s.verdict == "changed" and s.committed.length() == 0)

  run grace_run = init.then(observeEntry(0, 0, 5)).then(observeEntry(1, 1, 3))
    .then(planSweep(0, 4, true))
    .expect(s.selected == [1] and s.protected == 1 and s.remaining == 5)

  run preview_run = init.then(observeEntry(0, 31, 5)).then(planSweep(30, 0, true))
    .then(previewEntry(0))
    .expect(s.verdict == "preview" and s.committed.length() == 0)

  run retry_run = init.then(observeEntry(0, 31, 5)).then(planSweep(30, 0, true))
    .then(commitEntry(0)).then(commitEntry(0))
    .expect(s.verdict == "alreadyCommitted" and s.committed == [0])

  run unverified_run = init.then(observeEntry(0, 31, 5)).then(planSweep(30, 0, false))
    .then(commitEntry(0))
    .expect(s.verdict == "unverified" and s.committed.length() == 0)

  run cap_run = init.then(observeEntry(2, 5, 3)).then(observeEntry(0, 2, 5))
    .then(planSweep(0, 5, true)).then(commitEntry(2)).then(commitEntry(0))
    .expect(s.committed == [2] and s.remaining == 5)

  run limit_run = init.then(observeEntry(0, 31, 1)).then(observeEntry(1, 31, 1))
    .then(observeEntry(2, 31, 1)).then(planSweep(30, 0, true))
    .expect(s.selected == [0, 1] and s.more)

  run survey_run = init.then(observeEntry(0, 31, 5)).then(observeEntry(1, 2, 3))
    .then(surveyLogs(30, 4))
    .expect(s.owned == 1 and s.remaining == 8)
}
