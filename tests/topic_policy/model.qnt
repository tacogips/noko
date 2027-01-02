// Independent model of repository topic policy for one topic of one MainBot.
// It never reads the implementation. tests/topic_policy/replay drives the public
// production decisions with each recorded input and compares every field.
//
// Kind: 0 legacy local, 1 General, 2 project, 3 repository.
// Root: 0 absent, 1 present. Mode: 0 absent, 1 bundle, 2 presynced.
// Sync request: 0 omitted, 1 bundle, 2 presynced, 3 remote-ref.
// Lists: 0 defaults, 1 local only, 2 named tag, node node-a and workflow.
// Life: 0 Active, 1 Paused, 4 Archived.
// Placement is observed for a remote node-a without and with the exact
// checkout capability.
module topicpolicy {
  type Receipt = { req:int, rev:int }
  type State = { present:bool, kind:int, root:int, mode:int, lists:int, life:int, rev:int,
                 events:List[str], receipts:List[Receipt], cold:str, warm:str }
  type Input = { op:str, kind:int, root:int, sync:int, lists:int, key:int, req:int }
  type Out = { s:State, st:str }

  pure val blank: State = { present:false, kind:0, root:0, mode:0, lists:0, life:0, rev:0,
                            events:List(), receipts:List(), cold:"", warm:"" }
  pure val noInput: Input = { op:"init", kind:0, root:0, sync:0, lists:0, key:0, req:0 }

  var cur: State
  var inp: Input
  var status: str

  pure def mk(op: str, kind: int, root: int, sync: int, lists: int, key: int, req: int): Input =
    { op:op, kind:kind, root:root, sync:sync, lists:lists, key:key, req:req }

  pure def ok(s: State): Out = { s:s, st:"Ok" }
  pure def refuse(s: State, why: str): Out = { s:s, st:why }

  pure def placed(s: State, warm: bool): str =
    if (not(s.present)) ""
    else if (s.lists == 1) "Node_Excluded"
    else if (s.kind == 3 and s.mode == 2 and not(warm)) "Checkout_Missing"
    else "Unsupported_Remote"
  pure def observed(s: State): State = { ...s, cold:placed(s, false), warm:placed(s, true) }

  pure def modeOf(sync: int): int = if (sync == 2) 2 else 1

  pure def doCreate(s: State, a: Input): Out =
    if (a.sync == 3) refuse(s, "Remote_Ref_Unsupported")
    else if (a.kind != 3 and a.sync != 0) refuse(s, "Not_Repository")
    else if ((a.kind == 3 and a.root == 0) or (a.kind <= 1 and a.root != 0)) refuse(s, "Invalid")
    else if (s.present) refuse(s, "Duplicate")
    else ok({ ...s, present:true, kind:a.kind, root:a.root, mode:if (a.kind == 3) modeOf(a.sync) else 0,
              lists:a.lists, rev:1, events:List("Created") })

  pure def doReplace(s: State, a: Input): Out =
    if (s.life == 4) refuse(s, "Illegal_Transition")
    else if (a.sync == 3) refuse(s, "Remote_Ref_Unsupported")
    else if (a.sync != 0 and s.kind != 3) refuse(s, "Not_Repository")
    else {
      val mode = if (a.sync == 0) s.mode else modeOf(a.sync)
      if (mode == s.mode and a.lists == s.lists) refuse(s, "No_Op")
      else ok({ ...s, mode:mode, lists:a.lists, rev:s.rev + 1, events:s.events.append("Policy_Set") })
    }

  pure def doAdmit(s: State, a: Input): Out = {
    val seen = s.receipts.select(r => r.req == a.req)
    if (s.life != 0) refuse(s, "Not_Active")
    else if (seen.length() > 0) {
      if (seen[0].rev == a.key) ok(s) else refuse(s, "Conflict")
    }
    else ok({ ...s, receipts:s.receipts.append({ req:a.req, rev:a.key }), events:s.events.append("Admitted") })
  }

  pure def exec(s: State, a: Input): Out =
    if (a.op == "create") doCreate(s, a)
    else if (not(s.present)) refuse(s, "Missing")
    else if (a.key != s.rev) refuse(s, "Stale")
    else if (a.op == "replace") doReplace(s, a)
    else if (a.op == "admit") doAdmit(s, a)
    else if (a.op == "pause") {
      if (s.life != 0) refuse(s, "Illegal_Transition")
      else ok({ ...s, life:1, rev:s.rev + 1, events:s.events.append("Paused") })
    }
    else {
      if (s.life == 4) refuse(s, "Illegal_Transition")
      else ok({ ...s, life:4, rev:s.rev + 1, events:s.events.append("Archived") })
    }

