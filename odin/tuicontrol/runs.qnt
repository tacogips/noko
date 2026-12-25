// Finite model of odin/tuicontrol/runs.odin: which run is selected, what is read
// next and what a timed poll marks, while scans, keys, polls and reads
// interleave. Run numbers are 1 to 4 and rows are a strictly descending list.
// Each step records its input, so replay can drive production with inputs alone.
module runs {
  type Row = { n: int, cls: str, stale: bool }

  type State = {
    rows: List[Row], selected: int, open: int, pollAt: int,
    // Ghost: numbers a refresh or an open asked for since their last read.
    asked: Set[int],
    // Results of the last operation: -1 and false when it has none.
    answer: int, flag: bool,
  }

  type Input = { op: str, fresh: List[int], index: int, first: int, last: int, at: int, cls: str }

  pure val POLL = 2000
  pure val AHEAD = 1024

  pure def wants(r: Row): bool = r.cls == "unread" or r.stale

  pure def clampIt(v: int, low: int, high: int): int =
    if (v < low) low else if (v > high) high else v

  // The row of the selected number, else the next older one, else the last.
  pure def indexOf(rows: List[Row], selected: int): int =
    if (rows.length() == 0) -1
    else if (selected == 0) 0
    else {
      val above = rows.select(r => r.n > selected).length()
      if (above < rows.length() - 1) above else rows.length() - 1
    }

  pure def pickAt(s: State, i: int): State =
    if (s.open != 0) s
    else { ...s, selected: if (s.rows.length() == 0) 0 else s.rows[clampIt(i, 0, s.rows.length() - 1)].n }

  pure def cleared(s: State): State = { ...s, answer: -1, flag: false }

  pure def adopt(s: State, numbers: List[int]): State = {
    val rows = numbers.foldl(List(), (acc, n) => {
      val same = s.rows.select(r => r.n == n)
      acc.append(if (same.length() > 0) same[0] else { n: n, cls: "unread", stale: false })
    })
    val present = rows.foldl(Set(), (acc, r) => acc.union(Set(r.n)))
    val next_state = { ...cleared(s), rows: rows, asked: s.asked.intersect(present) }
    pickAt(next_state, indexOf(rows, s.selected))
  }

  pure def openIt(s: State): State = {
    val i = indexOf(s.rows, s.selected)
    if (s.open != 0 or i < 0) cleared(s)
    else if (s.rows[i].n != s.selected) cleared(s)
    else {
      ...cleared(s), open: s.selected, flag: true,
      rows: s.rows.replaceAt(i, { ...s.rows[i], stale: true }),
      asked: s.asked.union(Set(s.selected)),
    }
  }

  pure def backIt(s: State): State =
    if (s.open == 0) cleared(s) else { ...cleared(s), open: 0, pollAt: 0 }

  pure def refreshIt(s: State): State =
    if (s.open != 0) {
      val i = indexOf(s.rows, s.selected)
      {
        ...cleared(s), rows: s.rows.replaceAt(i, { ...s.rows[i], stale: true }),
        asked: s.asked.union(Set(s.open)),
      }
    } else {
      {
        ...cleared(s), pollAt: 0,
        rows: s.rows.foldl(List(), (acc, r) => acc.append({ ...r, stale: true })),
        asked: s.rows.foldl(s.asked, (acc, r) => acc.union(Set(r.n))),
      }
    }

  pure def pollIt(s: State, first: int, last: int, at: int): State =
    if (at < s.pollAt) cleared(s)
    else {
      val opened = indexOf(s.rows, s.selected)
      val low = if (s.open != 0) opened else clampIt(first, 0, s.rows.length())
      val high = if (s.open != 0) opened + 1 else clampIt(last, 0, s.rows.length())
      val rows = s.rows.foldl(List(), (acc, r) => {
        val i = acc.length()
        acc.append(if (i >= low and i < high and r.cls == "moving") { ...r, stale: true } else r)
      })
      { ...cleared(s), rows: rows, pollAt: at + POLL, flag: s.open == 0 }
    }

  // The index of the next row to read, -1 when there is none.
  pure def firstWanted(rows: List[Row], low: int, high: int): int =
    if (low >= high) -1
    else {
      val found = range(low, high).select(i => wants(rows[i]))
      if (found.length() == 0) -1 else found[0]
    }

  pure def chooseIt(s: State, first: int, last: int): State =
    if (s.open != 0) {
      val i = indexOf(s.rows, s.selected)
      { ...cleared(s), answer: i, flag: wants(s.rows[i]) }
    } else {
      val window = firstWanted(s.rows, clampIt(first, 0, s.rows.length()), clampIt(last, 0, s.rows.length()))
      val newest = firstWanted(s.rows, 0, clampIt(s.rows.length(), 0, AHEAD))
      val found = if (window >= 0) window else newest
      if (found >= 0) { ...cleared(s), answer: found, flag: true }
      else { ...cleared(s), answer: 0, flag: false }
    }

