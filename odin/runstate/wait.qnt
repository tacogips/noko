// Durable boolean question for one questioned ticket (R2-F2 / RC2).
// The first seven revisions (seed and the accepted sibling) are production
// prefix. The model starts at revision 7 with highest attempt 2.
// Slot: 0 unissued, 1 reserved, 2 dispatched, 3 success, 4 unlaunched,
// 5 uncertain. Phase: 0 none, 1 pending, 2 answered. Answer: 0 none, 1 true,
// 2 false. Terminal: 0 live, 5 cancelled, 7 ambiguous.
// Input is the typed input of an eligible reservation: 0 none, 1 true, 2 false.
module wait {
  type State = {
    rev:int, high:int, slot:int, attempt:int, phase:int, parkAttempt:int, parkRev:int,
    answer:int, consumes:int, dispatches:int, eligible:int, input:int, terminal:int
  }
  type Input = { op:str, attempt:int, rev:int, cancel:bool }
  pure val base = { rev:7, high:2, slot:0, attempt:0, phase:0, parkAttempt:0, parkRev:0,
                    answer:0, consumes:0, dispatches:0, eligible:0, input:0, terminal:0 }
  var cur: State
  var prev: State
  var inp: Input
  var status: str

  // Eligibility is derived: only an answered live reservation may be dispatched.
  pure def settle(s:State): State = {
    val el = if (s.terminal == 0 and s.slot == 1 and s.phase == 2) 1 else 0
    { ...s, eligible:el, input:(if (el == 1) s.answer else 0) }
  }
  type Outcome = { s:State, status:str }
  pure def done(s:State, msg:str): Outcome = { s:s, status:msg }
  pure def refuse(s:State, msg:str): Outcome = { s:s, status:msg }

  pure def advance(s:State, a:Input): Outcome = {
    val n = { ...s, rev:s.rev+1 }
    val worker = Set("park","answer_true","answer_false","dispatch","success").contains(a.op)
    val want = if (a.op == "success") 2 else 1
    val closed = if (s.slot == 1) 4 else if (s.slot == 2) 5 else s.slot
    if (a.rev != s.rev) refuse(s, "Rejected_Revision")
    else if (s.terminal != 0) refuse(s, "Frozen")
    else if (worker and (a.attempt != s.attempt or s.slot != want)) refuse(s, "Stale")
    else if (a.op == "cancel" or a.cancel)
      done(settle({ ...n, terminal:5, slot:closed, phase:0, parkAttempt:0, parkRev:0, answer:0 }), "Prepared")
    else if (a.op == "poll") refuse(s, "Idle")
    else if (a.op == "reserve")
      (if (s.slot == 0) done(settle({ ...n, slot:1, high:s.high+1, attempt:s.high+1 }), "Prepared")
       else refuse(s, "Idle"))
    else if (a.op == "park")
      (if (s.phase == 0) done(settle({ ...n, phase:1, parkAttempt:s.attempt, parkRev:n.rev }), "Prepared")
       else refuse(s, "Stale"))
    else if (a.op == "answer_true" or a.op == "answer_false")
      (if (s.phase == 1) done(settle({ ...n, phase:2, answer:(if (a.op == "answer_true") 1 else 2),
                                         consumes:s.consumes+1 }), "Prepared")
       else refuse(s, "Stale"))
    else if (a.op == "recover")
      (if (s.slot == 2) done(settle({ ...n, terminal:7, slot:5, phase:0, parkAttempt:0, parkRev:0, answer:0 }), "Prepared")
       else if (s.slot == 1 and s.phase != 1)
         done(settle({ ...n, high:s.high+1, attempt:s.high+1 }), "Prepared")
       else refuse(s, "Idle"))
    else if (a.op == "dispatch")
      (if (s.phase == 2) done(settle({ ...n, slot:2, dispatches:s.dispatches+1 }), "Prepared")
       else refuse(s, "Stale"))
    else done(settle({ ...n, slot:3, phase:0, parkAttempt:0, parkRev:0, answer:0 }), "Prepared")
  }

