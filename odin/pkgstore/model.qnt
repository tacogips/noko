// Independent model of the local package store. It never reads the
// implementation. odin/pkgstore/replay drives the public pkgstore decisions
// with each action input and compares every state and result field.
//
// lockDigest names the committed lockfile content. synced is the digest the
// database holds, 0 when the store was never synced.
module model {
  type Store = {
    lockValid: bool, pending: bool, installed: bool,
    lockDigest: int, synced: int, generation: int, writes: int
  }
  type Input = {
    op: str, overwrite: bool, dryRun: bool, deps: bool,
    dependents: bool, pin: bool, rows: bool
  }
  type Result = { outcome: str, reason: str, priorGeneration: int, priorDigest: int, priorSynced: int, priorWrites: int }

  pure val blank: Store = {
    lockValid: true, pending: false, installed: false,
    lockDigest: 1, synced: 0, generation: 0, writes: 0
  }

  var cur: Store
  var inp: Input
  var res: Result

  pure def mk(op: str, overwrite: bool, dryRun: bool, deps: bool, dependents: bool, pin: bool, rows: bool): Input =
    { op: op, overwrite: overwrite, dryRun: dryRun, deps: deps, dependents: dependents, pin: pin, rows: rows }
  pure def plain(op: str): Input = mk(op, false, false, true, false, true, true)

  pure def isEnvironment(op: str): bool = op == "corrupt" or op == "interrupt" or op == "repair"

  pure def verdict(outcome: str, reason: str): { outcome: str, reason: str } = { outcome: outcome, reason: reason }

  pure def judge(s: Store, a: Input): { outcome: str, reason: str } =
    if (a.op == "tempRun") verdict("Admitted", "None")
    else if (not(s.lockValid)) verdict("Refused", "Invalid_Lock")
    else if (s.pending) verdict("Refused", "Pending_Transaction")
    else if (a.op == "install")
      (if (not(a.deps)) verdict("Refused", "Missing_Dependency")
       else if (s.installed and not(a.overwrite)) verdict("Refused", "Already_Installed")
       else verdict("Committed", "None"))
    else if (a.op == "ci")
      (if (not(s.installed)) verdict("Refused", "Not_Installed")
       else if (not(a.pin)) verdict("Refused", "Stale_Pin")
       else verdict("Committed", "None"))
    else if (a.op == "update")
      (if (not(s.installed)) verdict("Refused", "Not_Installed")
       else if (not(a.deps)) verdict("Refused", "Missing_Dependency")
       else if (a.dryRun) verdict("Planned", "None")
       else verdict("Committed", "None"))
    else if (a.op == "remove")
      (if (not(s.installed)) verdict("Refused", "Not_Installed")
       else if (a.dependents) verdict("Refused", "Has_Dependents")
       else verdict("Committed", "None"))
    else if (a.op == "checkout")
      (if (not(s.installed)) verdict("Refused", "Not_Installed")
       else if (not(a.pin)) verdict("Refused", "Stale_Pin")
       else verdict("Admitted", "None"))
    else if (a.op == "sync")
      (if (not(a.pin)) verdict("Refused", "Stale_Pin")
       else if (s.synced == s.lockDigest and a.rows) verdict("Unchanged", "None")
       else verdict("Committed", "None"))
    else
      (if (not(s.installed)) verdict("Refused", "Not_Installed")
       else if (s.synced != s.lockDigest) verdict("Refused", "Unsynced")
       else verdict("Admitted", "None"))

  pure def effect(s: Store, op: str, outcome: str): Store =
    if (outcome != "Committed") s
    else if (op == "install") { ...s, installed: true, lockDigest: s.lockDigest + 1, writes: s.writes + 1 }
    else if (op == "update") { ...s, lockDigest: s.lockDigest + 1, writes: s.writes + 1 }
    else if (op == "remove") { ...s, installed: false, lockDigest: s.lockDigest + 1, writes: s.writes + 1 }
    else if (op == "sync") { ...s, synced: s.lockDigest, generation: s.generation + 1, writes: s.writes + 1 }
    else { ...s, writes: s.writes + 1 }

  pure def environment(s: Store, op: str): Store =
    if (op == "corrupt") { ...s, lockValid: false }
    else if (op == "interrupt") { ...s, pending: true }
    else { ...s, lockValid: true, pending: false }