  // The caller reads the row the last choice returned true for.
  pure def readIt(s: State, cls: str): State = {
    val r = s.rows[s.answer]
    {
      ...cleared(s), rows: s.rows.replaceAt(s.answer, { n: r.n, cls: cls, stale: false }),
      asked: s.asked.exclude(Set(r.n)),
    }
  }

  var st: State
  var inp: Input
  // The selection before the last step.
  var was: int

  pure def blank(op: str): Input =
    { op: op, fresh: List(), index: 0, first: 0, last: 0, at: 0, cls: "unread" }

  action init = all {
    st' = { rows: List(), selected: 0, open: 0, pollAt: 0, asked: Set(), answer: -1, flag: false },
    inp' = blank("init"),
    was' = 0,
  }

  action drive(i: Input, after: State): bool = all {
    st' = after,
    inp' = i,
    was' = st.selected,
  }

  action scan(numbers: List[int]): bool = all {
    st.open == 0,
    drive({ ...blank("scan"), fresh: numbers }, adopt(st, numbers)),
  }

  action pick(i: int): bool = drive({ ...blank("pick"), index: i }, pickAt(cleared(st), i))

  action enter = drive(blank("open"), openIt(st))

  action back = drive(blank("back"), backIt(st))

  action refresh = drive(blank("refresh"), refreshIt(st))

  action poll(first: int, last: int, at: int): bool =
    drive({ ...blank("poll"), first: first, last: last, at: at }, pollIt(st, first, last, at))

  action choose(first: int, last: int): bool =
    drive({ ...blank("choose"), first: first, last: last }, chooseIt(st, first, last))

  action read(cls: str): bool = all {
    inp.op == "choose",
    st.flag,
    drive({ ...blank("read"), cls: cls }, readIt(st, cls)),
  }

  action step =
    nondet members = oneOf(Set(1, 2, 3, 4).powerset())
    nondet index = oneOf((-1).to(4))
    nondet first = oneOf(0.to(4))
    nondet last = oneOf(0.to(4))
    nondet at = oneOf(Set(0, 1999, 2000, 3999, 4000, 6000))
    nondet cls = oneOf(Set("moving", "settled"))
    any {
      scan(List(4, 3, 2, 1).select(n => members.contains(n))),
      pick(index),
      enter,
      back,
      refresh,
      poll(first, last, at),
      choose(first, last),
      choose(first, last),
      read(cls),
      read(cls),
    }

  val descending = st.rows.indices().forall(i => i == 0 or st.rows[i - 1].n > st.rows[i].n)

  val listed = and {
    (st.selected == 0) == (st.rows.length() == 0),
    st.rows.length() > 0 implies st.rows.select(r => r.n == st.selected).length() == 1,
  }

  val openSelected = st.open != 0 implies st.open == st.selected

  val kept = (inp.op == "scan" and was != 0 and inp.fresh.select(n => n == was).length() > 0) implies st.selected == was

  val quiet = st.rows.indices().forall(i =>
    (st.rows[i].cls == "settled" and st.rows[i].stale) implies st.asked.contains(st.rows[i].n))

  val onlyOpen = (inp.op == "choose" and st.flag and st.open != 0) implies st.rows[st.answer].n == st.open

  val safe = and { descending, listed, openSelected, kept, quiet, onlyOpen }

  run newRunKeepsSelection_run = init
    .then(scan(List(2, 1))).then(pick(1))
    .expect(st.selected == 1)
    .then(scan(List(3, 2, 1)))
    .expect(st.selected == 1)

  run removedSelectsOlder_run = init
    .then(scan(List(3, 2, 1))).then(pick(1))
    .expect(st.selected == 2)
    .then(scan(List(3, 1)))
    .expect(st.selected == 1)

  run removedOldestSelectsLast_run = init
    .then(scan(List(3, 2, 1))).then(pick(2))
    .expect(st.selected == 1)
    .then(scan(List(3, 2)))
    .expect(st.selected == 2)

  run openReadsOnlyThatRun_run = init
    .then(scan(List(3, 2, 1))).then(pick(1)).then(enter)
    .expect(and { st.open == 2, st.flag })
    .then(choose(0, 3))
    .expect(and { st.flag, st.answer == 1 })
    .then(read("settled"))
    .then(choose(0, 3))
    .expect(not(st.flag))

  run settledIsNotPolled_run = init
    .then(scan(List(2, 1)))
    .then(choose(0, 2)).then(read("settled"))
    .then(choose(0, 2)).then(read("moving"))
    .then(poll(0, 2, 2000))
    .expect(and { not(st.rows[0].stale), st.rows[1].stale })

  run refreshReadsAll_run = init
    .then(scan(List(2, 1)))
    .then(choose(0, 2)).then(read("settled"))
    .then(choose(0, 2)).then(read("settled"))
    .then(refresh)
    .expect(st.rows.indices().forall(i => st.rows[i].stale))
    .then(choose(0, 2))
    .expect(and { st.flag, st.answer == 0 })
    .then(read("settled"))
    .then(choose(0, 2))
    .expect(and { st.flag, st.answer == 1 })
}
