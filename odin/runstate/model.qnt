// Independent four-ticket DAG. Seed -> [left,right] -> sink, width 2.
// Slot states: 0 unissued, 1 reserved, 2 dispatched, 3 success, 4 failure,
// 5 proved unlaunched, 6 uncertain. Each slot retains the attempt at dispatch.
// Time is sampled in ms with budget 40 and stall interval 5.
module model {
  type State = {
    id:int, budget:int, rev:int, clock:int, high:int, used:int, terminal:int,
    decisive:int, joins:int, phase:List[int], attempt:List[int],
    dispatched:List[int], progress:List[int], closed:List[int], result:List[int]
  }
  type Input = { op:str, id:int, budget:int, rev:int, slot:int, attempt:int, now:int, cancel:bool }
  pure val zeros = List(0,0,0,0)
  pure val blank = {id:0,budget:0,rev:0,clock:0,high:0,used:0,terminal:0,decisive:0,
    joins:0,phase:zeros,attempt:zeros,dispatched:zeros,progress:zeros,closed:zeros,result:zeros}
  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def changed(s) = {s:s, status:"Prepared"}
  pure def refuse(s, msg) = {s:s, status:msg}
  pure def finishRun(s:State, cause:int, serial:int): State = {
    val ph = s.phase.foldl(List(),(xs,x) => xs.append(if (x == 1) 5 else if (x == 2) 6 else x))
    val closed = range(0,4).foldl(List(),(xs,i) => xs.append(if (s.phase[i] == 1 or s.phase[i] == 2) s.rev else s.closed[i]))
    { ...s, phase:ph, closed:closed, progress:zeros, terminal:cause, decisive:serial }
  }
  pure def reserve(s, n) = {
    val ready = s.used == 0 or (s.used == 1 and s.phase[0] == 3) or
                s.used == 2 or (s.used == 3 and s.joins == 1)
    if (not(ready)) refuse(s,"Idle")
    else if (s.used == s.budget or (s.used == 1 and s.budget < 3)) changed(finishRun(n,3,0))
    else changed({ ...n, used:s.used+1, high:s.high+1, phase:s.phase.replaceAt(s.used,1),
                   attempt:s.attempt.replaceAt(s.used,s.high+1) })
  }
  pure def recover(s, n) = {
    val renew = range(0,4).foldl(n,(acc,i) =>
      if (s.phase[i] == 1) { ...acc, high:acc.high+1, attempt:acc.attempt.replaceAt(i,acc.high+1) }
      else acc)
    if (s.phase.indices().exists(i => s.phase[i] == 2)) changed(finishRun(n,7,0))
    else if (renew.high == s.high) refuse(s,"Idle")
    else changed(renew)
  }
  pure def advance(s:State, a:Input): {s:State,status:str} = {
    val i = a.slot
    val worker = Set("dispatch","progress","success","fail","lost").contains(a.op)
    val matchPhase = if (a.op == "dispatch") 1 else 2
    val n = { ...s, rev:s.rev+1, clock:if (a.now < s.clock) s.clock else a.now }
    val overdue = range(0,4).foldl(0,(k,j) =>
      if (k == 0 and s.phase[j] == 2 and a.now >= s.progress[j]+5) j+1 else k)
    if (a.id != s.id) refuse(s,"Rejected_Identity")
    else if (a.rev != s.rev) refuse(s,"Rejected_Revision")
    else if (s.terminal != 0) refuse(s,"Frozen")
    else if (worker and (a.attempt != s.attempt[i] or s.phase[i] != matchPhase)) refuse(s,"Stale")
    else if (a.op == "cancel" or a.cancel) changed(finishRun(n,5,0))
    else if (a.now < s.clock or a.now >= 40) changed(finishRun(n,4,0))
    else if (overdue > 0) changed(finishRun(n,6,overdue))
    else if (a.op == "poll") refuse(s,"Idle")
    else if (a.op == "reserve") reserve(s,n)
    else if (a.op == "recover") recover(s,n)
    else if (a.op == "dispatch")
      changed({ ...n, phase:s.phase.replaceAt(i,2), dispatched:s.dispatched.replaceAt(i,a.attempt),
                progress:s.progress.replaceAt(i,a.now) })
    else if (a.op == "progress")
      (if (a.now == s.progress[i]) refuse(s,"Idle") else changed({ ...n, progress:s.progress.replaceAt(i,a.now) }))
    else if (a.op == "lost") changed(finishRun(n,7,i+1))
    else {
      val good = a.op == "success"
      val done = { ...n, phase:s.phase.replaceAt(i,if (good) 3 else 4),
        progress:s.progress.replaceAt(i,0), closed:s.closed.replaceAt(i,n.rev),
        result:s.result.replaceAt(i,if (good) i+1 else 0) }
      if (not(good)) changed(finishRun(done,2,i+1))
      else if (i == 3) changed(finishRun(done,1,4))
      else if (done.phase[1] == 3 and done.phase[2] == 3) changed({ ...done, joins:1 })
      else changed(done)
    }
  }

