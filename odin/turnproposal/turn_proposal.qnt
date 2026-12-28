// Independent bounded model of the order of writes and observations across the
// proposal and catalog owners. A lost response never changes the receipt.
module turn_proposal {
  type Input = {op: str, actor: str, changed: str, now: int, receipt: str, cut: str}
  type Result = {status: str, tokens: int, commands: int, prepared: bool,
                 dispatches: int, revision: int, ack: bool}
  var input: Input
  var result: Result
  var accepted: bool

  pure def args(op: str, actor: str, changed: str, now: int, receipt: str, cut: str): Input =
    {op: op, actor: actor, changed: changed, now: now, receipt: receipt, cut: cut}

  action write(i: Input, r: Result, ok: bool): bool = all {
    input' = i,
    result' = r,
    accepted' = ok,
  }

  action refuse(i: Input): bool = write(i, result, false)

  action init = write(args("init", "", "", 0, "", ""),
    {status: "none", tokens: 0, commands: 0, prepared: false, dispatches: 0, revision: 1, ack: false}, true)

  action preview = {
    val i = args("preview", "cli", "", 1, "", "")
    if (result.status == "none") write(i, {...result, status: "Pending"}, true) else refuse(i)
  }

  pure def binding(changed, now) = changed == "" and now >= 1 and now < 20

  action decide(actor, approve, changed, now) = {
    val i = args(if (approve) "approve" else "reject", actor, changed, now, "", "")
    if (result.status == "Pending" and binding(changed, now))
      if (approve) write(i, {...result, status: "Approved", tokens: 1, commands: 1}, true)
      else write(i, {...result, status: "Rejected"}, true)
    else refuse(i)
  }

  action prepare(changed, now) = {
    val i = args("prepare", "cli", changed, now, "", "after_prepare")
    if (result.status == "Approved" and not(result.prepared) and binding(changed, now))
      write(i, {...result, prepared: true}, true)
    else refuse(i)
  }

  action deliver(changed, now, receipt, cut) = {
    val i = args("deliver", "cli", changed, now, receipt, cut)
    if (result.prepared and not(result.ack) and result.revision == 1 and receipt == "missing"
        and binding(changed, now) and now < 14 and result.status == "Approved")
      write(i, {...result, dispatches: result.dispatches + 1, revision: 2, ack: cut == ""}, true)
    else refuse(i)
  }

  action reconcile(now, receipt) = {
    val i = args("reconcile", "cli", "", now, receipt, "")
    if (result.prepared and receipt == "exact" and result.revision == 2)
      write(i, {...result, ack: true}, true)
    else refuse(i)
  }

  action step = {
    nondet named = Set("cli", "service").oneOf()
    nondet changed = Set("", "input", "target", "owner", "action", "grant", "token", "lease").oneOf()
    nondet now = Set(0, 1, 10, 14, 19, 20, 21).oneOf()
    nondet receipt = Set("missing", "exact", "unknown").oneOf()
    nondet cut = Set("", "after_catalog").oneOf()
    any {
      preview,
      decide(named, true, changed, now),
      decide(named, false, changed, now),
      prepare(changed, now),
      deliver(changed, now, receipt, cut),
      reconcile(now, receipt),
    }
  }

  val safe = all {
    result.tokens == result.commands,
    result.tokens == (if (result.status == "Approved") 1 else 0),
    result.prepared implies result.commands == 1,
    result.dispatches <= 1,
    result.revision == 1 + result.dispatches,
    result.ack implies result.revision == 2,
  }

  run cli_win_run = init.then(preview).then(decide("cli", true, "", 1))
    .then(decide("service", false, "", 1)).expect(not(accepted) and result.status == "Approved")
  run service_win_run = init.then(preview).then(decide("service", false, "", 1))
    .then(decide("cli", true, "", 1)).expect(not(accepted) and result.status == "Rejected")
  run expiry_run = init.then(preview).then(decide("service", true, "", 20)).expect(not(accepted))
  run cut_run = init.then(preview).then(decide("cli", true, "", 1)).then(prepare("", 1))
    .then(reconcile(1, "unknown")).expect(not(accepted) and not(result.ack))
    .then(deliver("", 1, "missing", "after_catalog")).expect(result.revision == 2 and not(result.ack))
    .then(reconcile(20, "exact")).expect(result.ack and result.dispatches == 1)
  run stale_run = init.then(preview).then(decide("cli", true, "input", 1)).expect(not(accepted))
    .then(decide("service", true, "", 1)).then(prepare("", 1))
    .then(deliver("token", 1, "missing", "")).expect(not(accepted))
    .then(deliver("target", 1, "missing", "")).expect(not(accepted))
    .then(deliver("", 14, "missing", "")).expect(not(accepted))
    .then(deliver("", 1, "missing", "")).expect(result.ack)
}
