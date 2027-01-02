// One inbox row under arbitrary owners, fences and live facts. Every operation
// and input is recorded in `inp` so a replay can drive instruction.step.
// A crash is a later claim by another owner or a reconcile.
module instruction {
  type Row = { state: str, owner: int, fence: int, last: int }
  type Input = { op: str, owner: int, fence: int, same: bool, delivered: bool, consent: bool,
                 policy: bool, cancelled: bool, binding: bool, order: bool, now: int, deadline: int }
  type Outcome = { row: Row, why: str }

  var row: Row
  var prevRow: Row
  var status: str
  var starts: int
  var inp: Input

  pure val EMPTY = { state: "Absent", owner: 0, fence: 0, last: 0 }
  pure val BASE = { op: "init", owner: 0, fence: 0, same: true, delivered: true, consent: true,
                    policy: true, cancelled: false, binding: true, order: true, now: 10, deadline: 20 }

  pure def terminalState(s: str): bool = Set("Completed", "Denied", "Failed", "Cancelled").contains(s)

  pure def refusal(lastTime: int, i: Input): str =
    if (not(i.consent)) "Consent"
    else if (not(i.policy)) "Policy"
    else if (i.cancelled) "Cancelled"
    else if (not(i.binding)) "Binding"
    else if (not(i.order)) "Order"
    else if (i.now < lastTime) "Clock"
    else if (i.now >= i.deadline) "Expired"
    else "None"

  pure def owned(r: Row, i: Input): bool = i.owner != 0 and r.owner == i.owner and r.fence == i.fence

  pure def refuse(r: Row, why: str): Outcome = { row: r, why: why }
  pure def accept(r: Row): Outcome = { row: r, why: "None" }

  pure def transition(r: Row, i: Input): Outcome =
    if (i.op == "intake")
      if (r.state != "Absent") refuse(r, if (i.same) "Repeat" else "Conflict")
      else accept({ state: "Pending", owner: 0, fence: 0, last: i.now })
    else if (i.op == "claim")
      if (i.owner == 0) refuse(r, "Invalid")
      else if (r.state == "Pending" or r.state == "Claimed")
        accept({ state: "Claimed", owner: i.owner, fence: r.fence + 1, last: r.last })
      else if (r.state == "Started") refuse(r, "Indeterminate")
      else if (r.state == "Absent") refuse(r, "Absent")
      else refuse(r, "Terminal")
    else if (i.op == "start")
      if (r.state != "Claimed") refuse(r, "Not_Claimed")
      else if (not(owned(r, i))) refuse(r, "Stale_Owner")
      else if (refusal(r.last, i) != "None") refuse(r, refusal(r.last, i))
      else accept({ state: "Started", owner: r.owner, fence: r.fence, last: i.now })
    else if (i.op == "release")
      if (r.state != "Claimed") refuse(r, "Not_Claimed")
      else if (not(owned(r, i))) refuse(r, "Stale_Owner")
      else accept({ state: "Pending", owner: 0, fence: r.fence, last: r.last })
    else if (i.op == "complete")
      if (r.state != "Started") refuse(r, "Not_Claimed")
      else if (not(owned(r, i))) refuse(r, "Stale_Owner")
      else if (not(i.delivered)) refuse(r, "Evidence")
      else accept(r.with("state", "Completed"))
    else if (i.op == "reconcile")
      if (r.state == "Started")
        if (not(i.delivered)) refuse(r, "Indeterminate") else accept(r.with("state", "Completed"))
      else if (r.state == "Absent") refuse(r, "Absent")
      else if (r.state == "Pending" or r.state == "Claimed") refuse(r, "Not_Claimed")
      else refuse(r, "Terminal")
    else
      if (r.state != "Claimed" and r.state != "Started")
        refuse(r, if (terminalState(r.state)) "Terminal" else "Not_Claimed")
      else if (not(owned(r, i))) refuse(r, "Stale_Owner")
      else accept(r.with("state", if (i.op == "deny") "Denied" else if (i.op == "fail") "Failed" else "Cancelled"))

