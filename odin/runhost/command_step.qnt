// The life of one command step after one literal step, with crash and cancel
// (docs/migration/noko-command-steps.md section 9). The invariants are written
// over the state. command_replay compares every field with production code.
//
// phase: 0 none, 1 reserved, 2 dispatched, 3 closed
// guard: 0 absent, 1 reading, 2 running, 3 stopping, 4 done
// cause: the production numbers, 0 none, 1 succeeded, 2 failed, 4 timeout,
//        5 cancelled, 7 ambiguous
// right: the attempt holding the one unspent launch right, or 0
// alive: the attempt whose program lives, or 0
// reply: the attempt whose job is not joined yet, or 0
// result: what the ended job reports, 0 none, 1 ok, 2 failed, 3 lost
// The model assumes the guard sees the closed pipe before a new owner recovers:
// the kernel closes it when the owner dies.
module command_step {
  type State = {
    repeatable:bool, rev:int, phase:int, attempt:int, high:int, cause:int,
    owner:int, right:int, guard:int, alive:int, starts:List[int], reply:int,
    result:int, evidence:int, was:int, stopped:int, accepted:int
  }
  type Input = { op:str, ok:bool, cancel:bool, repeatable:bool }
  pure val none = List(0,0,0,0,0,0,0,0)
  pure val blank = {repeatable:false,rev:0,phase:0,attempt:0,high:0,cause:0,owner:0,right:0,
    guard:0,alive:0,starts:none,reply:0,result:0,evidence:0,was:0,stopped:0,accepted:0}
  var cur: State
  var status: str
  var inp: Input

