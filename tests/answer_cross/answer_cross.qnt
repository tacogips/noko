// RC2 cross-channel answer consumption and join recovery.
// Two contenders (cli and svc) observe the same parked head and submit.
// The model starts after the seed and the accepted left sibling.
// slot is the questioned ticket (0 unissued, 1 reserved, 2 dispatched,
// 3 success, 4 unlaunched, 5 uncertain). stage is the join step (0 unissued,
// 1 reserved, 2 dispatched, 3 closed). phase is 0 none, 1 pending, 2 answered.
// Booleans are coded 0 none, 1 true, 2 false. joined is 0 none, 1 left then
// true, 2 left then false. terminal is 0 live, 1 succeeded, 5 cancelled,
// 7 ambiguous.
// attempt is the attempt of the one active reservation.
module answer_cross {
  type State = {
    rev:int, high:int, slot:int, stage:int, attempt:int, phase:int, parkRev:int, answer:int,
    consumed:int, consumes:int, claims:int, completions:int, input:int, sibling:int, joined:int,
    terminal:int, cliRev:int, cliAttempt:int, svcRev:int, svcAttempt:int
  }
  type Input = { op:str, who:str, attempt:int, rev:int, value:int }
  pure val base = { rev:7, high:2, slot:0, stage:0, attempt:0, phase:0, parkRev:0, answer:0,
                    consumed:0, consumes:0, claims:0, completions:0, input:0, sibling:1, joined:0,
                    terminal:0, cliRev:0, cliAttempt:0, svcRev:0, svcAttempt:0 }
  var cur: State
  var prev: State
  var inp: Input
  var status: str

  // The typed input exists only on an eligible questioned reservation.
  pure def settle(s:State): State =
    { ...s, input:(if (s.terminal == 0 and s.slot == 1 and s.phase == 2) s.answer else 0) }
  type Outcome = { s:State, status:str }
  pure def done(s:State): Outcome = { s:settle(s), status:"Prepared" }
  pure def keep(s:State, msg:str): Outcome = { s:s, status:msg }

  pure def activePhase(s:State): int =
    if (s.slot == 1 or s.stage == 1) 1 else if (s.slot == 2 or s.stage == 2) 2 else 0

  pure def closeAll(s:State, cause:int): State = {
    ...s, terminal:cause, attempt:0, phase:0, parkRev:0, answer:0, joined:0,
    slot:(if (s.slot == 1) 4 else if (s.slot == 2) 5 else s.slot),
    stage:(if (s.stage == 1 or s.stage == 2) 3 else s.stage)
  }

  pure def advance(s:State, a:Input): Outcome = {
    val n = { ...s, rev:s.rev+1 }
    val keyed = Set("park","answer","dispatch","success").contains(a.op)
    val want = if (a.op == "success") 2 else 1
    if (a.op == "observe")
      { s:(if (a.who == "cli") { ...s, cliRev:s.parkRev, cliAttempt:s.attempt }
           else { ...s, svcRev:s.parkRev, svcAttempt:s.attempt }), status:"Observed" }
    else if (a.rev != s.rev) keep(s, "Rejected_Revision")
    else if (s.terminal != 0) keep(s, "Frozen")
    else if (keyed and (a.attempt != s.attempt or activePhase(s) != want)) keep(s, "Stale")
    else if (a.op == "answer" and (s.slot != 1 or s.phase != 1)) keep(s, "Stale")
    else if (a.op == "park" and (s.slot != 1 or s.phase != 0)) keep(s, "Stale")
    else if (a.op == "dispatch" and s.slot == 1 and s.phase != 2) keep(s, "Stale")
    else if (a.op == "cancel") done(closeAll(n, 5))
    else if (a.op == "poll") keep(s, "Idle")
    else if (a.op == "recover" and (activePhase(s) == 0 or s.phase == 1)) keep(s, "Idle")
    else if (a.op == "recover" and activePhase(s) == 2) done(closeAll(n, 7))
    else if (a.op == "recover") done({ ...n, high:s.high+1, attempt:s.high+1 })
    else if (a.op == "reserve")
      (if (s.slot == 0) done({ ...n, slot:1, high:s.high+1, attempt:s.high+1 })
       else if (s.slot == 3 and s.stage == 0) done({ ...n, stage:1, high:s.high+1, attempt:s.high+1 })
       else keep(s, "Idle"))
    else if (a.op == "park") done({ ...n, phase:1, parkRev:n.rev })
    else if (a.op == "answer")
      done({ ...n, phase:2, answer:a.value, consumed:a.value, consumes:s.consumes+1 })
    else if (a.op == "dispatch")
      (if (s.slot == 1) done({ ...n, slot:2, claims:s.claims+1 }) else done({ ...n, stage:2 }))
    else if (s.slot == 2)
      done({ ...n, slot:3, attempt:0, phase:0, parkRev:0, answer:0,
             completions:s.completions+1, joined:s.consumed })
    else done({ ...n, stage:3, attempt:0, terminal:1 })
  }

