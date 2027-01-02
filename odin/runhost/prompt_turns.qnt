// The final issue of one monitored prompt turn and the classification of its
// joined worker. One right per process: it needs an acknowledged dispatch and
// every guard, and it is consumed once. A reopened process has no
// acknowledgement. slot: 0 fresh, 1 held, 2 spent. outcome of join: 0 clean
// refusal, 1 truncation, 2 refusal with failed cleanup, 3 completed, 4 refusal
// with an unknown outcome. elapsed is time since the run start under the
// unchanged deadline D = 600000.
module prompt_turns {
  type State = {
    ack:int, owner:int, consent:int, cancel:int, clock:int, input:int,
    stopped:int, elapsed:int, slot:int, issues:int, turn:int, joined:int,
    outcome:int, refused:int
  }
  type Input = { op:str, arg:int }
  type Decision = { s:State, status:str }
  var cur: State
  var inp: Input
  var status: str

  pure val deadline = 600000
  pure val turnCap = 300000
  pure val fresh: State = {
    ack:0, owner:1, consent:1, cancel:0, clock:1, input:1, stopped:0, elapsed:0,
    slot:0, issues:0, turn:0, joined:0, outcome:0, refused:0
  }
  pure def elapsedAt(i:int): int =
    if (i == 0) 0 else if (i == 1) 300000 else if (i == 2) 400000
    else if (i == 3) 599999 else 600000

  pure def allowed(s:State): bool = and {
    s.ack == 1, s.owner == 1, s.consent == 1, s.clock == 1, s.input == 1,
    s.cancel == 0, s.stopped == 0, s.elapsed < deadline
  }

  pure def withhold(s:State, i:int): State =
    if (i == 0) { ...s, owner:0 }
    else if (i == 1) { ...s, cancel:1 }
    else if (i == 2) { ...s, clock:0 }
    else if (i == 3) { ...s, input:0 }
    else { ...s, stopped:1 }

  pure def advance(s:State, a:Input): Decision =
    if (a.op == "acknowledge") { s:{ ...s, ack:1 }, status:"Ready" }
    else if (a.op == "deny") { s:withhold(s, a.arg), status:"Ready" }
    else if (a.op == "revoke") { s:{ ...s, consent:0 }, status:"Ready" }
    else if (a.op == "wait") { s:{ ...s, elapsed:elapsedAt(a.arg) }, status:"Ready" }
    else if (a.op == "issue") (
      if (s.slot == 0 and allowed(s)) {
        s:{ ...s, slot:1, issues:s.issues+1,
          turn:(if (deadline - s.elapsed < turnCap) deadline - s.elapsed else turnCap) },
        status:"Issued"
      }
      else { s:s, status:"Denied" }
    )
    else if (a.op == "join") (
      if (s.slot == 1) { s:{ ...s, joined:1, outcome:a.arg, refused:0 }, status:"Ready" }
      else { s:s, status:"Idle" }
    )
    else if (a.op == "classify") (
      if (s.joined == 1) { s:{ ...s, refused:(if (s.outcome == 0) 1 else 0) }, status:"Ready" }
      else { s:s, status:"Idle" }
    )
    else if (a.op == "consume") (
      if (s.slot == 1 and s.joined == 1) { s:{ ...s, slot:2 }, status:"Ready" }
      else { s:s, status:"Idle" }
    )
    else { s:{ ...fresh, elapsed:s.elapsed, issues:s.issues }, status:"Ready" }

  action init = all { cur'=fresh, inp'={ op:"init", arg:0 }, status'="Ready" }
  action act(op:str, arg:int): bool = {
    val d = advance(cur, { op:op, arg:arg })
    all { cur'=d.s, inp'={ op:op, arg:arg }, status'=d.status }
  }
  action step = {
    nondet a = 0.to(4).oneOf()
    any {
      act("acknowledge", 0), act("deny", a), act("revoke", 0), act("wait", a),
      act("issue", 0), act("join", a), act("classify", 0), act("consume", 0),
      act("reopen", 0)
    }
  }

  val safe = and {
    cur.turn <= turnCap,
    cur.slot != 0 implies (cur.ack == 1 and cur.turn > 0 and cur.issues > 0),
    cur.refused == 1 implies (cur.outcome == 0 and cur.joined == 1),
    cur.joined == 1 implies cur.slot != 0
  }

  run issued_run = init.then(act("acknowledge", 0)).then(act("issue", 0))
    .expect(safe and status == "Issued" and cur.turn == 300000)
    .then(act("join", 0)).then(act("classify", 0)).expect(safe and cur.refused == 1)
    .then(act("consume", 0)).expect(safe and cur.slot == 2)
  run unacknowledged_run = init.then(act("issue", 0))
    .expect(safe and status == "Denied" and cur.issues == 0)
    .then(act("acknowledge", 0)).then(act("issue", 0)).expect(status == "Issued")
  run unowned_run = init.then(act("acknowledge", 0)).then(act("deny", 0))
    .then(act("issue", 0)).expect(safe and status == "Denied" and cur.issues == 0)
  run reuse_run = init.then(act("acknowledge", 0)).then(act("issue", 0))
    .then(act("issue", 0)).expect(safe and status == "Denied" and cur.issues == 1)
    .then(act("join", 3)).then(act("consume", 0)).then(act("issue", 0))
    .expect(safe and status == "Denied" and cur.issues == 1 and cur.slot == 2)
  run truncation_run = init.then(act("acknowledge", 0)).then(act("issue", 0))
    .then(act("join", 1)).then(act("classify", 0)).expect(safe and cur.refused == 0)
  run unclean_run = init.then(act("acknowledge", 0)).then(act("issue", 0))
    .then(act("join", 2)).then(act("classify", 0)).expect(safe and cur.refused == 0)
    .then(act("join", 4)).then(act("classify", 0)).expect(safe and cur.refused == 0)
  run reopen_run = init.then(act("acknowledge", 0)).then(act("issue", 0))
    .then(act("reopen", 0)).then(act("issue", 0))
    .expect(safe and status == "Denied" and cur.issues == 1)
  run revoke_run = init.then(act("acknowledge", 0)).then(act("revoke", 0))
    .then(act("issue", 0)).expect(safe and status == "Denied")
  run guards_run = init.then(act("acknowledge", 0)).then(act("deny", 1))
    .then(act("issue", 0)).expect(status == "Denied")
    .then(act("reopen", 0)).then(act("acknowledge", 0)).then(act("deny", 2))
    .then(act("issue", 0)).expect(status == "Denied")
    .then(act("reopen", 0)).then(act("acknowledge", 0)).then(act("deny", 3))
    .then(act("issue", 0)).expect(status == "Denied")
    .then(act("reopen", 0)).then(act("acknowledge", 0)).then(act("deny", 4))
    .then(act("issue", 0)).expect(safe and status == "Denied" and cur.issues == 0)
  run deadline_run = init.then(act("acknowledge", 0)).then(act("wait", 4))
    .then(act("issue", 0)).expect(status == "Denied")
    .then(act("wait", 3)).then(act("issue", 0))
    .expect(safe and status == "Issued" and cur.turn == 1)
}