  pure def input(op) = {op:op, ok:false, cancel:false, repeatable:false}
  // A committed record: one revision, and the phase it came from.
  pure def commit(s:State, t:State): State = { ...t, rev:s.rev+1, was:s.phase }
  pure def stop(s:State, cause:int): State = commit(s, { ...s, cause:cause, stopped:s.high,
    phase:if (s.phase == 0) 0 else 3,
    // A running program is told to stop. The guard owns the rest.
    guard:if (s.guard == 2) 3 else s.guard })

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }
  action note(s:State, st:str, op:str): bool = emit({...s, was:s.phase}, st, input(op))

  // The literal step before is complete: three records, attempt one.
  action init_with(rep:bool): bool = all {
    cur' = { ...blank, repeatable:rep, rev:4, high:1, owner:1 },
    status' = "Created",
    inp' = {op:"init", ok:false, cancel:false, repeatable:rep}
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
    if (cur.cause != 0) note(cur, "Refused", "start")
    else emit({ ...cur, was:cur.phase, right:0, reply:cur.right, guard:2, alive:cur.right, result:0,
      starts:cur.starts.replaceAt(cur.right, cur.starts[cur.right]+1) }, "Env", input("start"))
  }
  action child_end(ok:bool): bool = all {
    cur.alive != 0, cur.guard == 2 or cur.guard == 3,
    emit({ ...cur, was:cur.phase, guard:4, alive:0, result:if (ok) 1 else 2 }, "Env",
      {op:"child_end", ok:ok, cancel:false, repeatable:false})
  }
  // The guard dies with its group: the job reports lost.
  action guard_lost = all {
    cur.owner == 1, cur.reply != 0, cur.alive != 0,
    emit({ ...cur, was:cur.phase, guard:4, alive:0, result:3 }, "Env", input("guard_lost"))
  }
  action complete = all {
    cur.owner == 1, cur.reply != 0, cur.alive == 0, cur.guard == 4,
    if (cur.cause != 0 or cur.phase != 2 or cur.reply != cur.attempt)
      emit({ ...cur, was:cur.phase, reply:0, guard:0, result:0 }, "Stale", input("complete"))
    else emit(commit(cur, { ...cur, phase:3, reply:0, guard:0, result:0, accepted:cur.reply,
      cause:if (cur.result == 1) 1 else if (cur.result == 2) 2 else 7,
      evidence:if (cur.result == 2) 1 else 0 }), "Prepared", input("complete"))
  }
  action cancel =
    if (cur.owner != 1) note(cur, "Down", "cancel")
    else if (cur.cause != 0) note(cur, "Frozen", "cancel")
    else emit(stop(cur, 5), "Prepared", input("cancel"))
  action deadline =
    if (cur.owner != 1) note(cur, "Down", "deadline")
    else if (cur.cause != 0) note(cur, "Frozen", "deadline")
    else emit(stop(cur, 4), "Prepared", input("deadline"))
  action crash = all {
    cur.owner == 1,
    emit({ ...cur, was:cur.phase, owner:0, right:0, reply:0 }, "Env", input("crash"))
  }
  // End of file on the guard's pipe.
  action owner_gone = all {
    cur.owner == 0, cur.guard == 2 or cur.guard == 3,
    emit({ ...cur, was:cur.phase, guard:4, alive:0, result:0 }, "Env", input("owner_gone"))
  }
  action recover_with(sampled:bool): bool = all {
    cur.owner == 0, cur.guard == 0 or cur.guard == 4, cur.high < 6,
    val up = { ...cur, owner:1, guard:0, result:0 }
    val i = {op:"recover", ok:false, cancel:sampled, repeatable:false}
    if (cur.cause != 0) emit({...up, was:cur.phase}, "Frozen", i)
    // Stops are decided before anything is repeated.
    else if (sampled) emit(stop(up, 5), "Prepared", i)
    else if (cur.phase == 0) emit({...up, was:cur.phase}, "Idle", i)
    else if (cur.phase == 1 or (cur.phase == 2 and cur.repeatable))
      emit(commit(up, { ...up, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", i)
    else emit(commit(up, { ...up, phase:3, cause:7 }), "Prepared", i)
  }
  action recover = { nondet sampled = oneOf(Set(false,true)) recover_with(sampled) }
  // A reply of a job that lost its run changes nothing.
  action late_reply = all { cur.cause != 0, complete }

  action step = any {
    reserve, dispatch, start,
    { nondet ok = oneOf(Set(false,true)) child_end(ok) },
    complete, guard_lost, cancel, deadline, crash, owner_gone, recover, late_reply
  }

  val oncePerAttempt = cur.starts.indices().forall(a => cur.starts[a] <= 1)
  val onceUnlessRepeatable = cur.repeatable or range(0,8).foldl(0, (n,a) => n + cur.starts[a]) <= 1
  // Only a dispatched attempt starts: attempts below two were never dispatched.
  val startedWasDispatched = cur.starts[0] == 0 and cur.starts[1] == 0 and
    cur.starts.indices().forall(a => cur.starts[a] > 0 implies a <= cur.high)
  val nothingOutlivesOwner = cur.alive != 0 implies (cur.owner == 1 or cur.guard == 2 or cur.guard == 3)
  val joinedMeansDead = (cur.cause != 0 and cur.cause != 7 and cur.owner == 1 and cur.reply == 0)
    implies cur.alive == 0
  val unrepeatableRecoveryIsAmbiguous =
    (inp.op == "recover" and cur.was == 2 and not(cur.repeatable) and not(inp.cancel) and status == "Prepared")
      implies cur.cause == 7
  val stopsAreFinal = (cur.cause == 4 or cur.cause == 5) implies cur.high == cur.stopped
  val successIsTheLastAttempt = cur.cause == 1 implies (cur.accepted == cur.high and cur.attempt == cur.high)
  val safe = oncePerAttempt and onceUnlessRepeatable and startedWasDispatched and nothingOutlivesOwner and
    joinedMeansDead and unrepeatableRecoveryIsAmbiguous and stopsAreFinal and successIsTheLastAttempt

  run success_run = init_with(false).then(reserve).then(dispatch).then(start).then(child_end(true))
    .then(complete).then(all { assert(cur.cause == 1 and cur.starts[2] == 1 and safe), cur' = cur, status' = status, inp' = inp })
  run failed_evidence_run = init_with(false).then(reserve).then(dispatch).then(start).then(child_end(false))
    .then(complete).then(all { assert(cur.cause == 2 and cur.evidence == 1 and safe), cur' = cur, status' = status, inp' = inp })
  run cancel_running_run = init_with(true).then(reserve).then(dispatch).then(start).then(cancel)
    .then(child_end(false)).then(late_reply)
    .then(all { assert(cur.cause == 5 and cur.alive == 0 and status == "Stale" and safe), cur' = cur, status' = status, inp' = inp })
  run deadline_running_run = init_with(true).then(reserve).then(dispatch).then(start).then(deadline)
    .then(child_end(false)).then(complete)
    .then(all { assert(cur.cause == 4 and cur.alive == 0 and safe), cur' = cur, status' = status, inp' = inp })
  run crash_reserved_run = init_with(false).then(reserve).then(crash).then(recover_with(false))
    .then(dispatch).then(start).then(child_end(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.starts[3] == 1 and safe), cur' = cur, status' = status, inp' = inp })
  run crash_dispatched_run = init_with(false).then(reserve).then(dispatch).then(crash).then(recover_with(false))
    .then(all { assert(cur.cause == 7 and cur.starts == none and safe), cur' = cur, status' = status, inp' = inp })
  run crash_running_run = init_with(false).then(reserve).then(dispatch).then(start).then(crash)
    .then(owner_gone).then(recover_with(false))
    .then(all { assert(cur.cause == 7 and cur.starts[2] == 1 and safe), cur' = cur, status' = status, inp' = inp })
  run crash_running_repeat_run = init_with(true).then(reserve).then(dispatch).then(start).then(crash)
    .then(owner_gone).then(recover_with(false)).then(dispatch).then(start).then(child_end(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.starts[2] == 1 and cur.starts[3] == 1 and safe), cur' = cur, status' = status, inp' = inp })
  run cancel_beats_repeat_run = init_with(true).then(reserve).then(dispatch).then(crash).then(recover_with(true))
    .then(all { assert(cur.cause == 5 and cur.high == 2 and safe), cur' = cur, status' = status, inp' = inp })
  run late_reply_run = init_with(false).then(reserve).then(dispatch).then(start).then(child_end(true))
    .then(deadline).then(late_reply)
    .then(all { assert(cur.cause == 4 and status == "Stale" and safe), cur' = cur, status' = status, inp' = inp })
  run guard_lost_run = init_with(true).then(reserve).then(dispatch).then(start).then(guard_lost).then(complete)
    .then(all { assert(cur.cause == 7 and safe), cur' = cur, status' = status, inp' = inp })
}
