// The life of one sleep or data step after one literal step, with crash, cancel
// and deadline (docs/migration/noko-data-steps.md section 13). The invariants
// are written over the state. data_replay compares every field with production
// code.
//
// phase: 0 none, 1 reserved, 2 dispatched, 3 closed
// cause: the production numbers, 0 none, 1 succeeded, 2 failed, 4 timeout,
//        5 cancelled, 7 ambiguous
// right: the attempt holding the one unspent launch right, or 0
// running: the attempt whose worker thread lives, or 0
// reply: the attempt whose job is not joined yet, or 0
// result: what the ended job reports, 0 none, 1 ok, 2 failed, 3 stopped
// needsGrant stands for a plan that also has an agent or a command step, so a
// repeat needs the grant. granted is the grant of the current owner.
// A worker is a thread of its owner: it dies with the owner.
module data_step {
  type State = {
    sleep:bool, needsGrant:bool, granted:bool, rev:int, phase:int, attempt:int, high:int,
    cause:int, owner:int, right:int, running:int, reply:int, result:int, due:int,
    evidence:int, was:int, stopped:int, accepted:int, accepts:int
  }
  type Input = { op:str, ok:bool, cancel:bool, grant:bool, sleep:bool, needsGrant:bool }
  pure val blank = {sleep:false,needsGrant:false,granted:true,rev:0,phase:0,attempt:0,high:0,cause:0,
    owner:0,right:0,running:0,reply:0,result:0,due:0,evidence:0,was:0,stopped:0,accepted:0,accepts:0}
  var cur: State
  var status: str
  var inp: Input

