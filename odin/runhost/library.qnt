// Typed library calls over one durable parent with a question fanout.
// A head revision starts at 8: creation is revision 1, then the seed and left
// item are settled and the right item is reserved. Admission follows
// library_decide.odin. Host facts such as an existing child or an unsettled
// parent are model facts. Derive eligibility abstracts an ordinary parent. The
// process suite covers the refusal of a question parent.
module library {
  type Inp = { op: str, ids: str, auth: str, fence: str }
  type St = {
    created: bool, opened: bool, phase: str, cause: str, rev: int,
    launches: int, child: bool, route: str
  }
  type Out = { st: St, reason: str }

  var st: St
  var inp: Inp
  var acc: bool
  var reason: str

  pure val empty: St = {
    created: false, opened: false, phase: "none", cause: "none", rev: 0,
    launches: 0, child: false, route: "none"
  }

  pure def call(op: str, ids: str, auth: str, fence: str): Inp =
    { op: op, ids: ids, auth: auth, fence: fence }

  pure def event(op: str): Inp = call(op, "ok", "absent", "none")

  pure def isCall(op: str): bool = Set("inspect", "create", "status", "resume", "derive").contains(op)
  pure def isRead(op: str): bool = op == "inspect" or op == "status"
  pure def isFenced(op: str): bool = op == "resume" or op == "derive"

  pure def admitted(i: Inp): bool = and {
    i.ids != "zero",
    i.ids != "badroot",
    i.ids != "same",
    i.fence != "max",
    i.auth != "invalid",
    i.auth != "hidden",
    isRead(i.op) implies i.auth == "absent",
    i.fence != "none" implies isFenced(i.op),
  }

  pure def stale(s: St, i: Inp): bool =
    i.fence == "stale" or (i.fence == "zero" and s.rev != 0)

  pure def refuse(s: St, why: str): Out = { st: { ...s, route: "refuse" }, reason: why }
  pure def deny(s: St, why: str): Out = { st: s, reason: why }
  pure def keep(s: St): Out = { st: s, reason: "" }

  pure def serve(s: St, i: Inp): Out =
    if (not(admitted(i))) refuse(s, "usage")
    else {
      val r: St = { ...s, route: i.op }
      if (i.op == "inspect") keep(r)
      else if (i.op == "create") {
        if (s.created) deny(r, "exists")
        else if (i.auth != "valid") deny(r, "denied")
        else keep({ ...r, created: true, opened: true, phase: "ready", rev: 8, launches: 1 })
      }
      else if (not(s.created)) deny(r, "missing")
      else if (stale(s, i)) refuse(s, "stale_revision")
      else if (i.op == "status") keep(r)
      else if (i.op == "resume") {
        if (s.phase == "done" or s.phase == "pending") keep({ ...r, opened: true })
        else if (i.auth != "valid") deny(r, "denied")
        else if (s.phase == "ready") keep({ ...r, opened: true, rev: s.rev + 1 })
        else keep({ ...r, opened: true, phase: "done", cause: "ambiguous", rev: s.rev + 1 })
      }
      else if (s.phase != "done") deny(r, "unsettled")
      else if (s.cause == "ambiguous") deny(r, "uncertain_work")
      else if (s.cause != "succeeded") deny(r, "unreached")
      else if (s.child) deny(r, "exists")
      else if (i.auth != "valid") deny(r, "denied")
      else keep({ ...r, child: true })
    }

  pure def advance(s: St, op: str): Out = {
    val r: St = { ...s, route: "none" }
    if (op == "crash") keep({ ...r, opened: false })
    else if (op == "park" and s.phase == "ready") keep({ ...r, phase: "pending", rev: s.rev + 1 })
    else if (op == "answer" and s.phase == "pending") keep({ ...r, phase: "answered", rev: s.rev + 1 })
    else if (op == "dispatch" and s.phase == "answered")
      keep({ ...r, phase: "dispatched", rev: s.rev + 1, launches: s.launches + 1 })
    else if (op == "finish" and s.phase == "dispatched")
      keep({ ...r, phase: "done", cause: "succeeded", rev: s.rev + 4 })
    else if (op == "cancel" and (s.phase == "ready" or s.phase == "pending"))
      keep({ ...r, phase: "done", cause: "cancelled", rev: s.rev + 1 })
    else deny(r, "stale")
  }

