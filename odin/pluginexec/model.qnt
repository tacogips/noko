// Independent finite model of plugin launch and acquisition admission.
// odin/pluginexec/replay drives the public production decisions with each
// input and compares the state after every step.
//
// Tiers: 0 read, 1 write, 2 emit, -1 untiered.
// Drift: 0 none, 1 manifest digest, 2 manifest identity, 3 executable.
module model {
  type State = {
    installed: bool, tier: int, disabled: bool, drift: int, denied: bool,
    ambiguous: bool, watermark: int,
    kind: str, out: str, req: int, sig: bool, hooks: bool, prior: int, had: bool
  }
  type Input = { op: str, a: int, b: int, c: int }

  pure val blank: State = {
    installed: false, tier: 0, disabled: false, drift: 0, denied: false,
    ambiguous: false, watermark: 0,
    kind: "none", out: "None", req: 0, sig: false, hooks: false, prior: 0, had: false
  }

  var cur: State
  var inp: Input

  pure def mk(op: str, a: int, b: int, c: int): Input = { op: op, a: a, b: b, c: c }

  pure def launchOutcome(s: State, req: int): str =
    if (not(s.installed)) "NotFound"
    else if (s.denied) "Denied"
    else if (s.disabled) "Disabled"
    else if (s.ambiguous) "Ambiguous"
    else if (s.drift == 1) "Manifest_Drift"
    else if (s.drift == 2) "Identity_Drift"
    else if (s.drift == 3) "Binary_Drift"
    else if (s.tier < 0) "Untiered"
    else if (s.tier < req) "Under_Tier"
    else "None"

  pure def acquireOutcome(s: State, serial: int, sig: bool, hooks: bool): str =
    if (s.installed) "Installed"
    else if (not(sig)) "Signature"
    else if (serial < s.watermark) "Serial_Rollback"
    else if (hooks) "Build_Hooks"
    else "None"

  pure def installedState(s: State, tier: int): State =
    { ...s, installed: true, tier: tier, disabled: false, drift: 0, ambiguous: false,
      kind: "install", out: "None" }

  pure def launched(s: State, req: int): State =
    { ...s, kind: "launch", req: req, out: launchOutcome(s, req) }

  pure def acquired(s: State, serial: int, sig: bool, hooks: bool): State =
    val result = acquireOutcome(s, serial, sig, hooks)
    val marked = { ...s, kind: "acquire", out: result, sig: sig, hooks: hooks,
                   prior: s.watermark, had: s.installed }
    if (result != "None") marked
    else { ...marked, installed: true, tier: 0, disabled: false, drift: 0,
           ambiguous: false, watermark: serial }

  action advance(input: Input, after: State): bool = all { inp' = input, cur' = after }

  action init = all { inp' = mk("init", 0, 0, 0), cur' = blank }

  action doInstall(tier: int): bool = advance(mk("install", tier, 0, 0), installedState(cur, tier))
  action doRemove = advance(mk("remove", 0, 0, 0), { ...cur, installed: false, kind: "remove", out: "None" })
  action doTamper(drift: int): bool =
    advance(mk("tamper", drift, 0, 0), { ...cur, drift: drift, kind: "tamper", out: "None" })
  action doDeny(on: int): bool =
    advance(mk("deny", on, 0, 0), { ...cur, denied: on == 1, kind: "deny", out: "None" })
  action doDisable(on: int): bool =
    advance(mk("disable", on, 0, 0), { ...cur, disabled: on == 1, kind: "disable", out: "None" })
  action doShadow(on: int): bool =
    advance(mk("shadow", on, 0, 0), { ...cur, ambiguous: on == 1, kind: "shadow", out: "None" })
  action doLaunch(req: int): bool = advance(mk("launch", req, 0, 0), launched(cur, req))
  action doAcquire(serial: int, sig: int, hooks: int): bool =
    advance(mk("acquire", serial, sig, hooks), acquired(cur, serial, sig == 1, hooks == 1))

  action step = {
    nondet a = oneOf(Set(-1, 0, 1, 2, 3))
    nondet flag = oneOf(0.to(1))
    nondet other = oneOf(0.to(1))
    any {
      doInstall(if (a > 2) 2 else a),
      doRemove,
      doTamper(if (a < 0) 0 else a),
      doDeny(flag),
      doDisable(flag),
      doShadow(flag),
      doLaunch(if (a < 0 or a > 2) 0 else a),
      doLaunch(if (a < 0 or a > 2) 1 else a),
      doAcquire(a + 1, flag, other),
    }
  }

  // No launch is admitted when denied, disabled, ambiguous, drifted or under
  // tier, and no acquisition commits on a duplicate, a bad signature, a hook
  // or an older serial.
  val safe = and {
    (cur.kind == "launch" and cur.out == "None") implies and {
      cur.installed, not(cur.denied), not(cur.disabled), not(cur.ambiguous),
      cur.drift == 0, cur.tier >= cur.req,
    },
    (cur.kind == "acquire" and cur.out == "None") implies and {
      not(cur.had), cur.sig, not(cur.hooks), cur.watermark >= cur.prior,
    },
  }

  run allowed_run = init.then(doInstall(1)).then(doLaunch(1))
    .expect(and { cur.out == "None", safe })
  run missing_run = init.then(doLaunch(0)).expect(cur.out == "NotFound")
  run denied_run = init.then(doInstall(2)).then(doDeny(1)).then(doLaunch(0))
    .expect(and { cur.out == "Denied", safe })
  run disabled_run = init.then(doInstall(2)).then(doDisable(1)).then(doLaunch(0))
    .expect(cur.out == "Disabled")
  run ambiguous_run = init.then(doInstall(2)).then(doShadow(1)).then(doLaunch(0))
    .expect(cur.out == "Ambiguous")
  run drift_run = init.then(doInstall(2)).then(doTamper(1)).then(doLaunch(0))
    .expect(and { cur.out == "Manifest_Drift", safe })
  run identity_run = init.then(doInstall(2)).then(doTamper(2)).then(doLaunch(0))
    .expect(cur.out == "Identity_Drift")
  run binary_run = init.then(doInstall(2)).then(doTamper(3)).then(doLaunch(0))
    .expect(cur.out == "Binary_Drift")
  run untiered_run = init.then(doInstall(-1)).then(doLaunch(0)).expect(cur.out == "Untiered")
  run trust_run = init.then(doInstall(0)).then(doLaunch(1))
    .expect(and { cur.out == "Under_Tier", safe })
  run duplicate_run = init.then(doInstall(0)).then(doAcquire(1, 1, 0)).expect(cur.out == "Installed")
  run signature_run = init.then(doAcquire(1, 0, 0)).expect(cur.out == "Signature")
  run rollback_run = init.then(doAcquire(3, 1, 0)).then(doRemove).then(doAcquire(2, 1, 0))
    .expect(and { cur.out == "Serial_Rollback", safe })
  run recovery_run = init.then(doAcquire(3, 1, 0)).then(doRemove).then(doAcquire(2, 1, 0))
    .then(doAcquire(3, 1, 0)).expect(cur.out == "None")
  run hook_run = init.then(doAcquire(1, 1, 1)).expect(and { cur.out == "Build_Hooks", safe })
}
