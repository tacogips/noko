// The life of one records step after one literal step, with crash, cancel and
// deadline (docs/migration/noko-state-steps.md section 13). The invariants are
// written over the state. state_replay compares every field with production
// code. The store itself is environment: its commits are the actions here.
//
// cls: 0 read, 1 receipt, 2 write, 3 declared (repeatable) write
// phase: 0 none, 1 reserved, 2 dispatched, 3 closed
// cause: the production numbers, 0 none, 1 succeeded, 2 failed, 4 timeout,
//        5 cancelled, 7 ambiguous
// right: the attempt holding the one unspent launch right, or 0
// running: the attempt whose worker thread lives, or 0
// reply: the attempt whose job is not joined yet, or 0
// result: what the ended job reports, 0 none, 1 done, 2 failed, 3 stopped,
//         4 lost
// committed: the running attempt made its store call
// effects: committed changes of the store. receipt: the store holds the
// request id of this ticket.
// Every records plan needs the state grant. granted is the grant of the current
// owner. A worker is a thread of its owner: it dies with the owner.
module state_step {
  type State = {
    cls:int, granted:bool, rev:int, phase:int, attempt:int, high:int, cause:int, owner:int,
    right:int, running:int, reply:int, result:int, committed:bool, effects:int, receipt:bool,
    evidence:int, was:int, stopped:int, accepted:int, accepts:int
  }
  type Input = { op:str, cls:int, cancel:bool, grant:bool, lost:bool }
  pure val blank = {cls:0,granted:true,rev:0,phase:0,attempt:0,high:0,cause:0,owner:0,right:0,running:0,
    reply:0,result:0,committed:false,effects:0,receipt:false,evidence:0,was:0,stopped:0,accepted:0,accepts:0}
  var cur: State
  var status: str
  var inp: Input

