// Durability at the dispatch and publication boundaries. Native tests supply
// the stored key, input commitment and transport observations.
module authority {
  type State = {
    required: int, requested: int, resolved: int, phase: str,
    owner: bool, bound: bool, bytesMatch: bool, product: bool,
    stopped: bool, revoked: bool, calls: int, selected: int, op: str
  }
  var s: State

  action init = s' = {
    required: 0, requested: 0, resolved: 0, phase: "absent",
    owner: true, bound: false, bytesMatch: true, product: false,
    stopped: false, revoked: false, calls: 0, selected: 0, op: "init"
  }

  pure def granted(v: State): bool =
    1 <= v.required and v.required <= 15 and
    v.required == v.requested and v.required == v.resolved

  pure def live(v: State): bool =
    granted(v) and v.owner and v.bound and v.bytesMatch and not(v.stopped or v.revoked)

  action admit(required: int, requested: int, resolved: int): bool = {
    val proposed = { ...s, required: required, requested: requested, resolved: resolved }
    s' = { ...proposed, bound: granted(proposed),
      phase: if (granted(proposed)) "reserved" else "absent", op: "admit" }
  }

  action dispatch = {
    val spend = s.phase == "reserved" and live(s)
    s' = { ...s, phase: if (spend) "dispatched" else s.phase, op: "dispatch" }
  }
  action send = s' = { ...s,
    calls: s.calls + (if (live(s) and s.phase == "dispatched") 1 else 0),
    phase: if (live(s) and s.phase == "dispatched") "issued" else s.phase, op: "send" }
  action stage = s' = { ...s,
    product: s.product or (live(s) and s.phase == "issued"), op: "stage" }
  action settle = s' = { ...s,
    phase: if (live(s) and s.phase == "issued" and s.product) "success" else s.phase, op: "settle" }
  action project = s' = { ...s,
    selected: if (live(s) and s.phase == "success" and s.product) 1 else s.selected, op: "project" }
  action crash = s' = { ...s, owner: false,
    phase: if (s.phase == "issued" or s.phase == "dispatched") "uncertain" else s.phase, op: "crash" }
  action reopen = s' = { ...s, owner: true, op: "reopen" }
  action substitute = s' = { ...s, bytesMatch: false, op: "substitute" }
  action stop = s' = { ...s, stopped: true, op: "stop" }
  action revoke = s' = { ...s, revoked: true, op: "revoke" }

  action step = any {
    all { s.op == "init", admit(3, 3, 3) },
    all { s.op == "init", admit(4, 4, 4) },
    all { s.op == "init", admit(8, 8, 4) },
    all { s.op == "init", admit(1, 2, 1) },
    all { s.op == "init", admit(16, 16, 16) },
    all { s.op != "init", any { dispatch, send, stage, settle, project, crash, reopen,
                               substitute, stop, revoke } }
  }

  val safe = and {
    s.calls > 0 implies granted(s),
    s.calls <= 1,
    s.phase == "success" implies s.product and s.calls == 1,
    s.selected > 0 implies s.phase == "success",
    s.phase == "uncertain" implies s.selected == 0
  }

  run committed_run = init.then(admit(8, 8, 8)).then(dispatch).then(send).then(stage)
    .then(settle).then(crash).then(reopen).then(dispatch).then(send).then(project)
    .expect(s.calls == 1 and s.selected == 1)
  run lost_run = init.then(admit(4, 4, 4)).then(dispatch).then(send).then(stage)
    .then(crash).then(reopen).then(dispatch).then(send).then(project)
    .expect(s.calls == 1 and s.selected == 0 and s.phase == "uncertain")
  run changed_run = init.then(admit(3, 3, 3)).then(crash).then(substitute)
    .then(reopen).then(dispatch).then(send).expect(s.calls == 0)
  run refused_run = init.then(admit(4, 4, 8)).then(dispatch).then(send).expect(s.calls == 0)
}