  action act(a: Input): bool = {
    val d = if (isEnvironment(a.op)) verdict("None", "None") else judge(cur, a)
    all {
      cur' = if (isEnvironment(a.op)) environment(cur, a.op) else effect(cur, a.op, d.outcome),
      inp' = a,
      res' = {
        outcome: d.outcome, reason: d.reason, priorGeneration: cur.generation,
        priorDigest: cur.lockDigest, priorSynced: cur.synced, priorWrites: cur.writes
      },
    }
  }

  action init = all {
    cur' = blank,
    inp' = plain("init_state"),
    res' = { outcome: "None", reason: "None", priorGeneration: 0, priorDigest: 1, priorSynced: 0, priorWrites: 0 },
  }

  action step = {
    nondet op = oneOf(Set("install", "ci", "update", "remove", "checkout", "sync", "run", "tempRun", "corrupt", "interrupt", "repair"))
    nondet overwrite = oneOf(Set(true, false))
    nondet dryRun = oneOf(Set(true, false))
    nondet deps = oneOf(Set(true, false))
    nondet dependents = oneOf(Set(true, false))
    nondet pin = oneOf(Set(true, false))
    nondet rows = oneOf(Set(true, false))
    act(mk(op, overwrite, dryRun, deps, dependents, pin, rows))
  }

  val inv = and {
    cur.generation >= res.priorGeneration,
    res.outcome == "Refused" implies and {
      cur.lockDigest == res.priorDigest, cur.synced == res.priorSynced,
      cur.generation == res.priorGeneration, cur.writes == res.priorWrites,
    },
    (inp.op == "checkout" or inp.op == "tempRun") implies cur.writes == res.priorWrites,
    (inp.op == "ci" or inp.op == "sync" or inp.op == "checkout") and not(inp.pin) implies res.outcome == "Refused",
    inp.op == "run" and res.outcome == "Admitted" implies cur.synced == cur.lockDigest,
    inp.op == "sync" and res.outcome == "Committed" implies cur.synced == cur.lockDigest,
  }

  run installTest = init
    .then(act(plain("install")))
    .expect(res.outcome == "Committed" and cur.installed and cur.lockDigest == 2)
  run overwriteTest = init
    .then(act(plain("install"))).then(act(plain("install")))
    .expect(res.reason == "Already_Installed" and cur.writes == 1)
    .then(act(mk("install", true, false, true, false, true, true)))
    .expect(res.outcome == "Committed" and cur.writes == 2)
  run missingDependencyTest = init
    .then(act(mk("install", false, false, false, false, true, true)))
    .expect(res.reason == "Missing_Dependency" and cur.writes == 0)
  run ciTest = init
    .then(act(plain("install"))).then(act(plain("ci")))
    .expect(res.outcome == "Committed" and cur.lockDigest == 2)
  run stalePinTest = init
    .then(act(plain("install"))).then(act(mk("ci", false, false, true, false, false, true)))
    .expect(res.reason == "Stale_Pin" and cur.writes == 1)
  run corruptedTest = init
    .then(act(plain("install"))).then(act(plain("corrupt"))).then(act(plain("sync")))
    .expect(res.reason == "Invalid_Lock" and cur.synced == 0)
    .then(act(plain("repair"))).then(act(plain("interrupt"))).then(act(plain("remove")))
    .expect(res.reason == "Pending_Transaction" and cur.installed)
  run updateTest = init
    .then(act(plain("install"))).then(act(mk("update", false, true, true, false, true, true)))
    .expect(res.outcome == "Planned" and cur.lockDigest == 2)
    .then(act(plain("update")))
    .expect(res.outcome == "Committed" and cur.lockDigest == 3)
  run removeTest = init
    .then(act(plain("install"))).then(act(mk("remove", false, false, true, true, true, true)))
    .expect(res.reason == "Has_Dependents")
    .then(act(plain("remove")))
    .expect(res.outcome == "Committed" and not(cur.installed))
    .then(act(plain("remove")))
    .expect(res.reason == "Not_Installed")
  run checkoutTest = init
    .then(act(plain("install"))).then(act(plain("checkout")))
    .expect(res.outcome == "Admitted" and cur.writes == 1)
  run syncTest = init
    .then(act(plain("install"))).then(act(plain("sync")))
    .expect(res.outcome == "Committed" and cur.generation == 1)
    .then(act(plain("sync")))
    .expect(res.outcome == "Unchanged" and cur.generation == 1)
    .then(act(mk("sync", false, false, true, false, true, false)))
    .expect(res.outcome == "Committed" and cur.generation == 2)
  run unsyncedTest = init
    .then(act(plain("install"))).then(act(plain("run")))
    .expect(res.reason == "Unsynced")
  run syncedRunTest = init
    .then(act(plain("install"))).then(act(plain("sync"))).then(act(plain("run")))
    .expect(res.outcome == "Admitted")
    .then(act(plain("update"))).then(act(plain("run")))
    .expect(res.reason == "Unsynced")
  run tempRunTest = init
    .then(act(plain("corrupt"))).then(act(plain("tempRun")))
    .expect(res.outcome == "Admitted" and cur.writes == 0)
}