  action start = all { cur'=base, prev'=base, status'="Created",
    inp'={op:"init", attempt:0, rev:0, cancel:false} }
  action init = start
  def req(op:str): Input = { op:op, attempt:cur.attempt, rev:cur.rev, cancel:false }
  action act(a:Input): bool = {
    val d = advance(cur, a)
    all { cur'=d.s, prev'=cur, inp'=a, status'=d.status }
  }
  action go(op:str): bool = act(req(op))
  action step = {
    nondet k = 0.to(17).oneOf()
    val planned_op = if (cur.slot == 0) "reserve"
      else if (cur.slot == 1 and cur.phase == 0) "park"
      else if (cur.slot == 1 and cur.phase == 1) (if (k % 2 == 0) "answer_true" else "answer_false")
      else if (cur.slot == 1) "dispatch"
      else if (cur.slot == 2) "success"
      else "poll"
    val a = if (cur.slot >= 3) req("poll")
      else if (k < 9) req(planned_op)
      else if (k == 9) req("recover")
      else if (k == 10) { ...req(planned_op), attempt:cur.attempt+1 }
      else if (k == 11) req("answer_true")
      else if (k == 12) req("answer_false")
      else if (k == 13) req("dispatch")
      else if (k == 14) req("park")
      else if (k == 15) req("cancel")
      else if (k == 16) { ...req(planned_op), rev:cur.rev-1 }
      else { ...req(planned_op), cancel:true }
    act(a)
  }

  val safe = and {
    cur.consumes <= 1, cur.dispatches <= cur.consumes, cur.eligible <= 1,
    cur.high <= 2*(cur.rev-1),
    cur.eligible == 1 implies (cur.consumes == 1 and cur.dispatches == 0 and cur.phase == 2),
    cur.phase == 1 implies (cur.eligible == 0 and cur.consumes == 0 and cur.answer == 0),
    cur.phase == 2 implies (cur.answer != 0 and cur.consumes == 1),
    cur.phase == 0 implies (cur.answer == 0 and cur.parkAttempt == 0),
    cur.terminal != 0 implies (cur.eligible == 0 and cur.phase == 0),
    prev.consumes == 1 implies (cur.consumes == 1 and (cur.phase == 0 or cur.answer == prev.answer)),
    prev.terminal == 0 or cur == prev,
    status == "Created" or status == "Prepared" or cur == prev
  }

  action pending = start.then(go("reserve")).then(go("park"))
  run answer_true_run = pending.then(go("answer_true"))
    .expect(safe and cur.eligible == 1 and cur.input == 1)
    .then(go("dispatch")).expect(safe and cur.input == 0 and cur.dispatches == 1)
    .then(go("success")).expect(safe and cur.slot == 3 and cur.consumes == 1 and cur.phase == 0)
  run answer_false_run = pending.then(go("answer_false"))
    .expect(safe and cur.eligible == 1 and cur.input == 2)
    .then(go("dispatch")).then(go("success")).expect(safe and cur.slot == 3)
  run pending_run = pending.expect(safe and cur.phase == 1 and cur.eligible == 0 and cur.parkAttempt == 3)
    .then(go("dispatch")).expect(status == "Stale" and cur == prev)
    .then(go("poll")).expect(status == "Idle" and cur == prev)
  run stale_attempt_run = pending.then(act({ ...req("answer_true"), attempt:cur.attempt+1 }))
    .expect(safe and status == "Stale" and cur.phase == 1 and cur.consumes == 0)
  run stale_revision_run = pending.then(act({ ...req("answer_true"), rev:cur.rev-1 }))
    .expect(safe and status == "Rejected_Revision" and cur.phase == 1)
  run double_consume_run = pending.then(go("answer_true")).then(go("answer_false"))
    .expect(safe and status == "Stale" and cur.answer == 1 and cur.consumes == 1)
    .then(go("answer_true")).expect(status == "Stale" and cur.consumes == 1)
  run takeover_pending_run = pending.then(go("recover"))
    .expect(safe and status == "Idle" and cur == prev and cur.attempt == 3)
  run takeover_answered_run = pending.then(go("answer_false")).then(go("recover"))
    .expect(safe and status == "Prepared" and cur.answer == 2 and cur.input == 2
            and cur.attempt == 4 and cur.consumes == 1)
    .then(go("dispatch")).then(go("success")).expect(safe and cur.slot == 3)
  run pre_park_takeover_run = start.then(go("reserve")).then(go("recover")).then(go("park"))
    .expect(safe and cur.phase == 1 and cur.parkAttempt == 4 and cur.attempt == 4)
  run duplicate_park_run = pending.then(go("park")).expect(safe and status == "Stale" and cur == prev)
  run cancel_run = pending.then(go("cancel")).expect(safe and cur.terminal == 5 and cur.slot == 4)
    .then(go("answer_true")).expect(status == "Frozen" and cur.consumes == 0 and cur.eligible == 0)
  run cancel_after_answer_run = pending.then(go("answer_true")).then(go("cancel"))
    .expect(safe and cur.terminal == 5 and cur.slot == 4 and cur.eligible == 0 and cur.dispatches == 0)
  run ambiguous_run = pending.then(go("answer_true")).then(go("dispatch")).then(go("recover"))
    .expect(safe and cur.terminal == 7 and cur.slot == 5 and cur.dispatches == 1)
  run direct_dispatch_run = start.then(go("reserve")).then(go("dispatch"))
    .expect(safe and status == "Stale" and cur.slot == 1 and cur.dispatches == 0)
}
