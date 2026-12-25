// The life of one container step after one literal step, with crash, cancel,
// deadline and an engine that keeps a container alive without its client
// (docs/migration/noko-container-steps.md section 13). The invariants are
// written over the state. container_replay compares every field with
// production code.
//
// phase: 0 none, 1 reserved, 2 dispatched, 3 closed
// cause: the production numbers, 0 none, 1 succeeded, 2 failed, 4 timeout,
//        5 cancelled, 7 ambiguous
// right: the attempt holding the one unspent launch right, or 0
// client: the attempt whose engine client lives, or 0
// box: the attempt whose container exists, or 0
// boxes: the most containers seen at once
// ending: why a removal is owed, 0 none, 1 client error, 2 timeout, 3 stopped
// reply: the attempt whose job is not joined yet, or 0
// result: what the ended job reports, 0 none, 1 ok, 2 failed, 3 stopped, 4 lost
// outcome: containerrun.Outcome of the last ended start plus one, or 0
// leftover: a container may stay behind a certain end, the cases of section
//           10.1: a removal not confirmed, or an owner killed after a stop
module container_step {
  type State = {
    repeatable:bool, granted:bool, rev:int, phase:int, attempt:int, high:int, cause:int,
    owner:int, right:int, client:int, box:int, boxes:int, ending:int, reply:int,
    result:int, outcome:int, leftover:bool, stopped:int, starts:int
  }
  type Input = { op:str, ok:bool, cancel:bool, grant:bool, swept:bool, confirmed:bool, repeatable:bool }
  pure val blank = {repeatable:false,granted:true,rev:0,phase:0,attempt:0,high:0,cause:0,owner:0,right:0,
    client:0,box:0,boxes:0,ending:0,reply:0,result:0,outcome:0,leftover:false,stopped:0,starts:0}
  var cur: State
  var status: str
  var inp: Input