  action init = all { cur' = blank, inp' = noInput, status' = "Ok" }
  action act(a: Input): bool = {
    val d = exec(cur, a)
    all { cur' = observed(d.s), inp' = a, status' = d.st }
  }

  action step = {
    nondet pick = 0.to(9).oneOf()
    nondet kind = 0.to(3).oneOf()
    nondet root = 0.to(1).oneOf()
    nondet sync = 0.to(3).oneOf()
    nondet lists = 0.to(2).oneOf()
    nondet noise = 0.to(7).oneOf()
    nondet req = 1.to(2).oneOf()
    val op = if (not(cur.present) and pick < 7) "create" else if (pick < 5) "replace"
      else if (pick < 8) "admit" else if (pick == 8) "pause" else "archive"
    // Mostly observed keys. A create always carries zero.
    val key = if (op == "create") 0 else if (noise == 0 and cur.rev > 1) cur.rev - 1 else cur.rev
    val fit = if (op == "create" and noise > 1) (if (kind == 3) 1 else 0) else root
    act(mk(op, kind, fit, sync, lists, key, req))
  }

  val safe = and {
    (cur.kind == 3) == (cur.mode != 0),
    cur.kind != 3 or cur.root == 1,
    cur.receipts.foldl(true, (b, r) => b and r.rev <= cur.rev),
    cur.events.length() == cur.rev + cur.events.select(e => e == "Admitted").length()
  }

  action repoBundle = init.then(act(mk("create", 3, 1, 0, 0, 0, 0)))
  action repoWarm = init.then(act(mk("create", 3, 1, 2, 0, 0, 0)))

  run modes_run = repoBundle.expect(safe and cur.mode == 1)
    .then(act(mk("replace", 0, 0, 2, 0, 1, 0))).expect(safe and status == "Ok" and cur.mode == 2 and cur.cold == "Checkout_Missing")
    .then(act(mk("replace", 0, 0, 1, 0, 2, 0))).expect(safe and status == "Ok" and cur.mode == 1 and cur.cold == "Unsupported_Remote")
  run retention_run = repoWarm.expect(safe and cur.mode == 2)
    .then(act(mk("replace", 0, 0, 0, 2, 1, 0))).expect(safe and status == "Ok" and cur.mode == 2 and cur.kind == 3 and cur.root == 1)
  run reset_run = repoWarm.then(act(mk("admit", 0, 0, 0, 0, 1, 1)))
    .then(act(mk("replace", 0, 0, 0, 1, 1, 0))).expect(safe and cur.warm == "Node_Excluded")
    .then(act(mk("replace", 0, 0, 0, 0, 2, 0))).expect(safe and status == "Ok" and cur.lists == 0 and cur.mode == 2 and cur.rev == 3)
    .then(act(mk("admit", 0, 0, 0, 0, 1, 1))).expect(safe and status == "Stale")
  run incompatible_run = init.then(act(mk("create", 2, 0, 1, 0, 0, 0))).expect(safe and status == "Not_Repository" and not(cur.present))
    .then(act(mk("create", 1, 0, 0, 0, 0, 0)))
    .then(act(mk("replace", 0, 0, 1, 2, 1, 0))).expect(safe and status == "Not_Repository" and cur.lists == 0 and cur.rev == 1)
    .then(act(mk("replace", 0, 0, 0, 2, 1, 0))).expect(safe and status == "Ok" and cur.mode == 0)
  run legacy_run = init.then(act(mk("create", 0, 0, 0, 0, 0, 0)))
    .then(act(mk("replace", 0, 0, 2, 1, 1, 0))).expect(safe and status == "Not_Repository" and cur.rev == 1)
  run remote_run = init.then(act(mk("create", 3, 1, 3, 0, 0, 0))).expect(safe and status == "Remote_Ref_Unsupported" and not(cur.present))
    .then(act(mk("create", 3, 1, 0, 0, 0, 0)))
    .then(act(mk("replace", 0, 0, 3, 2, 1, 0))).expect(safe and status == "Remote_Ref_Unsupported" and cur.rev == 1 and cur.lists == 0)
  run stale_run = repoBundle.then(act(mk("replace", 0, 0, 2, 0, 1, 0)))
    .then(act(mk("replace", 0, 0, 1, 2, 1, 0))).expect(safe and status == "Stale" and cur.mode == 2 and cur.rev == 2)
    .then(act(mk("replace", 0, 0, 0, 0, 2, 0))).expect(safe and status == "No_Op")
  run admit_before_edit_run = repoBundle.then(act(mk("admit", 0, 0, 0, 0, 1, 1))).expect(safe and status == "Ok")
    .then(act(mk("replace", 0, 0, 2, 0, 1, 0)))
    .then(act(mk("replace", 0, 0, 1, 0, 2, 0))).expect(safe and cur.mode == 1 and cur.receipts[0].rev != cur.rev)
    .then(act(mk("admit", 0, 0, 0, 0, 3, 1))).expect(safe and status == "Conflict")
  run edit_before_admit_run = repoBundle.then(act(mk("replace", 0, 0, 2, 0, 1, 0)))
    .then(act(mk("admit", 0, 0, 0, 0, 1, 1))).expect(safe and status == "Stale" and cur.receipts.length() == 0)
  run lifecycle_run = repoWarm.then(act(mk("pause", 0, 0, 0, 0, 1, 0)))
    .then(act(mk("replace", 0, 0, 1, 0, 2, 0))).expect(safe and status == "Ok" and cur.life == 1)
    .then(act(mk("archive", 0, 0, 0, 0, 3, 0)))
    .then(act(mk("replace", 0, 0, 2, 0, 4, 0))).expect(safe and status == "Illegal_Transition" and cur.mode == 1)
  run invalid_run = init.then(act(mk("create", 3, 0, 0, 0, 0, 0))).expect(safe and status == "Invalid")
    .then(act(mk("replace", 0, 0, 0, 0, 0, 0))).expect(safe and status == "Missing")
    .then(act(mk("create", 2, 1, 0, 0, 0, 0))).expect(safe and status == "Ok" and cur.root == 1)
}
