// Independent finite model of the R5 task handover for one task. It never reads
// the implementation. The replay in tests/workhandover/model signs real requests
// with ephemeral keys against fresh private stores and compares every field of
// `cur` against facts re-read from the files through fresh handles.
//
// Keys are model names. 1 is the owner key of the first assignment, 2 to 5 are
// other keys, 0 is the absent key. Versions, revisions and edit versions are
// relative to the store after setup. Phase numbers are 0 unmanaged, 1 active,
// 2 pending review, 3 returned, 4 accepted. Log positions count from one.
//
// Every input flag names one fence that the replay breaks after signing or
// before signing, so each refusal reason has a driving input. The model orders
// the refusals as the production decision does.
module handover {
  type Mt = { bound:bool, owner:int, worker:int, reviewer:int, gen:int, att:int, nextAtt:int,
    phase:int, log:int, head:int, deliv:int, finding:int, acc:int, accBy:int, accDeliv:int }
  type State = { ver:int, rev:int, edit:int, ts:str, ext:int, m:Mt }
  type Input = { op:str, actor:int, worker:int, reviewer:int, sver:int, ssig:int, sscope:int,
    sstore:int, srev:int, sgen:int, satt:int, shead:int, sref:int, sfind:int, pay:bool, fnd:bool }
  type Out = { s:State, st:str }

