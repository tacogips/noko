// One serialized owner and one spare slot. The scheduler's ticket and
// ambiguity rules are modeled separately in odin/runhost/state_step.qnt.
module transactions {
  type Receipt = { args: int, result: int }
  type State = {
    revision: int, ticket: int, receipt: Receipt, slot: int, values: int -> int,
    archive: int -> Receipt, committed: int -> Receipt, published: int,
    pending: int, arg: int, expected: int, phase: int, op: str
  }

  pure val tickets = Set(1, 2, 3)
  pure val empty = {args: 0, result: 0}
  pure val blank = {
    revision: 0, ticket: 0, receipt: empty, slot: 0, values: Map(0 -> 0, 1 -> 0),
    archive: Map(1 -> empty, 2 -> empty, 3 -> empty),
    committed: Map(1 -> empty, 2 -> empty, 3 -> empty), published: 0,
    pending: 0, arg: 0, expected: 0, phase: 0, op: "init"
  }
  var tx: State

  pure def lookup(s, ticket) = if (s.ticket == ticket) s.receipt else s.archive.get(ticket)

  action init = tx' = blank
  action begin(ticket, arg, expected) = all {
    tx.phase == 0,
    tx' = { ...tx, pending: ticket, arg: arg, expected: expected, phase: 1, op: "begin" }
  }
  action refuseOrReplay = all {
    tx.phase == 1,
    lookup(tx, tx.pending) != empty or tx.expected != tx.revision,
    tx' = { ...tx, phase: 0, op: "answer existing or stale" }
  }
  action archive = all {
    tx.phase == 1, lookup(tx, tx.pending) == empty, tx.expected == tx.revision,
    val saved = if (tx.ticket == 0) tx.archive else tx.archive.set(tx.ticket, tx.receipt)
    tx' = { ...tx, archive: saved, phase: 2, op: "archive" }
  }
  action stage = all {
    tx.phase == 2,
    tx' = { ...tx, values: tx.values.set(1 - tx.slot, tx.arg), phase: 3, op: "stage" }
  }
  action publish = all {
    tx.phase == 3,
    val receipt = { args: tx.arg, result: tx.revision + 1 }
    tx' = { ...tx, ticket: tx.pending, revision: tx.revision + 1, receipt: receipt,
      slot: 1 - tx.slot, published: tx.arg,
      committed: tx.committed.set(tx.pending, receipt), phase: 0, op: "publish" }
  }
  action cut = all {
    tx.phase != 0,
    tx' = { ...tx, phase: 0, op: "cut" }
  }
  action step = any {
    {
      nondet delivery = oneOf(tickets)
      nondet argument = oneOf(Set(1, 2))
      nondet expected = oneOf(Set(tx.revision, tx.revision + 1))
      begin(delivery, argument, expected)
    },
    refuseOrReplay, archive, stage, publish, cut
  }

  val reachableUnchanged = tx.values.get(tx.slot) == tx.published
  val receiptsSurvive = tickets.forall(ticket => lookup(tx, ticket) == tx.committed.get(ticket))
  val onePublication = tickets.filter(ticket => tx.committed.get(ticket) != empty).size() == tx.revision
  val safe = reachableUnchanged and receiptsSurvive and onePublication

  run staged_cut_run = init
    .then(begin(1, 1, 0)).then(archive).then(stage).expect(safe and tx.revision == 0)
    .then(cut).expect(safe and tx.revision == 0)
    .then(begin(1, 1, 0)).then(archive).then(stage).then(publish).expect(safe and tx.revision == 1)

  run archived_retry_run = init
    .then(begin(1, 1, 0)).then(archive).then(stage).then(publish).expect(safe)
    .then(begin(2, 2, 1)).then(archive).then(stage).then(publish).expect(safe)
    .then(begin(1, 1, 0)).then(refuseOrReplay)
    .expect(safe and lookup(tx, 1) == {args: 1, result: 1} and tx.revision == 2)
}