  pure def input(op) = {op:op, cls:0, cancel:false, grant:false, lost:false}
  // A committed record: one revision, and the phase it came from.
  pure def record(s:State, t:State): State = { ...t, rev:s.rev+1, was:s.phase }
  pure def stop(s:State, cause:int): State = record(s, { ...s, cause:cause, stopped:s.high,
    phase:if (s.phase == 0) 0 else 3 })

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }
  action note(s:State, st:str, op:str): bool = emit({...s, was:s.phase}, st, input(op))

  // The literal step before is complete: three records, attempt one.
  action init_with(kind:int): bool = all {
    cur' = { ...blank, cls:kind, rev:4, high:1, owner:1 },
    status' = "Created",
    inp' = { ...input("init"), cls:kind }
  }
  action init = {
    nondet kind = oneOf(Set(0,1,2,3))
    init_with(kind)
  }

  action reserve = all {
    cur.owner == 1, cur.cause == 0, cur.phase == 0, cur.high < 6,
    emit(record(cur, { ...cur, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", input("reserve"))
  }
  action dispatch = all {
    cur.owner == 1, cur.cause == 0, cur.phase == 1,
    emit(record(cur, { ...cur, phase:2, right:cur.attempt }), "Prepared", input("dispatch"))
  }
  // consume_start refuses on a terminal head; the right is spent only on success.
  action start = all {
    cur.owner == 1, cur.right != 0,
    if (cur.cause != 0) note(cur, "Refused", "start")
    else emit({ ...cur, was:cur.phase, right:0, reply:cur.right, running:cur.right, result:0, committed:false },
      "Env", input("start"))
  }
  // The store call of the running attempt. A read changes nothing, and a
  // receipt store changes only the first time.
  action commit = all {
    cur.owner == 1, cur.running != 0, not(cur.committed),
    val adds = cur.cls >= 2 or (cur.cls == 1 and not(cur.receipt))
    emit({ ...cur, was:cur.phase, committed:true, effects:if (adds) cur.effects+1 else cur.effects,
      receipt:cur.receipt or cur.cls == 1 }, "Env", input("commit"))
  }
  action end(result:int, op:str): bool = all {
    cur.owner == 1, cur.running != 0,
    emit({ ...cur, was:cur.phase, running:0, result:result, committed:false }, "Env", input(op))
  }
  // A definite refusal changed nothing.
  action refuse = all { not(cur.committed), end(2, "refuse") }
  // An unclear end. A read has no unclear end: it fails.
  action lose = all { cur.cls != 0, end(4, "lose") }
  // The worker returns: with its result, or stopped before the store call.
  action finish = all {
    cur.committed or cur.cause != 0,
    end(if (cur.committed) 1 else 3, "finish")
  }
  action complete = all {
    cur.owner == 1, cur.reply != 0, cur.running == 0, cur.result != 0,
    if (cur.cause != 0 or cur.phase != 2 or cur.reply != cur.attempt)
      emit({ ...cur, was:cur.phase, reply:0, result:0 }, "Stale", input("complete"))
    else emit(record(cur, { ...cur, phase:3, reply:0, result:0, accepted:cur.reply, accepts:cur.accepts+1,
      cause:if (cur.result == 1) 1 else if (cur.result == 4) 7 else 2,
      evidence:if (cur.result == 2) 1 else 0 }), "Prepared",
      { ...input("complete"), lost:cur.result == 4 })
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
    emit({ ...cur, was:cur.phase, owner:0, right:0, reply:0, running:0, result:0, committed:false }, "Env",
      input("crash"))
  }
  action recover_with(sampled:bool, grant:bool): bool = all {
    cur.owner == 0, cur.high < 6,
    val up = { ...cur, owner:1, granted:grant, result:0 }
    val i = { ...input("recover"), cancel:sampled, grant:grant }
    // A dispatched write that was not declared repeatable ends the run.
    val doubtful = cur.phase == 2 and cur.cls == 2
    if (cur.cause != 0) emit({...up, was:cur.phase}, "Frozen", i)
    // Only an end is committed without the grant.
    else if (not(grant) and not(sampled) and not(doubtful)) emit({...cur, was:cur.phase, granted:false}, "Denied", i)
    // Stops are decided before anything is repeated.
    else if (sampled) emit(stop(up, 5), "Prepared", i)
    else if (doubtful) emit(record(up, { ...up, cause:7, phase:3 }), "Prepared", i)
    else if (cur.phase == 0) emit({...up, was:cur.phase}, "Idle", i)
    else emit(record(up, { ...up, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", i)
  }
  action recover = {
    nondet sampled = oneOf(Set(false,true))
    nondet grant = oneOf(Set(false,true))
    recover_with(sampled, grant)
  }
  // A reply of a job that lost its run changes nothing.
  action late_reply = all { cur.cause != 0, complete }

  action step = any {
    reserve, dispatch, start, commit, refuse, lose, finish, complete, cancel, deadline, crash, recover,
    late_reply
  }

  val writeOnce = cur.cls == 2 implies cur.effects <= 1
  val receiptOnce = cur.cls == 1 implies cur.effects <= 1
  val failedIsClean = (cur.cls == 2 and cur.cause == 2) implies cur.effects == 0
  val lostWriteStops = (inp.op == "recover" and status == "Prepared" and cur.cls == 2 and cur.was == 2 and
    not(inp.cancel)) implies (cur.cause == 7 and cur.high == cur.attempt)
  val lostIsAmbiguous = (inp.op == "complete" and status == "Prepared" and inp.lost) implies cur.cause == 7
  val acceptedOnce = cur.accepts <= 1 and
    (cur.cause == 1 implies (cur.accepted == cur.high and cur.attempt == cur.high and cur.accepts == 1))
  val stopsAreFinal = (cur.cause == 4 or cur.cause == 5) implies cur.high == cur.stopped
  val grantGate = (inp.op == "recover" and status == "Prepared" and cur.cause == 0 and cur.phase == 1)
    implies cur.granted
  val safe = writeOnce and receiptOnce and failedIsClean and lostWriteStops and lostIsAmbiguous and
    acceptedOnce and stopsAreFinal and grantGate

  action done = all { cur' = cur, status' = status, inp' = inp }

  run read_success_run = init_with(0).then(reserve).then(dispatch).then(start).then(commit).then(finish)
    .then(complete).then(all { assert(cur.cause == 1 and cur.effects == 0 and safe), done })
  run receipt_success_run = init_with(1).then(reserve).then(dispatch).then(start).then(commit).then(finish)
    .then(complete).then(all { assert(cur.cause == 1 and cur.effects == 1 and safe), done })
  run write_success_run = init_with(2).then(reserve).then(dispatch).then(start).then(commit).then(finish)
    .then(complete).then(all { assert(cur.cause == 1 and cur.effects == 1 and safe), done })
  run declared_success_run = init_with(3).then(reserve).then(dispatch).then(start).then(commit).then(finish)
    .then(complete).then(all { assert(cur.cause == 1 and cur.effects == 1 and safe), done })
  run refusal_run = init_with(2).then(reserve).then(dispatch).then(start).then(refuse).then(complete)
    .then(all { assert(cur.cause == 2 and cur.effects == 0 and cur.evidence == 1 and safe), done })
  run lost_write_run = init_with(2).then(reserve).then(dispatch).then(start).then(commit).then(lose)
    .then(complete).then(all { assert(cur.cause == 7 and cur.effects == 1 and safe), done })
  run read_crash_before_commit_run = init_with(0).then(reserve).then(dispatch).then(start).then(crash)
    .then(recover_with(false, true)).then(dispatch).then(start).then(commit).then(finish).then(complete)
    .then(all { assert(cur.cause == 1 and cur.accepted == 3 and safe), done })
  run read_crash_after_commit_run = init_with(0).then(reserve).then(dispatch).then(start).then(commit)
    .then(crash).then(recover_with(false, true))
    .then(all { assert(cur.phase == 1 and cur.high == 3 and safe), done })
  run receipt_crash_before_commit_run = init_with(1).then(reserve).then(dispatch).then(start).then(crash)
    .then(recover_with(false, true)).then(dispatch).then(start).then(commit).then(finish).then(complete)
    .then(all { assert(cur.cause == 1 and cur.effects == 1 and safe), done })
  run receipt_crash_after_commit_run = init_with(1).then(reserve).then(dispatch).then(start).then(commit)
    .then(crash).then(recover_with(false, true)).then(dispatch).then(start).then(commit).then(finish)
    .then(complete).then(all { assert(cur.cause == 1 and cur.effects == 1 and safe), done })
  run write_crash_before_commit_run = init_with(2).then(reserve).then(dispatch).then(start).then(crash)
    .then(recover_with(false, true))
    .then(all { assert(cur.cause == 7 and cur.effects == 0 and safe), done })
  run write_crash_after_commit_run = init_with(2).then(reserve).then(dispatch).then(start).then(commit)
    .then(crash).then(recover_with(false, true))
    .then(all { assert(cur.cause == 7 and cur.effects == 1 and cur.high == 2 and safe), done })
  run declared_crash_after_commit_run = init_with(3).then(reserve).then(dispatch).then(start).then(commit)
    .then(crash).then(recover_with(false, true)).then(dispatch).then(start).then(commit).then(finish)
    .then(complete).then(all { assert(cur.cause == 1 and cur.effects == 2 and safe), done })
  run cancel_after_commit_run = init_with(2).then(reserve).then(dispatch).then(start).then(commit)
    .then(cancel).then(finish).then(late_reply)
    .then(all { assert(cur.cause == 5 and status == "Stale" and cur.effects == 1 and safe), done })
  run cancel_before_commit_run = init_with(2).then(reserve).then(dispatch).then(start).then(cancel)
    .then(finish).then(all { assert(cur.result == 3 and cur.effects == 0 and safe), done })
  run deadline_running_run = init_with(1).then(reserve).then(dispatch).then(start).then(deadline)
    .then(finish).then(late_reply)
    .then(all { assert(cur.cause == 4 and status == "Stale" and safe), done })
  run resume_without_grant_run = init_with(0).then(reserve).then(dispatch).then(crash)
    .then(recover_with(false, false))
    .then(all { assert(status == "Denied" and cur.rev == 6 and cur.owner == 0 and safe), done })
  run resume_with_grant_run = init_with(0).then(reserve).then(dispatch).then(crash)
    .then(recover_with(false, false)).then(recover_with(false, true))
    .then(all { assert(cur.phase == 1 and cur.high == 3 and safe), done })
  run stop_without_grant_run = init_with(3).then(reserve).then(dispatch).then(crash)
    .then(recover_with(true, false))
    .then(all { assert(cur.cause == 5 and safe), done })
}