  pure val m0: Mt = { bound:false, owner:0, worker:0, reviewer:0, gen:0, att:0, nextAtt:1,
    phase:0, log:0, head:0, deliv:0, finding:0, acc:0, accBy:0, accDeliv:0 }
  pure val blank: State = { ver:0, rev:0, edit:0, ts:"Todo", ext:0, m:m0 }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, actor: int, worker: int, reviewer: int): Input =
    { op:op, actor:actor, worker:worker, reviewer:reviewer, sver:0, ssig:0, sscope:0,
      sstore:0, srev:0, sgen:0, satt:0, shead:0, sref:0, sfind:0, pay:true, fnd:true }

  pure def tsOf(phase: int): str =
    if (phase == 1) "In_Progress" else if (phase == 2) "Pending_Review"
    else if (phase == 4) "Done" else "Todo"

  pure def keysOk(o: int, w: int, r: int): bool =
    w != 0 and r != 0 and o != w and o != r and w != r

  // ---- refusal order -------------------------------------------------------

  pure def fenceStale(a: Input): str =
    if (a.sgen == 1) "Stale_Generation"
    else if (a.satt == 1) "Stale_Attempt"
    else if (a.shead == 1) "Stale_History"
    else "Ok"

  pure def dAssign(m: Mt, a: Input): str =
    if (m.bound) "Illegal_Transition"
    else if (a.sgen + a.satt + a.shead > 0) "Stale_Generation"
    else if (not(keysOk(a.actor, a.worker, a.reviewer))) "Not_Authorized"
    else "Ok"

  pure def dDeliver(m: Mt, a: Input): str =
    if (a.actor != m.worker) "Not_Authorized"
    else if (m.phase != 1) "Illegal_Transition"
    else if (not(a.pay)) "Bad_Evidence"
    else "Ok"

  pure def dReject(m: Mt, a: Input): str =
    if (a.actor != m.reviewer) "Not_Authorized"
    else if (m.phase != 2) "Illegal_Transition"
    else if (a.sref == 1) "Bad_Evidence"
    else if (not(a.fnd)) "Invalid_Text"
    else "Ok"

  pure def dRetry(m: Mt, a: Input): str =
    if (a.actor != m.worker) "Not_Authorized"
    else if (m.phase != 3) "Illegal_Transition"
    else if (a.sfind == 1) "Stale_History"
    else "Ok"

  pure def dSupersede(m: Mt, a: Input): str =
    if (a.actor != m.owner) "Not_Authorized"
    else if (m.phase == 4) "Illegal_Transition"
    else if (not(keysOk(m.owner, a.worker, a.reviewer))) "Not_Authorized"
    else "Ok"

  pure def dAccept(m: Mt, a: Input): str =
    if (a.actor != m.reviewer) "Not_Authorized"
    else if (m.phase != 2) "Illegal_Transition"
    else if (a.sref == 1) "Bad_Evidence"
    else "Ok"

  pure def dReopen(m: Mt, a: Input): str =
    if (a.actor != m.owner) "Not_Authorized"
    else if (m.phase != 4) "Illegal_Transition"
    else if (not(keysOk(m.owner, a.worker, a.reviewer))) "Not_Authorized"
    else "Ok"

  pure def dMachine(m: Mt, a: Input): str =
    if (a.op == "assign") dAssign(m, a)
    else if (not(m.bound)) "Illegal_Transition"
    else if (fenceStale(a) != "Ok") fenceStale(a)
    else if (a.op == "deliver") dDeliver(m, a)
    else if (a.op == "reject") dReject(m, a)
    else if (a.op == "retry") dRetry(m, a)
    else if (a.op == "supersede") dSupersede(m, a)
    else if (a.op == "accept") dAccept(m, a)
    else dReopen(m, a)

  // Outer version, signature, scope and store identity come first, then the
  // task revision, then the per-task machine.
  pure def gate(s: State, a: Input): str =
    if (a.sver == 1) "Stale_Version"
    else if (a.ssig == 1) "Bad_Signature"
    else if (a.sver == 2) "Stale_Version"
    else if (a.sscope == 1) "Scope_Mismatch"
    else if (a.sstore == 1) "Foreign_Store"
    else if (not(s.m.bound) and a.op != "assign") "Illegal_Transition"
    else if (a.sstore == 2) "Foreign_Store"
    else if (a.srev == 1) "Stale_Revision"
    else dMachine(s.m, a)

  // ---- success -------------------------------------------------------------

  pure def commitMt(m: Mt, a: Input): Mt = {
    val n = m.log + 1
    val fresh = { ...m, gen:m.gen + 1, att:m.nextAtt, nextAtt:m.nextAtt + 1, phase:1, deliv:0,
      finding:0, acc:0, accBy:0, accDeliv:0, log:n, head:n }
    if (a.op == "assign")
      { ...m0, bound:true, owner:a.actor, worker:a.worker, reviewer:a.reviewer, gen:1, att:m.nextAtt,
        nextAtt:m.nextAtt + 1, phase:1, log:n, head:n }
    else if (a.op == "deliver") { ...m, phase:2, deliv:n, log:n, head:n }
    else if (a.op == "reject") { ...m, phase:3, finding:n, log:n, head:n }
    else if (a.op == "retry") fresh
    else if (a.op == "accept") { ...m, phase:4, acc:m.acc + 1, accBy:a.actor, accDeliv:m.deliv, log:n, head:n }
    else { ...fresh, worker:a.worker, reviewer:a.reviewer }
  }

  pure def commit(s: State, a: Input): State = {
    val nm = commitMt(s.m, a)
    { ...s, ver:s.ver + 1, rev:s.rev + 1, edit:s.ver + 1, ts:tsOf(nm.phase), m:nm }
  }

  pure def advance(s: State, a: Input): Out =
    if (a.op == "restart") ({ s:s, st:"Ok" })
    else if (a.op == "retitle")
      (if (s.m.bound) { s:s, st:"Managed_Task" }
       else { s:{ ...s, ver:s.ver + 1, rev:s.rev + 1, edit:s.ver + 1, ext:s.ext + 1 }, st:"Ok" })
    else {
      val why = gate(s, a)
      if (why == "Ok") { s:commit(s, a), st:"Ok" } else { s:s, st:why }
    }

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0), status' = "Ok"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  // ---- random walk ---------------------------------------------------------

  pure val ops = List("assign", "deliver", "reject", "retry", "supersede", "accept", "reopen", "restart", "retitle")
  pure val ws = List(2, 4, 3, 5, 2, 0)
  pure val rs = List(3, 5, 4, 2, 2, 3)

  pure def natural(s: State, k: int, ri: int): str =
    if (s.m.phase == 0) "assign"
    else if (s.m.phase == 1) (if (k == 5) "supersede" else "deliver")
    else if (s.m.phase == 2) (if (k == 5) "supersede" else if (k % 2 == 0) "accept" else "reject")
    else if (s.m.phase == 3) (if (k == 5) "supersede" else "retry")
    else "reopen"

  pure def properActor(s: State, op: str, who: int): int = {
    val x = if (op == "assign" or op == "supersede" or op == "reopen") (if (op == "assign") 1 else s.m.owner)
      else if (op == "deliver" or op == "retry") s.m.worker
      else s.m.reviewer
    if (x == 0) who else x
  }

  action step = {
    nondet k = 0.to(9).oneOf()
    nondet ri = 0.to(8).oneOf()
    nondet who = 1.to(5).oneOf()
    nondet ab = 0.to(5).oneOf()
    nondet pi = 0.to(9).oneOf()
    nondet noise = 0.to(59).oneOf()
    val op = if (k < 6) natural(cur, k, ri) else ops[ri]
    val actor = if (ab < 5) properActor(cur, op, who) else who
    val px = if (pi < 8) pi % 4 else pi - 4
    val base = mk(op, actor, ws[px], rs[px])
    val flagged = if (op == "retitle" or op == "restart") base
      else if (noise == 0) { ...base, sver:1 }
      else if (noise == 1) { ...base, sver:2 }
      else if (noise == 2) { ...base, ssig:1 }
      else if (noise == 3) { ...base, sscope:1 }
      else if (noise == 4) { ...base, sstore:1 }
      else if (noise == 5) { ...base, sstore:2 }
      else if (noise == 6) { ...base, srev:1 }
      else if (noise == 7) { ...base, sgen:1 }
      else if (noise == 8) { ...base, satt:1 }
      else if (noise == 9) { ...base, shead:1 }
      else if (noise == 10) { ...base, sref:1 }
      else if (noise == 11) { ...base, sfind:1 }
      else if (noise == 12) { ...base, pay:false }
      else if (noise == 13) { ...base, fnd:false }
      else base
    act(flagged)
  }

  // ---- invariants ----------------------------------------------------------

  // Done needs exactly one accepting review of the current generation and
  // attempt, by the designated reviewer, over the current delivery.
  pure def doneOk(s: State): bool =
    s.ts == "Done" implies and {
      s.m.phase == 4, s.m.acc == 1, s.m.accBy == s.m.reviewer,
      s.m.deliv != 0, s.m.accDeliv == s.m.deliv
    }

  pure def tableOk(s: State): bool = and {
    s.m.bound == (s.m.phase != 0),
    s.ts == tsOf(s.m.phase),
    doneOk(s),
    (s.m.phase != 4) implies (s.m.acc == 0),
    (s.m.phase >= 2) implies (s.m.deliv != 0),
    (s.m.phase <= 1) implies (s.m.deliv == 0),
    s.m.bound implies and {
      keysOk(s.m.owner, s.m.worker, s.m.reviewer),
      s.m.gen >= 1, s.m.att >= 1, s.m.att < s.m.nextAtt, s.m.head == s.m.log
    },
    s.ver == s.m.log + s.ext, s.rev == s.ver, s.edit == s.ver
  }

  val moved: bool = status == "Ok" and inp.op != "restart" and inp.op != "init"

  val stepOk: bool = and {
    // A refusal, a restart and init change nothing.
    not(moved) implies cur == prev,
    // A success advances version and revision once and sets the edit version.
    (moved and inp.op != "retitle") implies and {
      cur.ver == prev.ver + 1, cur.rev == prev.rev + 1, cur.edit == cur.ver, cur.m.log == prev.m.log + 1
    },
    prev.m.bound implies cur.m.owner == prev.m.owner,
    cur.m.gen >= prev.m.gen, cur.m.nextAtt >= prev.m.nextAtt,
    // A new generation always takes a never used attempt.
    (cur.m.gen > prev.m.gen and prev.m.bound) implies cur.m.att == prev.m.nextAtt,
    // A rejection returns to the same worker with the attempt retired.
    (moved and inp.op == "reject") implies and {
      cur.m.worker == prev.m.worker, cur.m.reviewer == prev.m.reviewer, cur.m.gen == prev.m.gen
    },
    // A retry keeps both roles.
    (moved and inp.op == "retry") implies and {
      cur.m.worker == prev.m.worker, cur.m.reviewer == prev.m.reviewer
    },
    // A generic edit of a managed task never succeeds.
    (inp.op == "retitle" and prev.m.bound) implies status == "Managed_Task"
  }

  val safe = and { tableOk(cur), stepOk }

  // ---- named witnesses -----------------------------------------------------

  action assigned = init.then(act(mk("assign", 1, 2, 3)))
  action delivered = assigned.then(act(mk("deliver", 2, 0, 0)))
  action returned = delivered.then(act(mk("reject", 3, 0, 0)))
  action retried = returned.then(act(mk("retry", 2, 0, 0)))
  action accepted = retried.then(act(mk("deliver", 2, 0, 0))).then(act(mk("accept", 3, 0, 0)))

  run full_run = accepted.then(act(mk("reopen", 1, 4, 5)))
    .expect(safe and status == "Ok" and cur.m.gen == 3 and cur.m.att == 3 and cur.m.phase == 1
      and cur.m.log == 7 and cur.m.worker == 4 and cur.ts == "In_Progress" and cur.ver == 7)

  run accept_run = accepted
    .expect(safe and status == "Ok" and cur.ts == "Done" and cur.m.acc == 1 and cur.m.gen == 2 and cur.m.att == 2)

  run reject_run = returned
    .expect(safe and status == "Ok" and cur.ts == "Todo" and cur.m.phase == 3 and cur.m.worker == 2 and cur.m.att == 1)
    .then(act(mk("retry", 2, 0, 0)))
    .expect(safe and status == "Ok" and cur.m.gen == 2 and cur.m.att == 2 and cur.m.reviewer == 3)

  run supersede_run = delivered.then(act(mk("supersede", 1, 4, 5)))
    .expect(safe and status == "Ok" and cur.m.gen == 2 and cur.m.att == 2 and cur.m.worker == 4
      and cur.m.deliv == 0 and cur.ts == "In_Progress")
    .then(act({ ...mk("accept", 3, 0, 0), sgen:1 })).expect(safe and status == "Stale_Generation")
    .then(act({ ...mk("accept", 3, 0, 0), satt:1 })).expect(safe and status == "Stale_Attempt")
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("deliver", 2, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("deliver", 4, 0, 0))).expect(safe and status == "Ok")
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("accept", 5, 0, 0))).expect(safe and status == "Ok" and cur.ts == "Done" and cur.m.accBy == 5)

  run supersede_old_review_run = delivered.then(act(mk("supersede", 1, 4, 5)))
    .then(act({ ...mk("reject", 3, 0, 0), sgen:1, sref:1 })).expect(safe and status == "Stale_Generation")
    .then(act({ ...mk("reject", 5, 0, 0), sref:1 })).expect(safe and status == "Illegal_Transition")

  run owner_fixed_run = assigned.then(act(mk("assign", 4, 2, 3)))
    .expect(safe and status == "Illegal_Transition" and cur.m.owner == 1)
    .then(act({ ...mk("assign", 4, 2, 3), sver:1 })).expect(safe and status == "Stale_Version")
    .then(act(mk("supersede", 4, 2, 3))).expect(safe and status == "Not_Authorized" and cur.m.owner == 1)
    .then(act(mk("supersede", 2, 4, 5))).expect(safe and status == "Not_Authorized")
    .then(act(mk("supersede", 1, 1, 5))).expect(safe and status == "Not_Authorized")
    .then(act(mk("supersede", 1, 4, 4))).expect(safe and status == "Not_Authorized")
    .then(act(mk("supersede", 1, 0, 4))).expect(safe and status == "Not_Authorized")

  run assign_refusal_run = init
    .then(act({ ...mk("assign", 1, 2, 3), sver:1 })).expect(safe and status == "Stale_Version" and cur.ver == 0)
    .then(act({ ...mk("assign", 1, 2, 3), ssig:1 })).expect(safe and status == "Bad_Signature")
    .then(act({ ...mk("assign", 1, 2, 3), sver:2 })).expect(safe and status == "Stale_Version")
    .then(act({ ...mk("assign", 1, 2, 3), ssig:1, sver:2 })).expect(safe and status == "Bad_Signature")
    .then(act({ ...mk("assign", 1, 2, 3), sscope:1 })).expect(safe and status == "Scope_Mismatch")
    .then(act({ ...mk("assign", 1, 2, 3), sstore:1 })).expect(safe and status == "Foreign_Store")
    .then(act({ ...mk("assign", 1, 2, 3), sstore:2 })).expect(safe and status == "Foreign_Store")
    .then(act({ ...mk("assign", 1, 2, 3), srev:1 })).expect(safe and status == "Stale_Revision")
    .then(act({ ...mk("assign", 1, 2, 3), sgen:1 })).expect(safe and status == "Stale_Generation")
    .then(act({ ...mk("assign", 1, 2, 3), shead:1 })).expect(safe and status == "Stale_Generation")
    .then(act(mk("assign", 1, 2, 2))).expect(safe and status == "Not_Authorized")
    .then(act(mk("assign", 1, 1, 3))).expect(safe and status == "Not_Authorized")
    .then(act(mk("assign", 1, 0, 3))).expect(safe and status == "Not_Authorized")
    .then(act(mk("deliver", 2, 0, 0))).expect(safe and status == "Illegal_Transition")
    .then(act({ ...mk("deliver", 2, 0, 0), sstore:2 })).expect(safe and status == "Illegal_Transition")
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Illegal_Transition")
    .expect(cur == blank)

  run fence_refusal_run = delivered
    .then(act({ ...mk("deliver", 2, 0, 0), srev:1 })).expect(safe and status == "Stale_Revision")
    .then(act({ ...mk("accept", 3, 0, 0), sgen:1 })).expect(safe and status == "Stale_Generation")
    .then(act({ ...mk("accept", 3, 0, 0), satt:1 })).expect(safe and status == "Stale_Attempt")
    .then(act({ ...mk("accept", 3, 0, 0), shead:1 })).expect(safe and status == "Stale_History")
    .then(act({ ...mk("accept", 3, 0, 0), sstore:2 })).expect(safe and status == "Foreign_Store")
    .then(act({ ...mk("accept", 3, 0, 0), sstore:1 })).expect(safe and status == "Foreign_Store")
    .then(act({ ...mk("accept", 3, 0, 0), sscope:1 })).expect(safe and status == "Scope_Mismatch")
    .then(act({ ...mk("accept", 3, 0, 0), ssig:1 })).expect(safe and status == "Bad_Signature")
    .then(act({ ...mk("accept", 3, 0, 0), sref:1 })).expect(safe and status == "Bad_Evidence")
    .then(act(mk("deliver", 2, 0, 0))).expect(safe and status == "Illegal_Transition")
    .expect(cur.m.phase == 2 and cur.ver == 2)

  run role_refusal_run = delivered
    .then(act(mk("accept", 2, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("accept", 1, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("reject", 1, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act({ ...mk("reject", 3, 0, 0), sref:1 })).expect(safe and status == "Bad_Evidence")
    .then(act({ ...mk("reject", 3, 0, 0), fnd:false })).expect(safe and status == "Invalid_Text")
    .then(act(mk("reject", 3, 0, 0))).expect(safe and status == "Ok")
    .then(act(mk("reject", 3, 0, 0))).expect(safe and status == "Illegal_Transition")
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Illegal_Transition")
    .then(act(mk("retry", 4, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("retry", 3, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act({ ...mk("retry", 2, 0, 0), sfind:1 })).expect(safe and status == "Stale_History")
    .then(act(mk("deliver", 2, 0, 0))).expect(safe and status == "Illegal_Transition")
    .then(act(mk("reopen", 1, 4, 5))).expect(safe and status == "Illegal_Transition")
    .then(act(mk("retry", 2, 0, 0))).expect(safe and status == "Ok")
    .then(act(mk("retry", 2, 0, 0))).expect(safe and status == "Illegal_Transition")
    .then(act({ ...mk("deliver", 2, 0, 0), pay:false })).expect(safe and status == "Bad_Evidence")
    .then(act(mk("deliver", 1, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("deliver", 3, 0, 0))).expect(safe and status == "Not_Authorized")

  run single_review_run = accepted
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Illegal_Transition" and cur.m.acc == 1)
    .then(act(mk("reject", 3, 0, 0))).expect(safe and status == "Illegal_Transition" and cur.ts == "Done")
    .then(act(mk("supersede", 1, 4, 5))).expect(safe and status == "Illegal_Transition" and cur.ts == "Done")
    .then(act(mk("accept", 2, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("reopen", 2, 4, 5))).expect(safe and status == "Not_Authorized")
    .then(act(mk("reopen", 1, 1, 5))).expect(safe and status == "Not_Authorized")
    .then(act(mk("reopen", 1, 4, 5))).expect(safe and status == "Ok" and cur.m.acc == 0 and cur.ts == "In_Progress")
    .then(act(mk("deliver", 4, 0, 0))).expect(safe and status == "Ok")
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Not_Authorized")
    .then(act(mk("accept", 5, 0, 0))).expect(safe and status == "Ok" and cur.m.acc == 1 and cur.m.gen == 3)

  run generic_run = init
    .then(act(mk("retitle", 0, 0, 0))).expect(safe and status == "Ok" and cur.ver == 1 and cur.m.log == 0)
    .then(act(mk("assign", 1, 2, 3))).expect(safe and status == "Ok" and cur.ver == 2 and cur.ext == 1)
    .then(act(mk("retitle", 0, 0, 0))).expect(safe and status == "Managed_Task" and cur.ver == 2)

  run restart_run = delivered.then(act(mk("restart", 0, 0, 0)))
    .expect(safe and status == "Ok" and cur == prev and cur.m.phase == 2)
    .then(act(mk("accept", 3, 0, 0))).expect(safe and status == "Ok" and cur.ts == "Done")
    .then(act(mk("restart", 0, 0, 0))).expect(safe and cur.ts == "Done" and cur.m.acc == 1)
}
