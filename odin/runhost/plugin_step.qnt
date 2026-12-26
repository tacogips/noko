// The life of one plugin step after one literal step, with crash, cancel, guard
// death and a changed plugin (docs/migration/noko-plugin-steps.md section 11).
// The invariants are written over the state. plugin_replay compares every field
// with production code.
//
// phase: 0 none, 1 reserved, 2 dispatched, 3 closed
// cause: the production numbers, 0 none, 1 succeeded, 2 failed, 4 timeout,
//        5 cancelled, 7 ambiguous, 9 internal (a proven no-start)
// right: the attempt holding the one unspent launch right, or 0
// guard, program: the attempt whose process lives, or 0
// told: the guard wrote G
// drift: the installed plugin differs from the sealed one
// ran: the last attempt whose program started
// reply: the attempt whose job is not joined yet, or 0
// result: what the ended job reports, 0 none, 1 ok, 2 failed, 3 lost,
//         4 not started, 5 stopped
// The model assumes the guard sees the closed pipe before a new owner recovers.
// update happens only while no guard lives: a change between the check of the
// worker and the start is the copy's concern, which pin_program covers.
module plugin_step {
  type State = {
    repeatable:bool, rev:int, phase:int, attempt:int, high:int, cause:int,
    owner:int, right:int, reply:int, result:int, evidence:int, was:int,
    stopped:int, accepted:int, accepts:int, guard:int, program:int, told:bool,
    drift:bool, ran:int, starts:List[int]
  }
  type Input = { op:str, ok:bool, cancel:bool, grant:bool, repeatable:bool }
  pure val none = List(0,0,0,0,0,0,0,0)
  pure val blank = {repeatable:false,rev:0,phase:0,attempt:0,high:0,cause:0,owner:0,right:0,
    reply:0,result:0,evidence:0,was:0,stopped:0,accepted:0,accepts:0,guard:0,program:0,
    told:false,drift:false,ran:0,starts:none}
  var cur: State
  var status: str
  var inp: Input

