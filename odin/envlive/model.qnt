// Live environment cache of two identities under one fixed target.
// The expected decisions are stated independently of production.
// odin/envlive/replay decodes `inp` and compares every field of `s`.
module envlive {
  type Slot = { known: bool, binding: int, seen: int, seenNames: int, published: int, generation: int }
  type Reply = { reason: str, generation: int, names: int }
  type State = { alpha: Slot, beta: Slot, reply: Reply }
  type Row = { live: bool, binding: int, revision: int, names: int }
  type Input = {
    op: str,
    target: str,
    command: str,
    authority: bool,
    live: bool,
    valid: bool,
    binding: int,
    revision: int,
    names: int,
  }

  var s: State
  var prior: State
  var inp: Input
  var alphaRow: Row
  var betaRow: Row

  pure val ceiling = 3
  pure val emptySlot: Slot = { known: false, binding: 0, seen: 0, seenNames: 0, published: 0, generation: 0 }
  pure val noReply: Reply = { reason: "", generation: 0, names: 0 }
  pure val freshState: State = { alpha: emptySlot, beta: emptySlot, reply: noReply }
  pure val noInput: Input = {
    op: "init", target: "", command: "", authority: false, live: false, valid: false,
    binding: 0, revision: 0, names: 0,
  }

  pure def decide(slot: Slot, input: Input): str =
    if (not(input.authority)) "revoked"
    else if (not(input.live)) "missing"
    else if (not(input.valid)) "invalid"
    else if (slot.known and input.binding != slot.binding) "binding"
    else if (slot.known and input.revision < slot.seen) "stale"
    else if (slot.known and input.revision == slot.seen and input.names != slot.seenNames) "conflict"
    else if (slot.known and input.command == "reload" and slot.generation >= ceiling) "exhausted"
    else "ok"

  pure def committed(slot: Slot, input: Input): Slot = {
    known: true,
    binding: input.binding,
    seen: input.revision,
    seenNames: input.names,
    published: if (slot.known and input.command == "status") slot.published else input.names,
    generation:
      if (not(slot.known)) (if (input.command == "reload") 1 else 0)
      else if (input.command == "reload") slot.generation + 1
      else slot.generation,
  }

  pure def observed(state: State, input: Input): State = {
    val slot = if (input.target == "alpha") state.alpha else state.beta
    val reason = decide(slot, input)
    val after = if (reason == "ok") committed(slot, input) else slot
    val reply =
      if (reason == "ok") { reason: reason, generation: after.generation, names: after.published }
      else { reason: reason, generation: 0, names: 0 }
    if (input.target == "alpha") { alpha: after, beta: state.beta, reply: reply }
    else { alpha: state.alpha, beta: after, reply: reply }
  }

  action init: bool = all {
    s' = freshState,
    prior' = freshState,
    inp' = noInput,
    alphaRow' = { live: true, binding: 1, revision: 1, names: 1 },
    betaRow' = { live: true, binding: 2, revision: 1, names: 2 },
  }

  action send(input: Input): bool = all {
    inp' = input,
    prior' = s,
    s' = observed(s, input),
    alphaRow' = alphaRow,
    betaRow' = betaRow,
  }

  pure def rowInput(target: str, command: str, row: Row): Input = {
    op: "observe", target: target, command: command, authority: true, live: row.live, valid: true,
    binding: row.binding, revision: row.revision, names: row.names,
  }

  action observe(target: str, command: str): bool =
    send(rowInput(target, command, if (target == "alpha") alphaRow else betaRow))

  action denied(target: str, command: str): bool =
    send(rowInput(target, command, if (target == "alpha") alphaRow else betaRow).with("authority", false))

  action corrupt(target: str, command: str): bool =
    send(rowInput(target, command, if (target == "alpha") alphaRow else betaRow).with("valid", false))

  action change(target: str, row: Row): bool = all {
    inp' = noInput.with("op", "change"),
    prior' = s,
    s' = s.with("reply", noReply),
    alphaRow' = if (target == "alpha") row else alphaRow,
    betaRow' = if (target == "beta") row else betaRow,
  }

  action edit(target: str): bool = {
    val row = if (target == "alpha") alphaRow else betaRow
    change(target, row.with("revision", row.revision + 1).with("names", (row.names + 1) % 4))
  }

  action removeRow(target: str): bool = {
    val row = if (target == "alpha") alphaRow else betaRow
    change(target, row.with("live", false).with("revision", row.revision + 1))
  }

  action restoreRow(target: str): bool = {
    val row = if (target == "alpha") alphaRow else betaRow
    change(target, row.with("live", true).with("revision", row.revision + 1))
  }

  action rewind(target: str): bool = {
    val row = if (target == "alpha") alphaRow else betaRow
    all {
      row.revision > 1,
      change(target, row.with("revision", row.revision - 1)),
    }
  }

