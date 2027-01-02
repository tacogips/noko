// Independent finite model of plugin launch and acquisition admission, and of
// the recovery of a catalog serial after a restart.
// odin/pluginexec/replay drives the public production decisions with each
// input and compares the state after every step.
//
// Tiers: 0 read, 1 write, 2 emit, -1 untiered.
// Drift: 0 none, 1 manifest digest, 2 manifest identity, 3 executable.
// Scope: 1 user, 2 project. Publication (pubd): 0 none, 1 visible and not
// confirmed durable, 2 confirmed. Observed release (seen): 0 unavailable,
// 1 the intended one, 2 another registry's, 3 another archive with the same
// files. A restart may cut between any two actions. A recovery that confirms a
// publication leaves it installed, with or without the intent. A retry is the
// command run again: it reconciles the pending intent and only then decides the
// acquisition over what that left. An explicit removal ends the installation
// and its publication. An intervening writer raises the watermark in between.
module model {
  type State = {
    installed: bool, tier: int, disabled: bool, drift: int, denied: bool,
    ambiguous: bool, watermark: int,
    kind: str, out: str, req: int, sig: bool, hooks: bool, prior: int, had: bool,
    intent: bool, iscope: int, iserial: int, pubd: int, swapped: bool, seen: int
  }
  type Input = { op: str, a: int, b: int, c: int }

