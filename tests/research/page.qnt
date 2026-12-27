// Fixed ordered key space with equal timestamps, shared keys across owners,
// and separate roots. Revisions and presence are mutable.
module research_page {
  type Row = { root: int, owner: int, key: int, time: int, rev: int, closed: bool, present: bool }
  type Input = { root: int, owner: int, limit: int, slot: int, loss: bool }
  type Cursor = { root: int, owner: int, limit: int, stamp: int, key: int }

  pure val initial = [
    { root: 1, owner: 2, key: 1, time: 10, rev: 0, closed: false, present: true },
    { root: 1, owner: 1, key: 2, time: 10, rev: 0, closed: false, present: true },
    { root: 1, owner: 2, key: 2, time: 10, rev: 0, closed: false, present: true },
    { root: 1, owner: 1, key: 3, time: 10, rev: 0, closed: false, present: true },
    { root: 1, owner: 1, key: 4, time: 10, rev: 0, closed: false, present: false },
    { root: 2, owner: 1, key: 2, time: 10, rev: 0, closed: false, present: true },
  ]
  pure val defaultInput = { root: 1, owner: 1, limit: 1, slot: 0, loss: false }
  pure val empty = { root: 0, owner: 0, limit: 0, stamp: 0, key: 0 }

  var op: str
  var in_: Input
  var rows: List[Row]
  var stamps: List[int]
  var saved: Cursor
  var page: List[Row]
  var result: str
  var nextKey: int

  action init = all {
    op' = "init", in_' = defaultInput, rows' = initial, stamps' = [0, 0],
    saved' = empty, page' = [], result' = "", nextKey' = 0,
  }

  action change(name: str, slot: int): bool =
    val row = rows[slot]
    val updated = { ...row, present: true, rev: row.rev + 1, closed: row.closed or name == "close" }
    all {
      op' = name, in_' = { ...defaultInput, slot: slot },
      rows' = rows.replaceAt(slot, updated),
      stamps' = stamps.replaceAt(row.root - 1, stamps[row.root - 1] + 1),
      saved' = saved, page' = [], nextKey' = 0, result' = "",
    }

  action reopen = all {
    op' = "reopen", in_' = defaultInput, rows' = rows, stamps' = stamps,
    saved' = saved, page' = [], nextKey' = 0, result' = "",
  }

  pure def eligible(durable: List[Row], input: Input, anchor: int): List[Row] =
    durable.foldl([], (acc, row) =>
      if (row.present and row.root == input.root and row.owner == input.owner and row.key > anchor)
        acc.append(row)
      else acc)

  action read(name: str, input: Input): bool =
    val anchor = if (name == "next") saved.key else 0
    val stamp = stamps[input.root - 1]
    val matching = saved.key != 0 and saved.root == input.root and saved.owner == input.owner
      and saved.limit == input.limit and saved.stamp == stamp
      and rows.indices().exists(i => val row = rows[i]; row.root == input.root and row.owner == input.owner and
        row.key == anchor and row.present)
    val candidates = eligible(rows, input, anchor)
    val count = if (candidates.length() < input.limit) candidates.length() else input.limit
    val visible = candidates.slice(0, count)
    val state = if (name == "bad") "malformed"
      else if (name == "next" and not(matching)) "stale"
      else if (input.loss) "lost"
      else "ok"
    val continuation = if (state == "ok" and candidates.length() > count) visible[count - 1].key else 0
    all {
      op' = name, in_' = input, rows' = rows, stamps' = stamps,
      page' = if (state == "ok") visible else [],
      result' = state, nextKey' = continuation,
      saved' = if (continuation == 0) saved else
        { root: input.root, owner: input.owner, limit: input.limit, stamp: stamp, key: continuation },
    }

  action step = any {
    reopen,
    change("insert", 4),
    change("revise", 3),
    change("close", 5),
    read("first", defaultInput),
    read("first", { ...defaultInput, owner: 2, limit: 2 }),
    read("first", { ...defaultInput, root: 2 }),
    read("first", { ...defaultInput, loss: true }),
    read("next", defaultInput),
    read("next", { ...defaultInput, root: 2 }),
    read("next", { ...defaultInput, owner: 2 }),
    read("next", { ...defaultInput, loss: true }),
    read("bad", defaultInput),
  }

  val safe = all {
    page.length() <= in_.limit,
    page.indices().forall(i => val row = page[i]; row.owner == in_.owner and row.root == in_.root and row.present),
    result == "ok" or (page == [] and nextKey == 0),
    nextKey == 0 or (page.length() == in_.limit and nextKey == page[page.length() - 1].key),
  }

  run ownerPageRun = init.then(read("first", defaultInput)).expect(safe)
  run exclusivePageRun = init.then(read("first", defaultInput)).then(reopen)
    .then(read("next", defaultInput)).expect(safe and nextKey == 0)
  run stalePageRun = init.then(read("first", defaultInput)).then(change("revise", 3))
    .then(read("next", defaultInput)).expect(result == "stale" and safe)
  run lostPageRun = init.then(read("first", { ...defaultInput, loss: true }))
    .expect(result == "lost" and safe).then(read("first", defaultInput)).expect(result == "ok" and safe)
}