  pure def input(op) = {op:op, ok:false, cancel:false, grant:false, repeatable:false}
  // A committed record: one revision, and the phase it came from.
  pure def commit(s:State, t:State): State = { ...t, rev:s.rev+1, was:s.phase }
  pure def stop(s:State, cause:int): State = commit(s, { ...s, cause:cause, stopped:s.high,
    phase:if (s.phase == 0) 0 else 3 })

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }
  action note(s:State, st:str, op:str): bool = emit({...s, was:s.phase}, st, input(op))
  action hold = all { cur' = cur, status' = status, inp' = inp }

  // The literal step before is complete: three records, attempt one.
  action init_with(rep:bool): bool = all {
    cur' = { ...blank, repeatable:rep, rev:4, high:1, owner:1 },
    status' = "Created",
    inp' = {op:"init", ok:false, cancel:false, grant:false, repeatable:rep}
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
  // The right is spent only on a live head. The worker checks the plugin again
  // before it starts a guard.
  action start = all {
    cur.owner == 1, cur.right != 0,
    if (cur.cause != 0) note(cur, "Refused", "start")
    else emit({ ...cur, was:cur.phase, right:0, reply:cur.right, told:false,
      guard:if (cur.drift) 0 else cur.right,
      result:if (cur.drift) 2 else 0 }, "Env", input("start"))
  }
  // The guard writes G, then the program starts. It cannot write to a dead owner.
  action greet = all {
    cur.owner == 1, cur.guard != 0, not(cur.told),
    emit({ ...cur, was:cur.phase, told:true, program:cur.guard, ran:cur.guard,
      starts:cur.starts.replaceAt(cur.guard, cur.starts[cur.guard]+1) }, "Env", input("greet"))
  }
  action finish(ok:bool): bool = all {
    cur.guard != 0, cur.told, cur.program == cur.guard,
    emit({ ...cur, was:cur.phase, guard:0, program:0, told:false,
      result:if (cur.owner == 0) 0 else if (ok) 1 else 2 }, "Env",
      {op:"finish", ok:ok, cancel:false, grant:false, repeatable:false})
  }
  // The program survives its guard. Only what the owner saw is reported.
  action guard_dies = all {
    cur.guard != 0,
    emit({ ...cur, was:cur.phase, guard:0, told:false,
      result:if (cur.owner == 0) 0
             else if (cur.told) 3
             else if (cur.cause != 0) 5
             else 4 }, "Env", input("guard_dies"))
  }
  action complete = all {
    cur.owner == 1, cur.reply != 0, cur.guard == 0, cur.result != 0,
    if (cur.cause != 0 or cur.phase != 2 or cur.reply != cur.attempt)
      emit({ ...cur, was:cur.phase, reply:0, result:0 }, "Stale", input("complete"))
    else emit(commit(cur, { ...cur, phase:3, reply:0, result:0, accepted:cur.reply, accepts:cur.accepts+1,
      cause:if (cur.result == 1) 1 else if (cur.result == 2) 2
            else if (cur.result == 3) 7 else if (cur.result == 4) 9 else 5,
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
    emit({ ...cur, was:cur.phase, owner:0, right:0, reply:0, result:0 }, "Env", input("crash"))
  }
  // The guard sees the closed pipe, of a stop or of a dead owner.
  action stop_program = all {
    cur.guard != 0, cur.owner == 0 or cur.cause != 0,
    emit({ ...cur, was:cur.phase, guard:0, program:0, told:false,
      result:if (cur.owner == 0) 0 else 5 }, "Env", input("stop_program"))
  }
  action update = all {
    cur.guard == 0, not(cur.drift),
    emit({ ...cur, was:cur.phase, drift:true }, "Env", input("update"))
  }
  action recover_with(sampled:bool, grant:bool): bool = all {
    cur.owner == 0, cur.guard == 0, cur.high < 6,
    val up = { ...cur, owner:1 }
    val i = {op:"recover", ok:false, cancel:sampled, grant:grant, repeatable:false}
    // The grant seals the targets: a changed plugin reopens nothing.
    if (not(grant) or cur.drift) emit({...cur, was:cur.phase}, "Denied", i)
    else if (cur.cause != 0) emit({...up, was:cur.phase}, "Frozen", i)
    // Stops are decided before anything is repeated.
    else if (sampled) emit(stop(up, 5), "Prepared", i)
    else if (cur.phase == 0) emit({...up, was:cur.phase}, "Idle", i)
    else if (cur.phase == 1 or (cur.phase == 2 and cur.repeatable))
      emit(commit(up, { ...up, phase:1, attempt:cur.high+1, high:cur.high+1 }), "Prepared", i)
    else emit(commit(up, { ...up, phase:3, cause:7 }), "Prepared", i)
  }
  action recover = {
    nondet sampled = oneOf(Set(false,true))
    nondet grant = oneOf(Set(false,true))
    recover_with(sampled, grant)
  }

  action step = any {
    reserve, dispatch, start, greet,
    { nondet ok = oneOf(Set(false,true)) finish(ok) },
    guard_dies, complete, cancel, deadline, crash, stop_program, update, recover
  }

  val total = range(0,8).foldl(0, (n,a) => n + cur.starts[a])
  val acceptedOnce = cur.accepts <= 1 and (cur.accepts == 1 implies cur.accepted == cur.high)
  val noSilentRepeat = cur.repeatable or total <= 1
  val startsOnce = cur.starts.indices().forall(a => cur.starts[a] <= 1)
  val sealedOnly = inp.op == "greet" implies not(cur.drift)
  val stopsAreFinal = (cur.cause == 4 or cur.cause == 5) implies cur.high == cur.stopped
  val deadOwnerStops = (cur.owner == 0 and inp.op == "stop_program") implies cur.program == 0
  val provenNoStart = (cur.result == 4 implies cur.ran != cur.attempt) and
    (cur.cause == 9 implies cur.ran != cur.accepted)
  val safe = acceptedOnce and noSilentRepeat and startsOnce and sealedOnly and stopsAreFinal and
    deadOwnerStops and provenNoStart

  run success_run = init_with(false).then(reserve).then(dispatch).then(start).then(greet).then(finish(true))
    .then(complete).then(all { assert(cur.cause == 1 and cur.starts[2] == 1 and safe), hold })
  run failure_run = init_with(false).then(reserve).then(dispatch).then(start).then(greet).then(finish(false))
    .then(complete).then(all { assert(cur.cause == 2 and cur.evidence == 1 and safe), hold })
  run crash_plain_run = init_with(false).then(reserve).then(dispatch).then(start).then(greet).then(crash)
    .then(stop_program).then(recover_with(false, true))
    .then(all { assert(cur.cause == 7 and cur.starts[2] == 1 and cur.high == 2 and safe), hold })
  run crash_repeatable_run = init_with(true).then(reserve).then(dispatch).then(start).then(greet).then(crash)
    .then(stop_program).then(recover_with(false, true)).then(dispatch).then(start).then(greet)
    .then(finish(true)).then(complete)
    .then(all { assert(cur.cause == 1 and cur.starts[2] == 1 and cur.starts[3] == 1 and safe), hold })
  run crash_drift_run = init_with(true).then(reserve).then(dispatch).then(crash).then(update)
    .then(recover_with(false, true))
    .then(all { assert(status == "Denied" and cur.cause == 0 and cur.phase == 2 and safe), hold })
  run drift_before_start_run = init_with(false).then(reserve).then(dispatch).then(update).then(start)
    .then(complete).then(all { assert(cur.cause == 2 and cur.starts == none and safe), hold })
  run guard_dies_before_g_run = init_with(true).then(reserve).then(dispatch).then(start).then(guard_dies)
    .then(complete).then(all { assert(cur.cause == 9 and cur.starts == none and safe), hold })
  run guard_dies_after_g_run = init_with(true).then(reserve).then(dispatch).then(start).then(greet)
    .then(guard_dies).then(complete).then(all { assert(cur.cause == 7 and cur.program == 2 and safe), hold })
  run cancel_beats_finish_run = init_with(false).then(reserve).then(dispatch).then(start).then(greet)
    .then(finish(true)).then(cancel).then(complete)
    .then(all { assert(cur.cause == 5 and status == "Stale" and safe), hold })
  run cancel_running_run = init_with(true).then(reserve).then(dispatch).then(start).then(greet).then(cancel)
    .then(stop_program).then(complete)
    .then(all { assert(cur.cause == 5 and cur.program == 0 and status == "Stale" and safe), hold })
  run deadline_during_recovery_run = init_with(true).then(reserve).then(dispatch).then(crash)
    .then(recover_with(false, true)).then(dispatch).then(deadline).then(start)
    .then(all { assert(cur.cause == 4 and status == "Refused" and cur.starts == none and safe), hold })
}