  action rebind(target: str): bool = {
    val row = if (target == "alpha") alphaRow else betaRow
    change(target, row.with("binding", row.binding + 10).with("revision", row.revision + 1))
  }

  action swapNames(target: str): bool = {
    val row = if (target == "alpha") alphaRow else betaRow
    change(target, row.with("names", (row.names + 1) % 4))
  }

  action restart: bool = all {
    inp' = noInput.with("op", "restart"),
    prior' = s,
    s' = freshState,
    alphaRow' = alphaRow,
    betaRow' = betaRow,
  }

  action step = {
    nondet target = Set("alpha", "beta").oneOf()
    nondet command = Set("status", "reload").oneOf()
    any {
      observe(target, command),
      denied(target, command),
      corrupt(target, command),
      edit(target),
      removeRow(target),
      restoreRow(target),
      rewind(target),
      rebind(target),
      swapNames(target),
      restart,
    }
  }

  val bounded = s.alpha.generation <= ceiling and s.beta.generation <= ceiling
  val refusalPreserves =
    (inp.op == "observe" and s.reply.reason != "ok") implies (s.alpha == prior.alpha and s.beta == prior.beta)
  val isolated = and {
    (inp.op == "observe" and inp.target == "alpha") implies s.beta == prior.beta,
    (inp.op == "observe" and inp.target == "beta") implies s.alpha == prior.alpha,
  }
  val statusStable =
    (inp.op == "observe" and inp.command == "status" and inp.target == "alpha" and prior.alpha.known) implies
      (s.alpha.published == prior.alpha.published and s.alpha.generation == prior.alpha.generation)
  val safe = bounded and refusalPreserves and isolated and statusStable

  run first_run =
    init
      .then(observe("alpha", "status"))
      .expect(s.reply.generation == 0 and s.reply.reason == "ok")
      .then(edit("alpha"))
      .then(observe("alpha", "status"))
      .expect(s.reply.generation == 0 and s.reply.names == 1)
      .then(observe("alpha", "reload"))
      .expect(s.reply.generation == 1 and s.reply.names == 2)

  run reloadFirst_run =
    init
      .then(observe("beta", "reload"))
      .expect(s.reply.generation == 1 and not(s.alpha.known))
      .then(observe("beta", "reload"))
      .expect(s.reply.generation == 2)

  run recovery_run =
    init
      .then(observe("alpha", "status"))
      .then(removeRow("alpha"))
      .then(observe("alpha", "reload"))
      .expect(s.reply.reason == "missing" and s.alpha.generation == 0)
      .then(restoreRow("alpha"))
      .then(observe("alpha", "reload"))
      .expect(s.reply.reason == "ok" and s.reply.generation == 1)

  run stale_run =
    init
      .then(edit("alpha"))
      .then(observe("alpha", "status"))
      .then(rewind("alpha"))
      .then(observe("alpha", "reload"))
      .expect(s.reply.reason == "stale" and s.alpha.generation == 0)

  run conflict_run =
    init
      .then(observe("alpha", "status"))
      .then(swapNames("alpha"))
      .then(observe("alpha", "reload"))
      .expect(s.reply.reason == "conflict")

  run rebinding_run =
    init
      .then(observe("alpha", "status"))
      .then(rebind("alpha"))
      .then(observe("alpha", "reload"))
      .expect(s.reply.reason == "binding")

  run denial_run =
    init
      .then(observe("alpha", "status"))
      .then(edit("alpha"))
      .then(denied("alpha", "reload"))
      .expect(s.reply.reason == "revoked" and s.alpha.seen == 1)
      .then(corrupt("alpha", "reload"))
      .expect(s.reply.reason == "invalid" and s.alpha.seen == 1)

  run exhaustion_run =
    init
      .then(observe("alpha", "reload"))
      .then(observe("alpha", "reload"))
      .then(observe("alpha", "reload"))
      .then(edit("alpha"))
      .then(observe("alpha", "reload"))
      .expect(s.reply.reason == "exhausted" and s.alpha.generation == 3 and s.alpha.seen == 1)
      .then(observe("alpha", "status"))
      .expect(s.reply.reason == "ok" and s.reply.generation == 3)

  run restart_run =
    init
      .then(observe("alpha", "reload"))
      .then(restart)
      .then(observe("alpha", "status"))
      .expect(s.reply.generation == 0)

  run isolation_run =
    init
      .then(observe("beta", "status"))
      .then(observe("alpha", "reload"))
      .expect(s.beta.generation == 0 and s.alpha.generation == 1)
      .then(observe("beta", "status"))
      .expect(s.reply.generation == 0 and s.reply.names == 2)
}