  action init = all {
    row' = EMPTY,
    prevRow' = EMPTY,
    status' = "None",
    starts' = 0,
    inp' = BASE,
  }

  action submit(i: Input): bool = {
    val result = transition(row, i)
    all {
      inp' = i,
      row' = result.row,
      prevRow' = row,
      status' = result.why,
      starts' = if (i.op == "start" and result.why == "None") starts + 1 else starts,
    }
  }

  // Current owner and fence unless stated otherwise.
  action act(o: str): bool = submit(BASE.with("op", o).with("owner", row.owner).with("fence", row.fence))
  action claimBy(w: int): bool = submit(BASE.with("op", "claim").with("owner", w))
  action intakeSame = submit(BASE.with("op", "intake"))
  action intakeOther = submit(BASE.with("op", "intake").with("same", false))
  action startWith(i: Input): bool = submit(i.with("op", "start").with("owner", row.owner).with("fence", row.fence))
  action startBy(w: int, f: int): bool = submit(BASE.with("op", "start").with("owner", w).with("fence", f))
  action reconcileWith(seen: bool): bool = submit(BASE.with("op", "reconcile").with("delivered", seen))

  action step = {
    nondet o = Set("intake", "claim", "start", "release", "complete", "deny", "fail", "cancel", "reconcile").oneOf()
    nondet who = 1.to(3).oneOf()
    nondet wrong = 0.to(5).oneOf()
    nondet broken = 0.to(12).oneOf()
    nondet seen = Set(true, false).oneOf()
    nondet at = 8.to(22).oneOf()
    submit({
      op: o,
      owner: if (o == "claim" or wrong == 1) who else row.owner,
      fence: if (wrong == 2) row.fence + 1 else row.fence,
      same: seen,
      delivered: seen,
      consent: broken != 1,
      policy: broken != 2,
      cancelled: broken == 3,
      binding: broken != 4,
      order: broken != 5,
      now: at,
      deadline: 20,
    })
  }

  val atMostOneStart = starts <= 1
  val refusalKeepsRow = (status != "None") implies (row == prevRow)
  val completionHasEvidence = (row.state == "Completed" and prevRow.state != "Completed") implies inp.delivered
  val safe = atMostOneStart and refusalKeepsRow and completionHasEvidence

  run success_run = init.then(intakeSame).then(claimBy(1)).then(act("start")).then(act("complete"))
    .then(intakeSame).then(claimBy(2)).then(act("cancel"))
  run conflict_run = init.then(intakeSame).then(intakeOther).then(intakeSame)
  run consent_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("consent", false))).then(act("deny"))
  run policy_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("policy", false))).then(act("release"))
  run cancel_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("cancelled", true))).then(act("cancel"))
    .then(claimBy(2))
  run binding_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("binding", false))).then(act("deny"))
  run order_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("order", false)))
  run expiry_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("now", 20)))
    .then(startWith(BASE.with("now", 19)))
  run clock_run = init.then(intakeSame).then(claimBy(1)).then(startWith(BASE.with("now", 9))).then(startWith(BASE))
  run fence_run = init.then(intakeSame).then(claimBy(1)).then(claimBy(2)).then(startBy(1, 1)).then(startBy(2, 1))
    .then(startBy(2, 2))
  run double_run = init.then(intakeSame).then(claimBy(1)).then(act("start")).then(act("start"))
  run crash_run = init.then(intakeSame).then(claimBy(1)).then(claimBy(2)).then(act("start")).then(claimBy(3))
    .then(reconcileWith(false)).then(reconcileWith(true)).then(reconcileWith(true))
  run evidence_run = init.then(intakeSame).then(claimBy(1)).then(act("start"))
    .then(submit(BASE.with("op", "complete").with("owner", 1).with("fence", 1).with("delivered", false)))
    .then(act("fail"))
  run release_run = init.then(claimBy(1)).then(intakeSame).then(act("start")).then(claimBy(1)).then(act("release"))
    .then(act("start"))
}