  pure def outcome(s: St, i: Inp): Out =
    if (isCall(i.op)) serve(s, i) else advance(s, i.op)

  action init = all {
    st' = empty,
    inp' = event("init"),
    acc' = true,
    reason' = "",
  }

  // Recovery of an answered reservation is outside this model.
  action submit(i: Inp): bool = all {
    i.op != "resume" or st.phase != "answered",
    st' = outcome(st, i).st,
    inp' = i,
    acc' = outcome(st, i).reason == "",
    reason' = outcome(st, i).reason,
  }

  action step = any {
    nondet op = oneOf(Set("create", "status", "resume", "derive"))
    nondet ids = oneOf(Set("ok", "zero", "max", "badroot"))
    nondet auth = oneOf(Set("absent", "valid", "invalid", "hidden"))
    nondet fence = oneOf(Set("none", "current", "stale", "zero", "max"))
    submit(call(op, ids, auth, fence)),

    nondet op = oneOf(Set("create", "resume", "derive"))
    nondet fence = oneOf(Set("none", "current"))
    submit(call(op, "ok", "valid", if (op == "create") "none" else fence)),

    nondet op = oneOf(Set("park", "answer", "dispatch", "finish", "cancel", "crash"))
    submit(event(op)),

    submit(call("derive", "same", "valid", "none")),
    submit(event("inspect")),
  }

  val safe = and {
    st.launches <= 2,
    st.child implies (st.created and st.cause == "succeeded"),
    st.route == "refuse" implies not(acc),
    st.phase == "done" iff st.cause != "none",
  }

  run create_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(call("create", "ok", "valid", "none")))
  run ids_run = init
    .then(submit(call("create", "zero", "valid", "none")))
    .then(submit(call("create", "badroot", "valid", "none")))
    .then(submit(call("create", "max", "valid", "none")))
  run mixed_run = init.then(submit(call("create", "ok", "hidden", "none")))
  run invalid_grant_run = init.then(submit(call("create", "ok", "invalid", "none")))
  run denied_run = init
    .then(submit(call("status", "ok", "absent", "none")))
    .then(submit(call("create", "ok", "absent", "none")))
  run status_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(call("status", "ok", "absent", "none")))
    .then(submit(call("status", "ok", "valid", "none")))
    .then(submit(call("status", "ok", "absent", "stale")))
  run stale_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(call("resume", "ok", "valid", "stale")))
    .then(submit(call("resume", "ok", "valid", "zero")))
    .then(submit(call("resume", "ok", "valid", "max")))
    .then(submit(call("resume", "ok", "valid", "current")))
  run park_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(event("park")))
    .then(submit(call("resume", "ok", "absent", "current")))
    .then(submit(event("answer")))
    .then(submit(event("dispatch")))
    .then(submit(event("finish")))
    .then(submit(call("resume", "ok", "absent", "none")))
  run crash_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(event("crash")))
    .then(submit(call("resume", "ok", "absent", "none")))
    .then(submit(call("resume", "ok", "valid", "current")))
  run ambiguous_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(event("park")))
    .then(submit(event("answer")))
    .then(submit(event("dispatch")))
    .then(submit(event("crash")))
    .then(submit(call("resume", "ok", "absent", "none")))
    .then(submit(call("resume", "ok", "valid", "none")))
    .then(submit(call("derive", "ok", "valid", "none")))
  run cancel_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(event("cancel")))
    .then(submit(call("resume", "ok", "absent", "none")))
    .then(submit(call("derive", "ok", "valid", "none")))
  run derive_run = init
    .then(submit(call("create", "ok", "valid", "none")))
    .then(submit(call("derive", "ok", "valid", "none")))
    .then(submit(event("park")))
    .then(submit(event("answer")))
    .then(submit(event("dispatch")))
    .then(submit(event("finish")))
    .then(submit(call("derive", "same", "valid", "none")))
    .then(submit(call("derive", "ok", "valid", "stale")))
    .then(submit(call("derive", "ok", "valid", "current")))
    .then(submit(call("derive", "ok", "valid", "current")))
  run inspect_run = init.then(submit(event("inspect")))
}
