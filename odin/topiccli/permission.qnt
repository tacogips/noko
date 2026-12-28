// Two registered scopes share a store. The journal is independent of the
// activity projection, which may be absent even after an Answer is committed.
module permission {
  type Row = { requested: bool, resolved: bool, answered: bool, dispatched: bool,
               value: bool, cancelled: bool, current: bool, latest: int, cursor: int }
  type Input = { op: str, topic: int, target: int, value: bool }
  var rows: List[Row]
  type Action = Init | Apply(Input)
  var input: Action
  var code: str

  pure val blank: Row = {
    requested: false, resolved: false, answered: false, dispatched: false,
    value: false, cancelled: false, current: true, latest: 1, cursor: 1
  }
  action init = all {
    rows' = List(blank, blank),
    input' = Init,
    code' = "Ok",
  }

  pure def decide(r: Row, a: Input): str =
    if (a.op == "evict" or a.op == "disconnect" or a.op == "cut" or a.op == "cancel" or a.op == "supersede") "Ok"
    else if (a.op == "publish" and not(r.requested)) {
      if (a.topic != a.target) "Scope" else if (not(r.current)) "Superseded" else if (r.cancelled) "Cancelled" else "Ok"
    }
    else if (not(r.requested)) "Missing"
    else if (a.topic != a.target) "Scope"
    else if (a.op == "publish") "Ok"
    else if (a.op == "project") (if (r.answered) "Ok" else "Stale")
    else if (not(r.current)) "Superseded"
    else if (r.cancelled) "Cancelled"
    else if (a.op == "recover") {
      if (r.dispatched) "Duplicate" else if (r.answered) "Ok" else "Stale"
    }
    else if (r.answered) "Duplicate"
    else "Ok"

  pure def update(r: Row, a: Input): Row =
    if (a.op == "publish" and not(r.requested)) { ...r, requested: true, latest: r.latest + 1 }
    else if ((a.op == "project" or a.op == "publish") and r.answered and not(r.resolved))
      { ...r, resolved: true, latest: r.latest + 1 }
    else if (a.op == "answer") { ...r, answered: true, value: a.value }
    else if (a.op == "recover") { ...r, dispatched: true }
    else if (a.op == "cancel") { ...r, cancelled: true }
    else if (a.op == "supersede") { ...r, current: false }
    else if (a.op == "evict") { ...r, latest: r.latest + 32 }
    else r

  action perform(op: str, topic: int, target: int, value: bool): bool = {
    val a = { op: op, topic: topic, target: target, value: value }
    val r = rows[topic]
    val decision = decide(r, a)
    all {
      input' = Apply(a),
      code' = decision,
      rows' = if (decision == "Ok") rows.replaceAt(topic, update(r, a)) else rows,
    }
  }

  action step = {
    nondet topic = 0.to(1).oneOf()
    nondet target = 0.to(1).oneOf()
    nondet op = Set("publish", "disconnect", "cut", "answer", "project", "recover", "evict", "cancel", "supersede").oneOf()
    nondet value = Set(false, true).oneOf()
    perform(op, topic, target, value)
  }

  val safe = 0.to(1).forall(i => {
    val r = rows[i]
    (r.resolved implies r.answered) and (r.dispatched implies r.answered) and
      (r.answered implies r.requested) and r.cursor == 1
  })

  run crossed_run = init
    .then(perform("publish", 0, 0, false))
    .then(perform("publish", 1, 1, false))
    .then(perform("answer", 0, 1, true))
    .expect(code == "Scope" and not(rows[0].answered) and not(rows[1].answered))

  run repeated_run = init
    .then(perform("publish", 0, 0, false))
    .then(perform("disconnect", 0, 0, false))
    .then(perform("answer", 0, 0, true))
    .then(perform("cut", 0, 0, false))
    .then(perform("project", 0, 0, false))
    .then(perform("evict", 0, 0, false))
    .then(perform("project", 0, 0, false))
    .then(perform("recover", 0, 0, false))
    .expect(safe and rows[0].latest == 35 and rows[0].dispatched)

  run stop_run = init
    .then(perform("publish", 0, 0, false))
    .then(perform("publish", 1, 1, false))
    .then(perform("cancel", 0, 0, false))
    .then(perform("answer", 0, 0, false))
    .expect(code == "Cancelled")
    .then(perform("supersede", 1, 1, false))
    .then(perform("answer", 1, 1, false))
    .expect(code == "Superseded" and safe)

  run scope_regression_run = init
    .then(perform("publish", 0, 0, false))
    .then(perform("answer", 0, 1, true))
    .expect(code == "Scope" and safe)

  run projection_regression_run = init
    .then(perform("publish", 0, 0, false))
    .then(perform("answer", 0, 0, true))
    .then(perform("project", 0, 0, false))
    .then(perform("project", 0, 0, false))
    .expect(safe and rows[0].latest == 3)
}