  pure val blank: State = {
    installed: false, tier: 0, disabled: false, drift: 0, denied: false,
    ambiguous: false, watermark: 0,
    kind: "none", out: "None", req: 0, sig: false, hooks: false, prior: 0, had: false,
    intent: false, iscope: 0, iserial: 0, pubd: 0, swapped: false, seen: 0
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

  // A stage alone is pubd 0 and never advances anything.
  pure def recoveryOutcome(s: State, scope: int, known: bool): str =
    if (not(s.intent)) "NoIntent"
    else if (not(known)) "Blocked"
    else if (scope != s.iscope) "Mismatch"
    else if (s.pubd == 0) "Abandoned"
    else if (s.pubd == 1) "Blocked"
    else if (s.seen == 0) "Blocked"
    else if (s.seen != 1) "Mismatch"
    else if (s.swapped) "Mismatch"
    else if (s.watermark >= s.iserial) "Settled"
    else "Advance"

  // cleared: the intent was removed before the next restart.
  pure def recovered(s: State, scope: int, cleared: bool, known: bool): State =
    val result = recoveryOutcome(s, scope, known)
    val done = result == "Advance" or result == "Settled" or result == "Abandoned"
    { ...s, kind: "recover", out: result, prior: s.watermark,
      installed: s.installed or result == "Advance" or result == "Settled",
      watermark: if (result == "Advance") s.iserial else s.watermark,
      intent: s.intent and not(cleared and done) }

  // Unresolved evidence admits nothing. Admission is decided on the recovered
  // state, so a confirmed publication makes its retry a duplicate.
  pure def retried(s: State, serial: int): State =
    val after = recovered(s, s.iscope, true, true)
    if (after.out == "Blocked" or after.out == "Mismatch")
      { ...s, kind: "retry", out: "Unresolved", prior: s.watermark, had: s.installed }
    else
      { ...acquired(after, serial, true, false), kind: "retry", prior: s.watermark }

  action advance(input: Input, after: State): bool = all { inp' = input, cur' = after }

  action init = all { inp' = mk("init", 0, 0, 0), cur' = blank }

  action doInstall(tier: int): bool = advance(mk("install", tier, 0, 0), installedState(cur, tier))
  action doRemove = advance(mk("remove", 0, 0, 0), { ...cur, installed: false, pubd: 0, kind: "remove", out: "None" })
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

  action doBegin(scope: int, serial: int): bool = all {
    not(cur.intent),
    advance(mk("begin", scope, serial, 0),
      { ...cur, intent: true, iscope: scope, iserial: serial, pubd: 0, swapped: false, seen: 1, kind: "begin", out: "None" }),
  }
  action doPublish(confirmed: int): bool = all {
    cur.intent, cur.pubd == 0,
    advance(mk("publish", confirmed, 0, 0), { ...cur, pubd: if (confirmed == 1) 2 else 1, kind: "publish", out: "None" }),
  }
  action doSync = all {
    cur.pubd == 1,
    advance(mk("sync", 0, 0, 0), { ...cur, pubd: 2, kind: "sync", out: "None" }),
  }
  action doLose = all {
    cur.pubd == 1,
    advance(mk("lose", 0, 0, 0), { ...cur, pubd: 0, kind: "lose", out: "None" }),
  }
  action doSwap = all {
    cur.pubd > 0,
    advance(mk("swap", 0, 0, 0), { ...cur, swapped: true, kind: "swap", out: "None" }),
  }
  // What the evidence of the publication says it was made from.
  action doIdentify(seen: int): bool = all {
    cur.intent,
    advance(mk("identify", seen, 0, 0), { ...cur, seen: seen, kind: "identify", out: "None" }),
  }
  // The serial rename of the running install, with the intent still there.
  action doCommit = all {
    cur.intent, cur.pubd == 2,
    advance(mk("commit", 0, 0, 0),
      { ...cur, watermark: if (cur.iserial > cur.watermark) cur.iserial else cur.watermark, kind: "commit", out: "None" }),
  }
  action doRetry(serial: int): bool = advance(mk("retry", serial, 0, 0), retried(cur, serial))
  action doIntervene(serial: int): bool =
    advance(mk("intervene", serial, 0, 0),
      { ...cur, watermark: if (serial > cur.watermark) serial else cur.watermark, kind: "intervene", out: "None" })
  action doRecover(scope: int, cleared: int, known: int): bool =
    advance(mk("recover", scope, cleared, known), recovered(cur, scope, cleared == 1, known == 1))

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
      doBegin(1 + flag, a + 1),
      doPublish(flag),
      doSync,
      doLose,
      doSwap,
      doIdentify(if (a < 0) 0 else a),
      doCommit,
      doRecover(1 + flag, other, 1),
      doRecover(1 + flag, other, 0),
      doRetry(a + 1),
      doIntervene(a + 1),
    }
  }

  // No launch is admitted when denied, disabled, ambiguous, drifted or under
  // tier, and no acquisition commits on a duplicate, a bad signature, a hook
  // or an older serial. Recovery never lowers the watermark and advances only
  // for a confirmed publication of the intended files of the intended release.
  // Nothing else settles an intent either.
  val safe = and {
    (cur.kind == "launch" and cur.out == "None") implies and {
      cur.installed, not(cur.denied), not(cur.disabled), not(cur.ambiguous),
      cur.drift == 0, cur.tier >= cur.req,
    },
    (cur.kind == "acquire" and cur.out == "None") implies and {
      not(cur.had), cur.sig, not(cur.hooks), cur.watermark >= cur.prior,
    },
    cur.kind == "recover" implies cur.watermark >= cur.prior,
    (cur.kind == "recover" and cur.out == "Advance") implies and {
      cur.pubd == 2, not(cur.swapped), cur.seen == 1, cur.watermark == cur.iserial, cur.watermark > cur.prior,
    },
    (cur.kind == "recover" and cur.out == "Settled") implies and {
      cur.pubd == 2, not(cur.swapped), cur.seen == 1, cur.watermark >= cur.iserial,
    },
    (cur.kind == "recover" and cur.out != "Advance") implies cur.watermark == cur.prior,
    // A retry never lowers the watermark and never installs a second time.
    cur.kind == "retry" implies cur.watermark >= cur.prior,
    (cur.kind == "retry" and cur.out == "None") implies not(cur.had),
    // A confirmed recovery leaves the plugin installed, and a resolved retry of
    // an installed plugin is a duplicate.
    (cur.kind == "recover" and (cur.out == "Advance" or cur.out == "Settled")) implies cur.installed,
    (cur.kind == "retry" and cur.had and cur.out != "Unresolved") implies cur.out == "Installed",
    (cur.kind == "retry" and cur.out == "Unresolved") implies and {
      cur.intent, cur.watermark == cur.prior,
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
  run stage_only_run = init.then(doBegin(1, 3)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Abandoned", cur.watermark == 0, safe })
  run second_recovery_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doRecover(1, 0, 1))
    .then(doRecover(1, 0, 1)).expect(and { cur.out == "Settled", cur.watermark == 3, safe })
    .then(doRecover(1, 1, 1)).then(doRecover(1, 1, 1)).expect(and { cur.out == "NoIntent", safe })
  run unsynced_run = init.then(doBegin(1, 2)).then(doPublish(0)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Blocked", cur.watermark == 0 })
    .then(doSync).then(doRecover(1, 1, 1)).expect(and { cur.out == "Advance", cur.watermark == 2, safe })
  run lost_run = init.then(doBegin(2, 2)).then(doPublish(0)).then(doLose).then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Abandoned", cur.watermark == 0, safe })
  run swapped_run = init.then(doBegin(1, 2)).then(doPublish(1)).then(doSwap).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 0, cur.intent, safe })
  run scope_run = init.then(doBegin(2, 3)).then(doPublish(1)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 0 })
    .then(doRecover(2, 1, 1)).expect(and { cur.out == "Advance", cur.watermark == 3, safe })
  run unread_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doRecover(1, 1, 0))
    .expect(and { cur.out == "Blocked", cur.watermark == 0, cur.intent, safe })
  run committed_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doCommit).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Settled", cur.watermark == 3, safe })
  run user_registry_run = init.then(doBegin(1, 3)).then(doPublish(1))
    .then(doIdentify(2)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 0, cur.intent, safe })
    .then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 0, cur.intent, safe })
  run user_registry_covered_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doCommit)
    .then(doIdentify(2)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
    .then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
  run user_archive_covered_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doCommit)
    .then(doIdentify(3)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
    .then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
  run user_unidentified_covered_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doCommit)
    .then(doIdentify(0)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Blocked", cur.watermark == 3, cur.intent, safe })
    .then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Blocked", cur.watermark == 3, cur.intent, safe })
  run project_registry_covered_run = init.then(doBegin(2, 3)).then(doPublish(1)).then(doCommit)
    .then(doIdentify(2)).then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
    .then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
  run project_archive_run = init.then(doBegin(2, 3)).then(doPublish(1))
    .then(doIdentify(3)).then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 0, cur.intent, safe })
    .then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 0, cur.intent, safe })
  run project_archive_covered_run = init.then(doBegin(2, 3)).then(doPublish(1)).then(doCommit)
    .then(doIdentify(3)).then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
    .then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Mismatch", cur.watermark == 3, cur.intent, safe })
  run retry_published_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doRetry(3))
    .expect(and { cur.out == "Installed", cur.watermark == 3, not(cur.intent), safe })
    .then(doRetry(3)).expect(and { cur.out == "Installed", cur.watermark == 3, safe })
  run recovered_retry_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Advance", cur.installed, not(cur.intent), safe })
    .then(doRetry(3)).expect(and { cur.out == "Installed", cur.watermark == 3, not(cur.intent), safe })
    .then(doRetry(3)).expect(and { cur.out == "Installed", cur.watermark == 3, not(cur.intent), safe })
  run covered_retry_run = init.then(doBegin(2, 3)).then(doPublish(1)).then(doCommit).then(doRecover(2, 0, 1))
    .expect(and { cur.out == "Settled", cur.installed, cur.intent, safe })
    .then(doRetry(3)).expect(and { cur.out == "Installed", cur.watermark == 3, not(cur.intent), safe })
  run removed_reacquire_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doRecover(1, 1, 1))
    .then(doRemove).then(doRetry(3))
    .expect(and { cur.out == "None", cur.installed, cur.watermark == 3, safe })
  run removed_pending_run = init.then(doBegin(1, 3)).then(doPublish(1)).then(doRemove).then(doRecover(1, 1, 1))
    .expect(and { cur.out == "Abandoned", not(cur.installed), cur.watermark == 0, safe })
  run retry_unpublished_run = init.then(doBegin(2, 3)).then(doRetry(3))
    .expect(and { cur.out == "None", cur.installed, cur.watermark == 3, safe })
    .then(doRetry(3)).expect(and { cur.out == "Installed", safe })
  run intervening_writer_run = init.then(doBegin(1, 2)).then(doPublish(0)).then(doLose)
    .then(doIntervene(5)).then(doRetry(2))
    .expect(and { cur.out == "Serial_Rollback", cur.watermark == 5, not(cur.installed), safe })
  run unresolved_retry_run = init.then(doBegin(1, 2)).then(doPublish(0)).then(doRetry(3))
    .expect(and { cur.out == "Unresolved", cur.watermark == 0, cur.intent, not(cur.installed), safe })
  run project_unidentified_run = init.then(doBegin(2, 3)).then(doPublish(1))
    .then(doIdentify(0)).then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Blocked", cur.watermark == 0, cur.intent, safe })
    .then(doRecover(2, 1, 1))
    .expect(and { cur.out == "Blocked", cur.watermark == 0, cur.intent, safe })
}
