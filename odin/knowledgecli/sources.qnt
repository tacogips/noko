// Independent catalogue model. East and topicless have different IDs with an
// identical title. A receipt can be lost after the whole replacement is visible.
module sources {
  type Binding = { gen: int, state: str, scope: int }
  type Input = { op: str, alias: int, gen: int, scope: int, cut: int }
  type Catalogue = List[Binding]
  type Result = { catalogue: Catalogue, status: str, gen: int, ids: List[int] }
  type Pending = { input: Input, pin: Binding }

  pure def input(op: str, alias: int, gen: int, scope: int, cut: int): Input =
    { op: op, alias: alias, gen: gen, scope: scope, cut: cut }
  pure val absent: Binding = { gen: 0, state: "missing", scope: 0 }
  pure val idle: Pending = { input: input("", 0, 0, 0, 0), pin: absent }
  pure val empty: Catalogue = List(absent, absent)
  pure val seeded: List[int] = List(7, 8)

  var current: Catalogue
  var previous: Catalogue
  var inp: Input
  var observed: Result
  var pending: Pending
  var priorPending: Pending
  var notes: List[int]

  pure def result(cat: Catalogue, status: str, gen: int, ids: List[int]): Result =
    { catalogue: cat, status: status, gen: gen, ids: ids }
  pure def plain(cat: Catalogue, status: str): Result = result(cat, status, 0, List())
  pure def selectSource(row: Binding, gen: int): str =
    if (row.state == "missing") "source-missing"
    else if (row.state == "revoked") "source-revoked"
    else if (row.gen != gen) "source-stale"
    else "ok"
  pure def visible(pin: Binding): List[int] = List(seeded[pin.scope])
  pure def write(cat: Catalogue, a: Input): Result = {
    val row = cat[a.alias]
    val status =
      if (row.state == "revoked") "source-revoked"
      else if (a.op == "create") (if (row.state == "missing") "ok" else "source-exists")
      else selectSource(row, a.gen)
    val replacement = if (a.op == "revoke") { gen: row.gen + 1, state: "revoked", scope: 0 }
      else { gen: row.gen + 1, state: "live", scope: a.scope }
    if (status != "ok") plain(cat, status)
    else if (a.cut == 1) plain(cat, "source-io")
    else {
      val published = cat.replaceAt(a.alias, replacement)
      if (a.cut != 0) plain(published, "source-indeterminate")
      else result(published, "ok", replacement.gen, List())
    }
  }
  pure def runRead(cat: Catalogue, a: Input): Result = {
    val row = cat[a.alias]
    val status = selectSource(row, a.gen)
    if (status != "ok") plain(cat, status)
    else if (a.op == "test") result(cat, "ok", row.gen, List())
    else result(cat, "ok", 0, visible(row))
  }
  pure def apply(cat: Catalogue, a: Input, p: Pending): Result =
    if (a.op == "begin") plain(cat, "pending")
    else if (a.op == "finish") {
      val now = cat[p.input.alias]
      val status = selectSource(now, p.input.gen)
      if (status != "ok") plain(cat, status)
      else if (now != p.pin) plain(cat, "source-stale")
      else result(cat, "ok", 0, visible(p.pin))
    }
    else if (a.op == "reopen") plain(cat, "ok")
    else if (a.op == "list" or a.op == "find" or a.op == "test") runRead(cat, a)
    else write(cat, a)

  action init = all {
    current' = empty, previous' = empty, inp' = input("init", 0, 0, 0, 0),
    observed' = plain(empty, "ok"), pending' = idle, priorPending' = idle, notes' = seeded
  }
  action act(a: Input): bool = {
    val d = apply(current, a, pending)
    all {
      a.op == "begin" implies (pending == idle and selectSource(current[a.alias], a.gen) == "ok"),
      a.op == "finish" implies pending != idle,
      current' = d.catalogue, previous' = current, inp' = a, observed' = d, notes' = notes,
      priorPending' = pending,
      pending' = if (a.op == "begin") { input: a, pin: current[a.alias] }
        else if (a.op == "finish") idle else pending
    }
  }

