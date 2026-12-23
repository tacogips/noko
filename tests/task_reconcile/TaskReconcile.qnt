// One leased attempt under scan, preview, renewal, cancellation or handover
// intent, repair, rollback and retry. SQLite and clock parsing are not modelled.
module TaskReconcile {
  type Obs = { active: bool, expires: int, now: int, pending: str, taskFence: int, leaseFence: int, version: int, writes: int, selected: bool, reason: str }
  type Input = { op: str, dt: int }

  var s: Obs
  var inp: Input

  pure val TTL = 100

  pure def expired(o: Obs): bool = o.expires < o.now

  pure def larger(a: int, b: int): int = if (a > b) a else b

  pure def verdict(o: Obs): str =
    if (not(o.active)) "Not_Found"
    else if (not(expired(o))) "Not_Expired"
    else if (o.pending != "-") "Cancellation_Pending"
    else "None"

  pure def repaired(o: Obs): Obs =
    { ...o, active: false, taskFence: larger(o.taskFence, o.leaseFence) + 1, version: o.version + 1, writes: o.writes + 1, reason: "None" }

  pure def look(o: Obs): Obs = { ...o, selected: and { o.active, expired(o) }, reason: "None" }

  pure def decideStep(o: Obs, i: Input): Obs =
    if (i.op == "tick") { ...o, now: o.now + i.dt, reason: "None" }
    else if (i.op == "scan") look(o)
    else if (i.op == "preview") look(o)
    else if (i.op == "renew")
      (if (o.active) { ...o, expires: o.now + TTL, reason: "None" } else { ...o, reason: "Not_Found" })
    else if (i.op == "cancel") { ...o, pending: "cancel", reason: "None" }
    else if (i.op == "handover") { ...o, pending: "handover", reason: "None" }
    else if (i.op == "ack") { ...o, pending: "-", reason: "None" }
    else if (i.op == "apply")
      (if (verdict(o) == "None") repaired(o) else { ...o, reason: verdict(o) })
    else { ...o, reason: if (verdict(o) == "None") "Rolled_Back" else verdict(o) }

  pure val start: Obs = { active: true, expires: 150, now: 100, pending: "-", taskFence: 3, leaseFence: 4, version: 1, writes: 0, selected: false, reason: "None" }

  action init = all { s' = start, inp' = { op: "init", dt: 0 } }

  action perform(i: Input): bool = all { s' = decideStep(s, i), inp' = i }

  action step = {
    nondet verb = Set("tick", "scan", "preview", "renew", "cancel", "handover", "ack", "apply", "rollback").oneOf()
    nondet dt = Set(0, 1, 50, 100, 101).oneOf()
    perform({ op: verb, dt: dt })
  }

  val safe = and {
    s.writes <= 1,
    s.version == 1 + s.writes,
    s.active == (s.writes == 0),
    s.taskFence == (if (s.writes == 0) 3 else 5),
  }

  pure def call(name: str): Input = { op: name, dt: 0 }
  pure def wait(amount: int): Input = { op: "tick", dt: amount }

  run repair_run = init
    .then(perform(call("scan")))
    .then(perform(wait(100)))
    .then(perform(call("preview")))
    .then(perform(call("apply")))
    .then(perform(call("apply")))
    .then(perform(call("scan")))

  run cancellation_run = init
    .then(perform(wait(100)))
    .then(perform(call("cancel")))
    .then(perform(call("apply")))
    .then(perform(call("ack")))
    .then(perform(call("apply")))

  run handover_run = init
    .then(perform(wait(100)))
    .then(perform(call("handover")))
    .then(perform(call("apply")))

  run renewal_run = init
    .then(perform(wait(100)))
    .then(perform(call("preview")))
    .then(perform(call("renew")))
    .then(perform(call("apply")))

  run equality_run = init
    .then(perform(wait(50)))
    .then(perform(call("preview")))
    .then(perform(call("apply")))
    .then(perform(wait(1)))
    .then(perform(call("apply")))

  run rollback_run = init
    .then(perform(wait(100)))
    .then(perform(call("rollback")))
    .then(perform(call("apply")))
}
