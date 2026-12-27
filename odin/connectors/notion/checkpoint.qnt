// The durable prefix and volatile permission for three chunks and two owners.
// Grant, binding, remote evidence, persistence and cancellation are inputs.
module checkpoint {
  type State = { phase:int, ordinal:int, chunks:int, owner:int, issues:int, sends:int, live:bool, sent:bool }
  type Input = { op:str, owner:int, binding:bool, grant:bool, remote:bool, durable:bool, cancelled:bool }
  type Result = { state:State, accepted:bool }

  pure val base = { phase:1, ordinal:0, chunks:3, owner:0, issues:0, sends:0, live:false, sent:false }
  var cur: State
  var prev: State
  var inp: Input
  var accepted: bool

  pure def request(op:str, owner:int): Input =
    { op:op, owner:owner, binding:true, grant:true, remote:true, durable:true, cancelled:false }

  pure def acceptedState(s:State): Result = { state:s, accepted:true }

  pure def apply(s:State, a:Input): Result = {
    val allowed = a.binding and a.grant and not(a.cancelled)
    val held = s.owner == a.owner
      if (a.op == "open" and s.owner == 0 and allowed)
        acceptedState({ ...s, owner:a.owner })
      else if ((a.op == "close" or a.op == "crash" or a.op == "loss") and held)
        acceptedState({ ...s, owner:0, live:false, sent:false })
      else if (a.op == "issue" and held and s.phase == 1 and allowed and a.remote and a.durable)
        acceptedState({ ...s, phase:2, issues:s.issues+1, live:true })
      else if (a.op == "send" and held and s.phase == 2 and s.live and not(s.sent) and allowed)
        acceptedState({ ...s, sends:s.sends+1, live:false, sent:true })
      else if (a.op == "ack" and held and s.phase == 2 and s.sent and allowed and a.remote and a.durable)
        acceptedState({ ...s, phase:(if (s.ordinal == 2) 3 else 1), ordinal:s.ordinal+1, sent:false })
      else { state:s, accepted:false }
  }

  action init = all { cur'=base, prev'=base, inp'=request("init", 0), accepted'=true }
  action act(a:Input): bool = {
    val result = apply(cur, a)
    all { cur'=result.state, prev'=cur, inp'=a, accepted'=result.accepted }
  }
  action go(op:str, owner:int): bool = act(request(op, owner))

  action step = {
    nondet owner = Set(1, 2).oneOf()
    nondet op = Set("open", "close", "crash", "loss", "issue", "send", "ack").oneOf()
    nondet fault = Set(0, 1, 2, 3, 4, 5).oneOf()
    act({ ...request(op, owner), binding:fault != 1, grant:fault != 2,
          remote:fault != 3, durable:fault != 4, cancelled:fault == 5 })
  }

  val prefix = all {
    0 <= cur.ordinal, cur.ordinal <= cur.chunks, (cur.phase == 3) == (cur.ordinal == cur.chunks),
    cur.issues == cur.ordinal + (if (cur.phase == 2) 1 else 0),
    cur.ordinal <= cur.sends, cur.sends <= cur.issues,
  }
  val exclusive = all {
    Set(0, 1, 2).contains(cur.owner),
    not(cur.live and cur.sent),
    (cur.live or cur.sent) implies (cur.owner != 0 and cur.phase == 2),
    (accepted and inp.op == "open") implies (prev.owner == 0 and cur.owner == inp.owner)
  }
  val fenced = (cur.sends > prev.sends) implies all {
    accepted, inp.op == "send", prev.live, prev.owner == inp.owner,
    prev.issues == prev.sends + 1, inp.binding, inp.grant, not(inp.cancelled)
  }
  val terminal = (prev.phase == 3) implies
    (cur.phase == 3 and cur.ordinal == prev.ordinal and cur.issues == prev.issues and cur.sends == prev.sends)
  val safe = prefix and exclusive and fenced and terminal

  action owned = init.then(go("open", 1))
  action sent = go("issue", 1).then(go("send", 1))
  action chunk = sent.then(go("ack", 1))
  run restart_run = owned.then(chunk).then(chunk).then(go("crash", 1))
    .then(go("open", 2)).then(go("issue", 2)).then(go("send", 2)).then(go("ack", 2))
    .then(go("issue", 2)).expect(safe and not(accepted) and cur.ordinal == 3)
  run loss_run = owned.then(sent).then(go("loss", 1)).then(go("open", 2))
    .then(go("send", 2)).expect(safe and not(accepted) and cur.sends == 1)
  run beforeSend_run = owned.then(go("issue", 1)).then(go("crash", 1)).then(go("open", 2))
    .then(go("send", 2)).expect(safe and not(accepted) and cur.sends == 0)
  run occupied_run = owned.then(go("open", 2)).expect(safe and not(accepted))
    .then(go("issue", 2)).expect(safe and not(accepted))
  run unauthorized_run = init.then(act({ ...request("open", 2), binding:false })).expect(safe and not(accepted))
    .then(go("open", 1)).then(go("issue", 1))
    .then(act({ ...request("send", 1), grant:false })).expect(safe and not(accepted))
    .then(act({ ...request("send", 1), cancelled:true })).expect(safe and not(accepted))
  run remote_run = owned.then(act({ ...request("issue", 1), remote:false })).expect(safe and not(accepted))
    .then(sent).then(act({ ...request("ack", 1), remote:false })).expect(safe and not(accepted))
  run failedFlush_run = owned.then(act({ ...request("issue", 1), durable:false })).expect(safe and not(accepted))
    .then(chunk).then(sent).then(act({ ...request("ack", 1), durable:false })).expect(safe and not(accepted))
}