  pure def input(op) = {op:op, ok:false, cancel:false, grant:false, swept:false, confirmed:false, repeatable:false}
  pure def commit(s:State, t:State): State = { ...t, rev:s.rev+1 }
  // A stop also reaches the worker: a living client is killed and owes a removal.
  pure def stop(s:State, cause:int): State = commit(s, { ...s, cause:cause, stopped:s.high,
    phase:if (s.phase == 0) 0 else 3,
    client:0, ending:if (s.client != 0) 3 else s.ending })

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }

  // The literal step before is complete: three records, attempt one.
  action init_with(rep:bool): bool = all {
    cur' = { ...blank, repeatable:rep, rev:4, high:1, owner:1 },
    status' = "Created",
    inp' = {op:"init", ok:false, cancel:false, grant:false, swept:false, confirmed:false, repeatable:rep}
  }
  action init = { nondet rep = oneOf(Set(false,true)) init_with(rep) }

  action reserve = all {
    cur.owner == 1, cur.cause == 0, cur.phase == 0, cur.high < 6,
    emit(commit(cur, { ...cur, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", input("reserve"))
  }
  action dispatch = all {
    cur.owner == 1, cur.cause == 0, cur.phase == 1,
    emit(commit(cur, { ...cur, phase:2, right:cur.attempt }), "Prepared", input("dispatch"))
  }
  // consume_start refuses on a terminal head; the right is spent only on success.
  action start = all {
    cur.owner == 1, cur.right != 0,
    if (cur.cause != 0) emit(cur, "Refused", input("start"))
    else emit({ ...cur, right:0, reply:cur.right, client:cur.right, result:0, outcome:0, starts:cur.starts+1 },
      "Env", input("start"))
  }
  // The engine makes the container. A used name is refused.
  action create = all {
    cur.owner == 1, cur.client != 0,
    if (cur.box != 0) emit(cur, "Refused", input("create"))
    else emit({ ...cur, box:cur.client, boxes:if (cur.boxes > 1) cur.boxes else 1 }, "Env", input("create"))
  }
  // The program ends and --rm removes the container before the client returns.
  action exit(ok:bool): bool = all {
    cur.owner == 1, cur.client != 0, cur.box == cur.client,
    emit({ ...cur, box:0, client:0, outcome:2, result:if (ok) 1 else 2 }, "Env",
      {op:"exit", ok:ok, cancel:false, grant:false, swept:false, confirmed:false, repeatable:false})
  }
  action clientDies = all {
    cur.owner == 1, cur.client != 0,
    emit({ ...cur, client:0, ending:1 }, "Env", input("clientDies"))
  }
  action timeout = all {
    cur.owner == 1, cur.client != 0,
    emit({ ...cur, client:0, ending:2 }, "Env", input("timeout"))
  }
  action remove(confirmed:bool): bool = all {
    cur.owner == 1, cur.ending != 0,
    emit({ ...cur, ending:0,
      box:if (confirmed) 0 else cur.box,
      leftover:cur.leftover or not(confirmed),
      outcome:if (not(confirmed)) 6 else if (cur.ending == 1) 3 else if (cur.ending == 2) 4 else 5,
      result:if (not(confirmed)) 4 else if (cur.ending == 3) 3 else 2 }, "Env",
      {op:"remove", ok:false, cancel:false, grant:false, swept:false, confirmed:confirmed, repeatable:false})
  }
  action complete = all {
    cur.owner == 1, cur.reply != 0, cur.client == 0, cur.ending == 0, cur.result != 0,
    if (cur.cause != 0 or cur.phase != 2 or cur.reply != cur.attempt)
      emit({ ...cur, reply:0, result:0 }, "Stale", input("complete"))
    else emit(commit(cur, { ...cur, phase:3, reply:0, result:0,
      cause:if (cur.result == 1) 1 else if (cur.result == 2) 2 else 7 }), "Prepared", input("complete"))
  }
  action cancel =
    if (cur.owner != 1) emit(cur, "Down", input("cancel"))
    else if (cur.cause != 0) emit(cur, "Frozen", input("cancel"))
    else emit(stop(cur, 5), "Prepared", input("cancel"))
  action deadline =
    if (cur.owner != 1) emit(cur, "Down", input("deadline"))
    else if (cur.cause != 0) emit(cur, "Frozen", input("deadline"))
    else emit(stop(cur, 4), "Prepared", input("deadline"))
  // The owner and its client die. The container stays with the engine.
  action crash = all {
    cur.owner == 1,
    emit({ ...cur, owner:0, right:0, reply:0, client:0, ending:0, result:0,
      leftover:cur.leftover or (cur.box != 0 and cur.cause != 0) }, "Env", input("crash"))
  }
  action boxEnds = all {
    cur.box != 0, cur.client == 0,
    emit({ ...cur, box:0 }, "Env", input("boxEnds"))
  }
  action recover_with(grant:bool, swept:bool, sampled:bool): bool = all {
    cur.owner == 0, cur.high < 6,
    val i = {op:"recover", ok:false, cancel:sampled, grant:grant, swept:swept, confirmed:false, repeatable:false}
    // A stop, or a dispatched step that may not repeat, needs no launch.
    val safety = sampled or (cur.phase == 2 and not(cur.repeatable))
    val up = { ...cur, owner:1, granted:grant, result:0, box:if (grant and cur.phase == 2) 0 else cur.box }
    if (cur.cause != 0) emit({ ...cur, owner:1, granted:grant, result:0 }, "Frozen", i)
    else if (not(grant) and not(safety)) emit({ ...cur, granted:false }, "Denied", i)
    // The sweep must be confirmed before anything is written.
    else if (grant and cur.phase == 2 and not(swept)) emit(cur, "Unswept", i)
    else if (sampled) emit(stop(up, 5), "Prepared", i)
    else if (cur.phase == 0) emit(up, "Idle", i)
    else if (cur.phase == 1 or cur.repeatable)
      emit(commit(up, { ...up, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", i)
    else emit(commit(up, { ...up, phase:3, cause:7 }), "Prepared", i)
  }
  action recover = {
    nondet grant = oneOf(Set(false,true))
    nondet swept = oneOf(Set(false,true))
    nondet sampled = oneOf(Set(false,true))
    recover_with(grant, swept, sampled)
  }
  // A reply of a job that lost its run changes nothing.
  action late_reply = all { cur.cause != 0, complete }

  action step = any {
    reserve, dispatch, start, create,
    { nondet ok = oneOf(Set(false,true)) exit(ok) },
    clientDies, timeout,
    { nondet confirmed = oneOf(Set(false,true)) remove(confirmed) },
    complete, cancel, deadline, crash, boxEnds, recover, late_reply
  }

  val oneBox = cur.boxes <= 1
  // While a cancel or deadline is recorded and the worker still removes its
  // container, reply is not 0.
  val certainEndIsClean =
    (cur.cause != 0 and cur.cause != 7 and cur.owner == 1 and cur.reply == 0 and cur.granted and not(cur.leftover))
      implies cur.box == 0
  val repeatAfterAbsence = (inp.op == "recover" and status == "Prepared" and cur.phase == 1) implies cur.box == 0
  val onceUnlessRepeatable = not(cur.repeatable) implies cur.starts <= 1
  val stopsAreFinal = (cur.cause == 4 or cur.cause == 5) implies cur.high == cur.stopped
  val grantGate =
    ((inp.op == "start" and status == "Env") implies cur.granted) and
    ((inp.op == "recover" and status == "Prepared" and cur.phase == 1) implies cur.granted)
  val safe = oneBox and certainEndIsClean and repeatAfterAbsence and onceUnlessRepeatable and stopsAreFinal and grantGate

  action done = all { cur' = cur, status' = status, inp' = inp }

  run success_run = init_with(false).then(reserve).then(dispatch).then(start).then(create).then(exit(true))
    .then(complete).then(all { assert(cur.cause == 1 and cur.box == 0 and safe), done })
  run engine_error_run = init_with(false).then(reserve).then(dispatch).then(start).then(clientDies)
    .then(remove(true)).then(complete)
    .then(all { assert(cur.cause == 2 and cur.outcome == 3 and safe), done })
  run removal_not_confirmed_run = init_with(false).then(reserve).then(dispatch).then(start).then(create)
    .then(clientDies).then(remove(false)).then(complete)
    .then(all { assert(cur.cause == 7 and cur.box == 2 and safe), done })
  run timeout_run = init_with(false).then(reserve).then(dispatch).then(start).then(create).then(timeout)
    .then(remove(true)).then(complete)
    .then(all { assert(cur.cause == 2 and cur.outcome == 4 and cur.box == 0 and safe), done })
  run cancel_running_run = init_with(true).then(reserve).then(dispatch).then(start).then(create).then(cancel)
    .then(remove(true)).then(late_reply)
    .then(all { assert(cur.cause == 5 and cur.box == 0 and status == "Stale" and safe), done })
  run crash_and_repeat_run = init_with(true).then(reserve).then(dispatch).then(start).then(create).then(crash)
    .then(recover_with(true, true, false))
    .then(all { assert(cur.phase == 1 and cur.high == 3 and cur.box == 0 and safe), done })
    .then(dispatch).then(start).then(create).then(exit(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.starts == 2 and cur.boxes == 1 and safe), done })
  run crash_without_repeat_run = init_with(false).then(reserve).then(dispatch).then(start).then(create).then(crash)
    .then(recover_with(true, true, false))
    .then(all { assert(cur.cause == 7 and cur.box == 0 and cur.starts == 1 and safe), done })
  run resume_without_grant_run = init_with(true).then(reserve).then(dispatch).then(start).then(create).then(crash)
    .then(recover_with(false, false, false))
    .then(all { assert(status == "Denied" and cur.box == 2 and cur.rev == 6 and safe), done })
  run settle_without_grant_run = init_with(false).then(reserve).then(dispatch).then(start).then(create).then(crash)
    .then(recover_with(false, false, false))
    .then(all { assert(cur.cause == 7 and cur.box == 2 and safe), done })
  run sweep_not_confirmed_run = init_with(true).then(reserve).then(dispatch).then(start).then(create).then(crash)
    .then(recover_with(true, false, false))
    .then(all { assert(status == "Unswept" and cur.owner == 0 and cur.rev == 6 and cur.box == 2 and safe), done })
}