  pure def input(op) = {op:op, ok:false, cancel:false, grant:false, sleep:false, needsGrant:false}
  // A committed record: one revision, and the phase it came from.
  pure def commit(s:State, t:State): State = { ...t, rev:s.rev+1, was:s.phase }
  pure def stop(s:State, cause:int): State = commit(s, { ...s, cause:cause, stopped:s.high,
    phase:if (s.phase == 0) 0 else 3 })

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }
  action note(s:State, st:str, op:str): bool = emit({...s, was:s.phase}, st, input(op))

  // The literal step before is complete: three records, attempt one.
  action init_with(isSleep:bool, needs:bool): bool = all {
    cur' = { ...blank, sleep:isSleep, needsGrant:needs, rev:4, high:1, owner:1 },
    status' = "Created",
    inp' = {op:"init", ok:false, cancel:false, grant:false, sleep:isSleep, needsGrant:needs}
  }
  action init = {
    nondet isSleep = oneOf(Set(false,true))
    nondet needs = oneOf(Set(false,true))
    init_with(isSleep, needs)
  }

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
    else emit({ ...cur, was:cur.phase, right:0, reply:cur.right, running:cur.right, result:0, due:0 }, "Env", input("start"))
  }
  // The clock passes the end of the sleep.
  action elapse = all {
    cur.owner == 1, cur.sleep, cur.running != 0, cur.due == 0,
    emit({ ...cur, was:cur.phase, due:1 }, "Env", input("elapse"))
  }
  // The worker returns. A sleep tests for a stop before it looks at the clock. A
  // data worker may finish before it notices a stop.
  action finish(ok:bool): bool = all {
    cur.owner == 1, cur.running != 0,
    cur.sleep implies (cur.cause != 0 or cur.due == 1),
    emit({ ...cur, was:cur.phase, running:0,
      result:if (cur.sleep) (if (cur.cause != 0) 3 else 1) else (if (ok) 1 else 2) }, "Env",
      {op:"finish", ok:ok, cancel:false, grant:false, sleep:false, needsGrant:false})
  }
  action complete = all {
    cur.owner == 1, cur.reply != 0, cur.running == 0, cur.result != 0,
    if (cur.cause != 0 or cur.phase != 2 or cur.reply != cur.attempt)
      emit({ ...cur, was:cur.phase, reply:0, result:0 }, "Stale", input("complete"))
    else emit(commit(cur, { ...cur, phase:3, reply:0, result:0, accepted:cur.reply, accepts:cur.accepts+1,
      cause:if (cur.result == 1) 1 else 2,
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
    emit({ ...cur, was:cur.phase, owner:0, right:0, reply:0, running:0, result:0 }, "Env", input("crash"))
  }
  action recover_with(sampled:bool, grant:bool): bool = all {
    cur.owner == 0, cur.high < 6,
    val up = { ...cur, owner:1, granted:grant, result:0 }
    val i = {op:"recover", ok:false, cancel:sampled, grant:grant, sleep:false, needsGrant:false}
    if (cur.cause != 0) emit({...up, was:cur.phase}, "Frozen", i)
    // A repeat needs the grant. Only a stop is committed without it.
    else if (cur.needsGrant and not(grant) and not(sampled)) emit({...cur, was:cur.phase, granted:false}, "Denied", i)
    // Stops are decided before anything is repeated.
    else if (sampled) emit(stop(up, 5), "Prepared", i)
    else if (cur.phase == 0) emit({...up, was:cur.phase}, "Idle", i)
    else emit(commit(up, { ...up, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", i)
  }
  action recover = {
    nondet sampled = oneOf(Set(false,true))
    nondet grant = oneOf(Set(false,true))
    recover_with(sampled, grant)
  }
  // A reply of a job that lost its run changes nothing.
  action late_reply = all { cur.cause != 0, complete }

  action step = any {
    reserve, dispatch, start, elapse,
    { nondet ok = oneOf(Set(false,true)) finish(ok) },
    complete, cancel, deadline, crash, recover, late_reply
  }

  val acceptedOnce = cur.accepts <= 1 and
    (cur.cause == 1 implies (cur.accepted == cur.high and cur.attempt == cur.high and cur.accepts == 1))
  val crashNeverAmbiguous = cur.cause != 7
  val stopsAreFinal = (cur.cause == 4 or cur.cause == 5) implies cur.high == cur.stopped
  val cancelBeatsDue = (inp.op == "finish" and cur.sleep and cur.cause == 5) implies cur.result == 3
  val grantGate = (inp.op == "recover" and status == "Prepared" and cur.needsGrant and cur.phase == 1)
    implies cur.granted
  val safe = acceptedOnce and crashNeverAmbiguous and stopsAreFinal and cancelBeatsDue and grantGate

  action done = all { cur' = cur, status' = status, inp' = inp }

  run sleep_success_run = init_with(true, false).then(reserve).then(dispatch).then(start).then(elapse)
    .then(finish(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.accepted == 2 and safe), done })
  run data_success_run = init_with(false, false).then(reserve).then(dispatch).then(start).then(finish(true))
    .then(complete).then(all { assert(cur.cause == 1 and safe), done })
  run data_failure_run = init_with(false, false).then(reserve).then(dispatch).then(start).then(finish(false))
    .then(complete).then(all { assert(cur.cause == 2 and cur.evidence == 1 and safe), done })
  run crash_idle_run = init_with(false, false).then(crash).then(recover_with(false, false)).then(reserve)
    .then(dispatch).then(start).then(finish(true)).then(complete)
    .then(all { assert(cur.cause == 1 and safe), done })
  run crash_reserved_run = init_with(false, false).then(reserve).then(crash).then(recover_with(false, false))
    .then(dispatch).then(start).then(finish(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.accepted == 3 and safe), done })
  run crash_dispatched_run = init_with(true, false).then(reserve).then(dispatch).then(crash)
    .then(recover_with(false, false))
    .then(all { assert(cur.phase == 1 and cur.high == 3 and cur.cause == 0 and safe), done })
  run crash_running_run = init_with(true, false).then(reserve).then(dispatch).then(start).then(crash)
    .then(recover_with(false, false)).then(dispatch).then(start).then(elapse).then(finish(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.accepted == 3 and safe), done })
  run cancel_beats_due_run = init_with(true, false).then(reserve).then(dispatch).then(start).then(elapse)
    .then(cancel).then(finish(true))
    // cancelBeatsDue speaks about the state right after the worker returned.
    .then(all { assert(cur.result == 3 and safe), done })
    .then(late_reply)
    .then(all { assert(cur.cause == 5 and status == "Stale" and safe), done })
  run cancel_beats_repeat_run = init_with(false, false).then(reserve).then(dispatch).then(crash)
    .then(recover_with(true, false))
    .then(all { assert(cur.cause == 5 and cur.high == 2 and safe), done })
  run deadline_running_run = init_with(true, false).then(reserve).then(dispatch).then(start).then(deadline)
    .then(finish(true)).then(complete)
    .then(all { assert(cur.cause == 4 and status == "Stale" and safe), done })
  run grant_denied_run = init_with(false, true).then(reserve).then(dispatch).then(crash)
    .then(recover_with(false, false))
    .then(all { assert(status == "Denied" and cur.rev == 6 and cur.owner == 0 and safe), done })
  run grant_given_run = init_with(false, true).then(reserve).then(dispatch).then(crash)
    .then(recover_with(false, false)).then(recover_with(false, true))
    .then(all { assert(cur.phase == 1 and cur.high == 3 and safe), done })
  run stop_without_grant_run = init_with(false, true).then(reserve).then(dispatch).then(crash)
    .then(recover_with(true, false))
    .then(all { assert(cur.cause == 5 and safe), done })
  run late_reply_run = init_with(false, false).then(reserve).then(dispatch).then(start).then(finish(true))
    .then(deadline).then(late_reply)
    .then(all { assert(cur.cause == 4 and status == "Stale" and safe), done })
}
