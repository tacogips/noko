// Durable cursor and receipt prefix, with the filesystem and both rule
// effects abstracted. Each source has a separate epoch and pending head.
module sources {
  type Entry = {
    epoch: int, cursor: int, pending: bool, first: bool, second: bool,
    receipts: int, launches: int, stopped: bool, readonly: bool, suppressed: int
  }
  type Input = { op: str, source: int, rule: int, epoch: int, readonly: bool }
  var entries: List[Entry]
  var prior: List[Entry]
  var inp: Input

  pure val empty: Entry = {
    epoch: 1, cursor: 0, pending: false, first: false, second: false,
    receipts: 0, launches: 0, stopped: false, readonly: false, suppressed: 0
  }
  pure val initial: Input = { op: "init", source: 0, rule: 0, epoch: 0, readonly: false }

  action init = all {
    entries' = List(empty, empty),
    prior' = List(empty, empty),
    inp' = initial
  }

  action act(op: str, source: int, rule: int, epoch: int, readonly: bool): bool = {
    val row = entries[source]
    val current = row.epoch == epoch and not(row.stopped)
    val missing = if (rule == 0) not(row.first) else not(row.second)
    val updated =
      if (op == "revoke") { ...row, epoch: row.epoch + 1 }
      else if (op == "interrupt") { ...row, stopped: true }
      else if (op == "reopen") { ...row, stopped: false, readonly: readonly }
      else if (op == "offer" and current and row.readonly) { ...row, suppressed: row.suppressed + 1 }
      else if (op == "offer" and current) { ...row, pending: true }
      else if (op == "settle" and current and row.pending and missing and not(row.readonly)) {
        ...row,
        first: row.first or rule == 0, second: row.second or rule == 1,
        receipts: row.receipts + 1, launches: row.launches + 1
      }
      else if (op == "commit" and current and row.pending and row.first and row.second and not(row.readonly)) {
        ...row, cursor: row.cursor + 1, pending: false, first: false, second: false
      }
      else row
    all {
      entries' = entries.replaceAt(source, updated),
      prior' = entries,
      inp' = { op: op, source: source, rule: rule, epoch: epoch, readonly: readonly }
    }
  }

  action step = {
    nondet source = Set(0, 1).oneOf()
    nondet rule = Set(0, 1).oneOf()
    nondet epoch = Set(entries[source].epoch, entries[source].epoch - 1).oneOf()
    nondet readonly = Set(false, true).oneOf()
    nondet op = Set("offer", "hold", "settle", "interrupt", "reopen", "revoke", "commit").oneOf()
    act(op, source, rule, epoch, readonly)
  }

  val safe = and {
    entries[1 - inp.source] == prior[1 - inp.source],
    entries.indices().forall(i => {
      val before = prior[i]
      val after = entries[i]
      and {
        after.launches == after.receipts,
        after.cursor * 2 + (if (after.first) 1 else 0) + (if (after.second) 1 else 0) == after.receipts,
        (after.first or after.second) implies after.pending,
        after.epoch >= 1,
        (before.stopped or before.readonly or inp.epoch != before.epoch) implies and {
          before.launches == after.launches,
          before.receipts == after.receipts,
          before.cursor == after.cursor
        }
      }
    })
  }

  run prefix_run = init
    .then(act("offer", 0, 0, 1, false))
    .then(act("hold", 0, 0, 1, false))
    .then(act("commit", 0, 0, 1, false))
    .then(act("settle", 0, 0, 1, false))
    .then(act("interrupt", 0, 0, 1, false))
    .then(act("settle", 0, 1, 1, false))
    .then(act("reopen", 0, 0, 1, false))
    .then(act("settle", 0, 0, 1, false))
    .then(act("settle", 0, 1, 1, false))
    .then(act("commit", 0, 0, 1, false))
    .expect(entries[0].cursor == 1 and entries[0].launches == 2)

  run isolation_run = init
    .then(act("offer", 1, 0, 1, false))
    .then(act("settle", 1, 0, 1, false))
    .then(act("settle", 1, 1, 1, false))
    .then(act("commit", 1, 0, 1, false))
    .expect(entries[1].cursor == 1 and entries[0].cursor == 0)

  run revoke_run = init
    .then(act("offer", 0, 0, 1, false))
    .then(act("revoke", 0, 0, 1, false))
    .then(act("settle", 0, 0, 1, false))
    .then(act("reopen", 1, 0, 1, true))
    .then(act("offer", 1, 0, 1, true))
    .then(act("settle", 1, 0, 1, true))
    .expect(entries[0].launches == 0 and entries[1].suppressed == 1 and entries[1].launches == 0)
}
