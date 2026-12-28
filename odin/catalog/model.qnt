module catalog {
  type Row = { seq: int, live: bool, content: int, history: List[int] }
  type Input = { op: str, id: int, writer: int, authority: int, base: int, value: int, request: int, lost: bool }
  type Receipt = { writer: int, request: int, id: int, base: int, value: int, op: str }
  var rows: int -> Row
  var pins: int -> int
  var selected: int -> int
  var receipts: Set[Receipt]
  var counter: int
  var input: Input
  var accepted: bool
  var reply: bool

  pure val emptyRow: Row = { seq: 0, live: false, content: 0, history: [] }
  action init = all {
    rows' = 0.to(1).mapBy(_ => emptyRow), pins' = 0.to(1).mapBy(_ => 0),
    selected' = 0.to(1).mapBy(_ => 0), receipts' = Set(), counter' = 0,
    input' = { op: "init", id: 0, writer: 0, authority: 1, base: 0, value: 0, request: 0, lost: false },
    accepted' = false, reply' = false
  }
  action apply(i: Input): bool = {
    val row = rows.get(i.id)
    val matches = receipts.filter(r => r.writer == i.writer and r.request == i.request)
    val receipt = { writer: i.writer, request: i.request, id: i.id, base: i.base, value: i.value, op: i.op }
    val replay = i.authority == 1 and matches.contains(receipt)
    val fresh = matches.size() == 0
    val valid = i.authority == 1 and counter < 3 and row.seq < 3 and (
      (i.op == "create" and row.seq == 0) or
      (i.op == "update" and row.live and i.base == row.seq) or
      (i.op == "delete" and row.live and i.base == row.seq and pins.get(0) != i.id + 1 and pins.get(1) != i.id + 1) or
      (i.op == "restore" and row.seq > 0 and i.base == row.seq and row.history.indices().exists(j => row.history[j] == i.value)))
    val commit = fresh and valid
    val nextRow = { seq: row.seq + 1, live: i.op != "delete", content: if (i.op == "delete") row.content else i.value,
      history: if (i.op == "delete") row.history else row.history.append(i.value) }
    all {
      rows' = if (commit) rows.set(i.id, nextRow) else rows,
      receipts' = if (commit) receipts.union(Set(receipt)) else receipts,
      counter' = if (commit) counter + 1 else counter,
      pins' = pins, selected' = selected, input' = i,
      accepted' = (commit or replay), reply' = ((commit or replay) and not(i.lost))
    }
  }
  action pin(i: Input): bool = {
    val ok = i.authority == 1 and rows.get(i.id).live and i.base == rows.get(i.id).seq and pins.get(i.writer) == 0
    all { rows' = rows, receipts' = receipts, counter' = counter,
      pins' = if (ok) pins.set(i.writer, i.id + 1) else pins,
      selected' = if (ok) selected.set(i.writer, rows.get(i.id).content) else selected,
      input' = i, accepted' = ok, reply' = ok }
  }
  action finish(i: Input): bool = all {
    rows' = rows, receipts' = receipts, counter' = counter,
    pins' = pins.set(i.writer, 0), selected' = selected,
    input' = i, accepted' = true, reply' = true
  }
  action step = {
    nondet id = 0.to(1).oneOf()
    nondet writer = 0.to(1).oneOf()
    nondet auth = 1.to(2).oneOf()
    nondet base = 0.to(3).oneOf()
    nondet value = 0.to(2).oneOf()
    nondet request = 0.to(2).oneOf()
    nondet lost = Set(true, false).oneOf()
    nondet op = Set("create", "update", "delete", "restore", "pin", "finish").oneOf()
    val i = { op: op, id: id, writer: writer, authority: auth, base: base, value: value, request: request, lost: lost }
    if (op == "pin") pin(i) else if (op == "finish") finish(i) else apply(i)
  }
  val safe = counter <= 3 and 0.to(1).forall(id =>
    rows.get(id).seq <= 3 and (pins.get(0) == id + 1 or pins.get(1) == id + 1 implies rows.get(id).live))
  run create_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: true })).expect(rows.get(0).seq == 1 and not(reply))
  run delete_fence_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(pin({ op: "pin", id: 0, writer: 0, authority: 1, base: 1, value: 1, request: 0, lost: false })).then(apply({ op: "delete", id: 0, writer: 0, authority: 1, base: 1, value: 1, request: 1, lost: false })).expect(not(accepted) and rows.get(0).live)
  run selection_release_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(pin({ op: "pin", id: 0, writer: 0, authority: 1, base: 1, value: 1, request: 0, lost: false })).then(finish({ op: "finish", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(apply({ op: "delete", id: 0, writer: 0, authority: 1, base: 1, value: 1, request: 1, lost: false })).expect(accepted and not(rows.get(0).live))
  run pinned_immutable_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(pin({ op: "pin", id: 0, writer: 0, authority: 1, base: 1, value: 1, request: 0, lost: false })).then(apply({ op: "update", id: 0, writer: 0, authority: 1, base: 1, value: 2, request: 1, lost: false })).expect(selected.get(0) == 1 and rows.get(0).content == 2)
  run restore_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(apply({ op: "delete", id: 0, writer: 0, authority: 1, base: 1, value: 1, request: 1, lost: false })).then(apply({ op: "restore", id: 0, writer: 0, authority: 1, base: 2, value: 1, request: 2, lost: false })).expect(accepted and rows.get(0).live and rows.get(0).content == 1)
  run restore_retry_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 2, request: 0, lost: false })).then(apply({ op: "create", id: 1, writer: 0, authority: 1, base: 0, value: 1, request: 1, lost: false })).then(apply({ op: "restore", id: 0, writer: 0, authority: 1, base: 1, value: 2, request: 2, lost: true })).then(apply({ op: "restore", id: 0, writer: 0, authority: 1, base: 1, value: 2, request: 2, lost: false })).expect(accepted and reply and counter == 3 and rows.get(0).seq == 2 and rows.get(0).content == 2)
  run retry_same_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: true })).then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).expect(accepted and counter == 1 and reply)
  run retry_changed_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 2, request: 0, lost: false })).expect(not(accepted) and counter == 1)
  run rollback_rejected_change_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(apply({ op: "update", id: 0, writer: 0, authority: 1, base: 0, value: 2, request: 1, lost: false })).expect(not(accepted) and counter == 1 and rows.get(0).seq == 1 and rows.get(0).content == 1 and receipts.size() == 1)
  run stale_authority_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 2, base: 0, value: 1, request: 0, lost: false })).expect(not(accepted) and counter == 0)
  run stale_authority_retry_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: true })).then(apply({ op: "create", id: 0, writer: 0, authority: 2, base: 0, value: 1, request: 0, lost: false })).expect(not(accepted) and not(reply) and counter == 1 and rows.get(0).seq == 1 and rows.get(0).content == 1 and receipts.size() == 1)
  run exhaustion_run = init.then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false })).then(apply({ op: "update", id: 0, writer: 0, authority: 1, base: 1, value: 2, request: 1, lost: false })).then(apply({ op: "update", id: 0, writer: 0, authority: 1, base: 2, value: 0, request: 2, lost: false })).then(apply({ op: "create", id: 1, writer: 1, authority: 1, base: 0, value: 1, request: 0, lost: false })).expect(not(accepted) and counter == 3)
  // Values 1 and 2 represent unequal complete trees sharing a root document.
  // Recovery restores the selected tree even though the current tree parses.
  run same_root_restore_run = init
    .then(apply({ op: "create", id: 0, writer: 0, authority: 1, base: 0, value: 1, request: 0, lost: false }))
    .then(apply({ op: "update", id: 0, writer: 0, authority: 1, base: 1, value: 2, request: 1, lost: false }))
    .then(apply({ op: "restore", id: 0, writer: 0, authority: 1, base: 2, value: 1, request: 2, lost: true }))
    .then(apply({ op: "restore", id: 0, writer: 0, authority: 1, base: 2, value: 1, request: 2, lost: false }))
    .expect(accepted and reply and counter == 3 and rows.get(0).seq == 3 and rows.get(0).content == 1 and rows.get(0).history == [1, 2, 1])
}