  action start(id, budget) = {
    val initial = { ...blank,id:id,budget:budget,rev:1 }
    all { cur'=initial, prev'=blank, status'="Created",
      inp'={op:"init",id:id,budget:budget,rev:0,slot:0,attempt:0,now:0,cancel:false} }
  }
  action init = {
    nondet id = 1.to(2).oneOf()
    nondet budget = Set(2,3,4).oneOf()
    start(id,budget)
  }
  def req(op, i) = {op:op,id:cur.id,budget:cur.budget,rev:cur.rev,
                    slot:i,attempt:cur.attempt[i],now:cur.clock,cancel:false}
  action act(a) = {
    val d = advance(cur,a)
    all { cur'=d.s, prev'=cur, inp'=a, status'=d.status }
  }
  action go(op, i) = act(req(op,i))
  action step = {
    nondet i = 0.to(3).oneOf()
    nondet k = 0.to(33).oneOf()
    nondet op = Set("reserve","dispatch","progress","success","fail","lost","poll","cancel","recover").oneOf()
    val fresh = if (cur.phase[0] < 3) 0 else if (cur.used < 3) cur.used
      else if (cur.phase[1] < 3 and cur.phase[2] < 3) 1+i%2
      else if (cur.phase[1] < 3) 1 else if (cur.phase[2] < 3) 2 else 3
    val nextOp = if (cur.phase[fresh] == 0) "reserve" else if (cur.phase[fresh] == 1) "dispatch" else "success"
    val work = req(nextOp,fresh)
    val a = if (k < 17) work else if (k < 20) req(op,i)
      else if (k < 22) req("recover",0)
      else if (k == 22) { ...work,id:3-cur.id }
      else if (k == 23) { ...work,rev:cur.rev-1 }
      else if (k == 24) { ...work,attempt:0 }
      else if (k == 25) { ...work,now:40 }
      else if (k == 26) { ...work,now:cur.clock+5 }
      else if (k == 27) req("cancel",0)
      else if (k == 28) req("fail",fresh)
      else if (k == 29) req("lost",fresh)
      else if (k == 30) { ...work, cancel:true }
      else if (k == 31 and cur.clock > 0) { ...work, now:cur.clock-1 }
      else { ...req("progress",fresh),now:cur.clock+1 }
    act(a)
  }

  val safe = and {
    cur.used <= cur.budget, cur.joins <= 1, cur.high <= 2*(cur.rev-1),
    cur.phase.indices().forall(i => and {
      (cur.phase[i] != 0) == (i < cur.used),
      (cur.phase[i] == 3) == (cur.result[i] == i+1),
      cur.terminal == 0 or (cur.phase[i] != 1 and cur.phase[i] != 2),
      prev.dispatched[i] == 0 or (cur.dispatched[i] == prev.dispatched[i] and
        cur.attempt[i] == prev.attempt[i] and cur.phase[i] != 1),
      prev.closed[i] == 0 or (cur.closed[i] == prev.closed[i] and cur.phase[i] == prev.phase[i])
    }),
    (cur.joins == 1) == (cur.phase[1] == 3 and cur.phase[2] == 3),
    (cur.terminal == 1) == (cur.phase[3] == 3),
    prev.terminal == 0 or cur == prev,
    status == "Created" or status == "Prepared" or cur == prev
  }
  action seed = start(1,4).then(go("reserve",0)).then(go("dispatch",0)).then(go("success",0))
  action pair = seed.then(go("reserve",1)).then(go("reserve",2))
  action both = pair.then(go("dispatch",1)).then(go("dispatch",2))
  action sink = go("reserve",3).then(go("dispatch",3)).then(go("success",3))
  run reverse_run = both.then(go("success",2)).then(go("success",1)).then(sink)
    .expect(safe and cur.terminal == 1)
  run forward_run = both.then(go("success",1)).then(go("success",2)).then(sink)
    .then(go("success",3)).expect(safe and status == "Frozen")
  run takeover_run = pair.then(go("recover",0)).then(act({ ...req("dispatch",1),attempt:2 }))
    .expect(status == "Stale").then(go("dispatch",2)).then(go("recover",0))
    .expect(safe and cur.phase[1] == 5 and cur.phase[2] == 6 and cur.terminal == 7)
  run duplicate_run = both.then(go("success",1)).then(go("success",1)).expect(status == "Stale")
    .then(go("fail",2)).expect(safe and cur.terminal == 2)
  run stall_run = both.then(act({ ...req("poll",0),now:5 })).expect(safe and cur.decisive == 2 and cur.terminal == 6)
  run timeout_run = both.then(act({ ...req("recover",0),now:40 })).expect(safe and cur.terminal == 4)
  run cancel_run = both.then(act({ ...req("cancel",0),now:40 })).expect(safe and cur.terminal == 5)
  run lost_run = both.then(go("lost",2))
    .expect(safe and cur.terminal == 7 and cur.decisive == 3 and cur.phase == List(3,6,6,0))
  run regression_run = pair.then(act({ ...req("dispatch",1),now:3 }))
    .then(act({ ...req("success",1),now:2 }))
    .expect(safe and cur.terminal == 4 and cur.clock == 3 and cur.result[1] == 0)
  run sampled_run = both.then(act({ ...req("success",1),now:40,cancel:true }))
    .expect(safe and cur.terminal == 5 and cur.decisive == 0 and cur.phase == List(3,6,6,0))
  run progress_run = pair.then(go("dispatch",1))
    .then(act({ ...req("progress",1),now:4 }))
    .expect(safe and status == "Prepared" and cur.progress[1] == 4)
    .then(go("progress",1)).expect(status == "Idle" and cur == prev)
    .then(act({ ...req("poll",0),now:5 })).expect(status == "Idle" and cur == prev)
    .then(act({ ...req("poll",0),now:9 })).expect(safe and cur.terminal == 6 and cur.decisive == 2)
  run budget_run = start(2,2).then(go("reserve",0)).then(go("dispatch",0)).then(go("success",0))
    .then(go("reserve",1)).expect(safe and cur.terminal == 3 and cur.used == 1)
}