  action start = all { cur'=base, prev'=base, status'="Created",
    inp'={ op:"init", who:"host", attempt:0, rev:0, value:0 } }
  action init = start
  def req(op:str): Input = { op:op, who:"host", attempt:cur.attempt, rev:cur.rev, value:0 }
  def seenRev(who:str): int = if (who == "cli") cur.cliRev else cur.svcRev
  def seenAttempt(who:str): int = if (who == "cli") cur.cliAttempt else cur.svcAttempt
  // A contender submits what it observed, not what the head is now.
  def ans(who:str, value:int): Input =
    { op:"answer", who:who, attempt:seenAttempt(who), rev:seenRev(who), value:value }
  action act(a:Input): bool = {
    val d = advance(cur, a)
    all { cur'=d.s, prev'=cur, inp'=a, status'=d.status }
  }
  action go(op:str): bool = act(req(op))
  action observe(who:str): bool = act({ ...req("observe"), who:who })
  action submit(who:str, value:int): bool = act(ans(who, value))

  action step = {
    nondet k = 0.to(15).oneOf()
    nondet who = Set("cli", "svc").oneOf()
    nondet value = 1.to(2).oneOf()
    val planned = if (activePhase(cur) == 2) "success"
      else if (cur.slot == 0 or (cur.slot == 3 and cur.stage == 0)) "reserve"
      else if (cur.slot == 1 and cur.phase == 0) "park"
      else if (activePhase(cur) == 1) "dispatch"
      else "poll"
    val a = if (cur.phase == 1 and k < 5) { ...req("observe"), who:who }
      else if (cur.phase == 1 and k < 10) ans(who, value)
      else if (k < 9) req(planned)
      else if (k == 9) req("recover")
      else if (k == 10) { ...req(planned), attempt:cur.attempt+1 }
      else if (k == 11) { ...req(planned), rev:cur.rev-1 }
      else if (k == 12) ans(who, value)
      else if (k == 13) { ...req("answer"), who:who, value:value }
      else if (k == 14) req("cancel")
      else req(planned)
    act(a)
  }

  val safe = and {
    cur.completions <= cur.claims, cur.claims <= cur.consumes, cur.consumes <= 1,
    (cur.consumes == 0) iff (cur.consumed == 0),
    cur.sibling == 1,
    cur.joined == 0 or (cur.completions == 1 and cur.joined == cur.consumed),
    cur.terminal != 1 or (cur.completions == 1 and cur.stage == 3),
    cur.input == 0 or (cur.input == cur.consumed and cur.claims == 0),
    cur.phase == 1 implies (cur.consumes == 0 and cur.answer == 0),
    prev.consumed == 0 or cur.consumed == prev.consumed,
    status == "Created" or status == "Prepared" or status == "Observed" or cur == prev
  }

  action parked = start.then(go("reserve")).then(go("park"))
  action claimed = parked.then(observe("cli")).then(submit("cli", 1)).then(go("dispatch"))
  action finish = go("dispatch").then(go("success")).then(go("reserve"))
    .then(go("dispatch")).then(go("success"))

  run cli_true_run = parked.then(observe("cli")).then(submit("cli", 1))
    .expect(safe and cur.input == 1).then(finish)
    .expect(safe and cur.terminal == 1 and cur.joined == 1)
  run cli_false_run = parked.then(observe("cli")).then(submit("cli", 2))
    .expect(safe and cur.input == 2).then(finish)
    .expect(safe and cur.terminal == 1 and cur.joined == 2)
  run svc_true_run = parked.then(observe("svc")).then(submit("svc", 1))
    .expect(safe and cur.input == 1).then(finish)
    .expect(safe and cur.terminal == 1 and cur.joined == 1)
  run svc_false_run = parked.then(observe("svc")).then(submit("svc", 2))
    .expect(safe and cur.input == 2).then(finish)
    .expect(safe and cur.terminal == 1 and cur.joined == 2)
  run race_cli_wins_run = parked.then(observe("cli")).then(observe("svc"))
    .then(submit("cli", 1)).then(submit("svc", 1))
    .expect(safe and status == "Rejected_Revision" and cur.consumes == 1)
  run race_svc_wins_run = parked.then(observe("cli")).then(observe("svc"))
    .then(submit("svc", 2)).then(submit("cli", 1))
    .expect(safe and status == "Rejected_Revision" and cur.consumed == 2)
  run duplicate_run = parked.then(observe("cli")).then(submit("cli", 1))
    .then(act({ ...req("answer"), who:"svc", value:1 }))
    .expect(safe and status == "Stale" and cur.consumes == 1)
    .then(act({ ...req("answer"), who:"svc", value:2 }))
    .expect(safe and status == "Stale" and cur.consumed == 1)
  run stale_run = parked.then(act({ ...req("answer"), who:"cli", value:1, attempt:cur.attempt+1 }))
    .expect(safe and status == "Stale" and cur.phase == 1)
    .then(act({ ...req("answer"), who:"svc", value:1, rev:cur.rev-1 }))
    .expect(safe and status == "Rejected_Revision" and cur.consumes == 0)
  run replacement_run = start.then(go("reserve")).then(go("recover"))
    .expect(safe and cur.attempt == 4)
    .then(act({ ...req("park"), attempt:3 })).expect(status == "Stale")
    .then(go("park")).then(act({ ...req("answer"), who:"cli", value:1, attempt:3 }))
    .expect(safe and status == "Stale" and cur.consumes == 0)
    .then(observe("svc")).then(submit("svc", 1)).expect(safe and cur.consumes == 1)
  run cut_before_answer_run = parked.then(observe("cli")).then(go("recover"))
    .expect(safe and status == "Idle" and cur.attempt == 3)
    .then(submit("cli", 2)).expect(safe and cur.consumed == 2)
  run cut_after_answer_run = parked.then(observe("svc")).then(submit("svc", 2)).then(go("recover"))
    .expect(safe and cur.attempt == 4 and cur.input == 2)
    .then(act({ ...req("dispatch"), attempt:3 })).expect(status == "Stale")
    .then(finish).expect(safe and cur.terminal == 1 and cur.joined == 2)
  run receipt_run = claimed.then(go("success")).then(go("recover"))
    .expect(safe and status == "Idle" and cur.claims == 1)
    .then(go("reserve")).then(go("dispatch")).then(go("success"))
    .expect(safe and cur.terminal == 1 and cur.claims == 1)
  run ambiguous_run = claimed.then(go("recover"))
    .expect(safe and cur.terminal == 7 and cur.slot == 5 and cur.claims == 1)
    .then(go("dispatch")).expect(safe and status == "Frozen" and cur == prev)
    .then(go("recover")).expect(safe and status == "Frozen")
  run cancel_run = parked.then(observe("cli")).then(go("cancel"))
    .expect(safe and cur.terminal == 5 and cur.consumes == 0)
    .then(act({ ...req("answer"), who:"cli", value:1 })).expect(safe and status == "Frozen")
}