  // Random walks cover catalogue commands and cut points. Split reads have
  // explicit witnesses so every begin is replayed through a matching finish.
  action step = {
    nondet i = 0.to(1).oneOf()
    nondet scope = 0.to(1).oneOf()
    nondet cmd = 0.to(9).oneOf()
    nondet noise = 0.to(15).oneOf()
    val op = if (cmd < 2) "create" else if (cmd < 4) "rotate" else if (cmd == 4) "revoke"
      else if (cmd < 7) "list" else if (cmd == 7) "find" else if (cmd == 8) "test" else "reopen"
    val gen = if (op == "create") 0
      else if (noise == 0) current[i].gen + 1 else if (current[i].gen == 0) 1 else current[i].gen
    val cut = if (cmd < 5 and noise >= 12) noise - 11 else 0
    act(input(op, i, gen, scope, cut))
  }

  val safe = and {
    notes == seeded,
    observed.catalogue == current,
    0.to(1).forall(i => and {
      current[i].gen >= previous[i].gen,
      current[i].gen <= previous[i].gen + 1,
      previous[i].state == "revoked" implies current[i] == previous[i],
      i != inp.alias implies current[i] == previous[i],
      current[i].state == "missing" implies current[i].gen == 0,
      current[i].state == "revoked" implies (current[i].gen >= 2 and current[i].scope == 0)
    }),
    current != previous implies and {
      inp.op == "create" or inp.op == "rotate" or inp.op == "revoke",
      current[inp.alias].gen == inp.gen + 1,
      current[inp.alias].state == (if (inp.op == "revoke") "revoked" else "live"),
      current[inp.alias].scope == (if (inp.op == "revoke") 0 else inp.scope),
      inp.cut != 1
    },
    (observed.status != "ok" and observed.status != "source-indeterminate") implies current == previous,
    observed.status != "ok" implies observed.ids == List(),
    inp.op == "finish" and observed.status == "ok" implies and {
      priorPending.pin == current[priorPending.input.alias],
      observed.ids == visible(priorPending.pin)
    }
  }

  action alpha = init.then(act(input("create", 0, 0, 0, 0)))
  action both = alpha.then(act(input("create", 1, 0, 1, 0)))
  run topicless_source_run = alpha.then(act(input("find", 0, 1, 0, 0)))
    .expect(safe and observed.ids == List(7))
  run east_source_run = init.then(act(input("create", 1, 0, 1, 0)))
    .then(act(input("list", 1, 1, 0, 0))).expect(safe and observed.ids == List(8))
  run stale_rotation_source_run = alpha.then(act(input("rotate", 0, 1, 1, 0)))
    .then(act(input("list", 0, 1, 0, 0))).expect(safe and observed.status == "source-stale")
    .then(act(input("rotate", 0, 1, 0, 0))).expect(safe and observed.status == "source-stale")
  run revoke_read_source_run = both.then(act(input("begin", 0, 1, 0, 0)))
    .then(act(input("rotate", 1, 1, 0, 0)))
    .then(act(input("revoke", 0, 1, 0, 0))).expect(safe)
    .then(act(input("finish", 0, 0, 0, 0))).expect(safe and observed.status == "source-revoked")
  run isolated_read_source_run = both.then(act(input("begin", 0, 1, 0, 0)))
    .then(act(input("rotate", 1, 1, 0, 0)))
    .then(act(input("finish", 0, 0, 0, 0))).expect(safe and observed.ids == List(7))
  run lost_reply_source_run = both.then(act(input("rotate", 0, 1, 1, 1)))
    .expect(safe and observed.status == "source-io" and current[0].gen == 1)
    .then(act(input("rotate", 0, 1, 1, 4)))
    .expect(safe and observed.status == "source-indeterminate" and current[0].gen == 2)
    .then(act(input("reopen", 0, 0, 0, 0))).expect(safe and current[0].gen == 2)
    .then(act(input("test", 0, 2, 0, 0))).expect(safe and observed.status == "ok")
}
