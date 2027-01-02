// Independent finite model of the workboard store: two topics, three task
// slots, at most two locations per task and one comment. It never reads the
// implementation. The replay in odin/workboard/replay drives real on-disk
// stores with each action and compares every field below, and the order of
// children and lane rows, against the files re-read through fresh handles.
//
// Task identifiers are predicted here: a topic's anchor takes the next
// identifier when the topic gets its first item. Slots are model names only.
// Parent 0 means the topic anchor. Status numbers follow the lane order:
// 1 backlog 2 todo 3 in-progress 4 waiting-user 5 pending_review
// 8 blocked 9 done 10 cancelled.
// Fault cut 1..4 fails before the rename ("IO"), 5..7 after it
// ("Indeterminate", durable, handle must reopen).
module model {
  type Loc = { par:int, pos:int, prim:bool }
  type Task = { id:int, topic:int, status:int, rev:int, edit:int, loc:List[Loc] }
  type Comment = { present:bool, task:int, promoted:int }
  type State = { ver:int, next:int, anchor:List[int], t:List[Task], c:Comment, pend:bool }
  type Input = { op:str, slot:int, topic:int, par:int, tgt:int, rev:int, ver:int, cut:int }
  type Out = { s:State, st:str }

  pure val none: Task = { id:0, topic:0, status:0, rev:0, edit:0, loc:List() }
  pure val blank: State = { ver:0, next:1, anchor:List(0,0), t:List(none,none,none),
    c:{ present:false, task:0, promoted:0 }, pend:false }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, slot: int, topic: int, par: int, tgt: int, rev: int, ver: int, cut: int): Input =
    { op:op, slot:slot, topic:topic, par:par, tgt:tgt, rev:rev, ver:ver, cut:cut }
  pure def refuse(s: State, why: str): Out = { s:s, st:why }
  pure def ok(s: State): Out = { s:s, st:"Ok" }
  pure def has(s: State, i: int): bool = if (i >= 1 and i <= 3) s.t[i-1].id != 0 else false
  pure def topicOf(s: State, i: int): int = if (has(s, i)) s.t[i-1].topic else 0
  pure def pidOf(s: State, topic: int, par: int): int =
    if (par == 0) s.anchor[topic-1] else s.t[par-1].id
  pure def setTask(s: State, i: int, t: Task): State = { ...s, ver:s.ver+1, t:s.t.replaceAt(i-1, t) }
  pure def touch(s: State, t: Task): Task = { ...t, rev:t.rev+1, edit:s.ver+1 }
  pure def withTask(s: State, i: int, t: Task): Out = { s:setTask(s, i, t), st:"Ok" }

  pure def removeAt(l: List[Loc], k: int): List[Loc] =
    range(0, l.length()).foldl(List(), (acc, i) => if (i == k) acc else acc.append(l[i]))
  pure def locAt(l: List[Loc], par: int): int =
    range(0, l.length()).foldl(-1, (acc, i) => if (acc < 0 and l[i].par == par) i else acc)
  pure def primaryAt(l: List[Loc]): int =
    range(0, l.length()).foldl(-1, (acc, i) => if (acc < 0 and l[i].prim) i else acc)

  // Least (position, parent identifier) becomes primary.
  pure def before(s: State, topic: int, a: Loc, b: Loc): bool =
    a.pos < b.pos or (a.pos == b.pos and pidOf(s, topic, a.par) < pidOf(s, topic, b.par))
  pure def elect(s: State, topic: int, l: List[Loc]): List[Loc] =
    if (l.length() == 0) l
    else {
      val best = range(0, l.length()).foldl(0, (b, k) => if (before(s, topic, l[k], l[b])) k else b)
      l.replaceAt(best, { ...l[best], prim:true })
    }

  // Parent-local append position: zero, then the largest used plus one.
  pure def appendPos(s: State, topic: int, par: int): int = {
    val used = s.t.foldl(List(), (acc, t) =>
      if (t.id != 0 and t.topic == topic)
        t.loc.foldl(acc, (a, l) => if (l.par == par) a.append(l.pos) else a)
      else acc)
    if (used.length() == 0) 0 else used.foldl(0, (m, x) => if (x > m) x else m) + 1
  }

  // Every task reachable by walking up through all primary and secondary edges.
  pure def parentsOf(s: State, i: int): Set[int] =
    s.t[i-1].loc.foldl(Set(), (a, l) => if (l.par > 0) a.union(Set(l.par)) else a)
  pure def up1(s: State, a: Set[int]): Set[int] = a.fold(a, (acc, i) => acc.union(parentsOf(s, i)))
  pure def upward(s: State, start: int): Set[int] = up1(s, up1(s, up1(s, Set(start))))

  pure def parentCheck(s: State, i: int, par: int): str =
    if (par == i) "Invalid_Parent"
    else if (par > 0 and (not(has(s, par)) or topicOf(s, par) != s.t[i-1].topic)) "Invalid_Parent"
    else if (par > 0 and upward(s, par).contains(i)) "Cycle"
    else "Ok"

  pure def allowed(src: int, dst: int): bool =
    if (src == 1) Set(2, 3, 8, 10).contains(dst)
    else if (src == 2) Set(3, 8, 10).contains(dst)
    else if (src == 3) Set(3, 4, 9, 8, 10).contains(dst)
    else if (src == 4) Set(3, 8, 10).contains(dst)
    else if (src == 8) Set(2, 10).contains(dst)
    else false

  pure def doCreate(s: State, a: Input): Out =
    if (a.par > 0 and s.anchor[a.topic-1] == 0) refuse(s, "Missing_Topic")
    else if (a.par > 0 and (not(has(s, a.par)) or topicOf(s, a.par) != a.topic)) refuse(s, "Invalid_Parent")
    else {
      val fresh = s.anchor[a.topic-1] == 0
      val aid = if (fresh) s.next else s.anchor[a.topic-1]
      val tid = if (fresh) s.next + 1 else s.next
      val base = { ...s, anchor:s.anchor.replaceAt(a.topic-1, aid) }
      val place = { par:a.par, pos:appendPos(base, a.topic, a.par), prim:true }
      val t = { id:tid, topic:a.topic, status:1, rev:0, edit:s.ver+1, loc:List(place) }
      ok({ ...base, ver:s.ver+1, next:tid+1, t:s.t.replaceAt(a.slot-1, t) })
    }

  pure def doStatus(s: State, a: Input): Out =
    if (not(has(s, a.slot))) refuse(s, "Missing_Task")
    else if (a.rev != s.t[a.slot-1].rev) refuse(s, "Stale_Revision")
    else if (not(allowed(s.t[a.slot-1].status, a.tgt))) refuse(s, "Illegal_Transition")
    else withTask(s, a.slot, { ...touch(s, s.t[a.slot-1]), status:a.tgt })

  pure def doMove(s: State, a: Input): Out =
    if (not(has(s, a.slot))) refuse(s, "Missing_Task")
    else {
      val t = s.t[a.slot-1]
      val old = primaryAt(t.loc)
      if (a.op == "unplace") {
        if (old < 0) ok(s)
        else withTask(s, a.slot, { ...touch(s, t), loc:elect(s, t.topic, removeAt(t.loc, old)) })
      } else if (parentCheck(s, a.slot, a.par) != "Ok") refuse(s, parentCheck(s, a.slot, a.par))
      else {
        val ex = locAt(t.loc, a.par)
        if (ex >= 0 and ex == old) ok(s)
        else if (ex >= 0) {
          val raised = t.loc.replaceAt(ex, { ...t.loc[ex], prim:true })
          withTask(s, a.slot, { ...touch(s, t), loc:if (old >= 0) removeAt(raised, old) else raised })
        } else {
          val place = { par:a.par, pos:appendPos(s, t.topic, a.par), prim:true }
          withTask(s, a.slot, { ...touch(s, t), loc:if (old >= 0) t.loc.replaceAt(old, place) else t.loc.append(place) })
        }
      }
    }

  pure def doLocate(s: State, a: Input): Out =
    if (not(has(s, a.slot))) refuse(s, "Missing_Task")
    else if (parentCheck(s, a.slot, a.par) != "Ok") refuse(s, parentCheck(s, a.slot, a.par))
    else if (locAt(s.t[a.slot-1].loc, a.par) >= 0) ok(s)
    else {
      val t = s.t[a.slot-1]
      val place = { par:a.par, pos:appendPos(s, t.topic, a.par), prim:t.loc.length() == 0 }
      withTask(s, a.slot, { ...touch(s, t), loc:t.loc.append(place) })
    }

  pure def doUnlocate(s: State, a: Input): Out =
    if (not(has(s, a.slot))) refuse(s, "Missing_Task")
    else if (locAt(s.t[a.slot-1].loc, a.par) < 0) refuse(s, "Not_Located")
    else {
      val t = s.t[a.slot-1]
      val k = locAt(t.loc, a.par)
      val rest = removeAt(t.loc, k)
      withTask(s, a.slot, { ...touch(s, t), loc:if (t.loc[k].prim) elect(s, t.topic, rest) else rest })
    }

  pure def doComment(s: State, a: Input): Out =
    if (not(has(s, a.slot))) refuse(s, "Missing_Task")
    else ok({ ...s, ver:s.ver+1, c:{ present:true, task:a.slot, promoted:0 } })

  pure def doPromote(s: State, a: Input): Out =
    if (not(s.c.present)) refuse(s, "Missing_Comment")
    else if (not(has(s, a.slot))) refuse(s, "Missing_Task")
    else if (s.c.task != a.slot or topicOf(s, a.slot) != a.topic) refuse(s, "Scope_Mismatch")
    else if (s.c.promoted != 0) refuse(s, "Already_Promoted")
    else {
      val place = { par:a.slot, pos:appendPos(s, a.topic, a.slot), prim:true }
      val t = { id:s.next, topic:a.topic, status:1, rev:0, edit:s.ver+1, loc:List(place) }
      ok({ ...s, ver:s.ver+1, next:s.next+1, t:s.t.replaceAt(a.tgt-1, t),
           c:{ present:true, task:s.c.task, promoted:a.tgt } })
    }

  pure def exec(s: State, a: Input): Out =
    if (a.op == "create") doCreate(s, a)
    else if (a.op == "status") doStatus(s, a)
    else if (a.op == "move" or a.op == "unplace") doMove(s, a)
    else if (a.op == "locate") doLocate(s, a)
    else if (a.op == "unlocate") doUnlocate(s, a)
    else if (a.op == "comment") doComment(s, a)
    else if (a.op == "promote") doPromote(s, a)
    else refuse(s, "Invalid")

  // Reopen is the only action that clears an Indeterminate handle. A stale
  // expected version wins over every other rejection.
  pure def advance(s: State, a: Input): Out = {
    val r = exec(s, a)
    if (a.op == "reopen") ok({ ...s, pend:false })
    else if (s.pend) refuse(s, "Indeterminate")
    else if (a.ver != s.ver) refuse(s, "Stale_Version")
    else if (r.st != "Ok" or r.s == s) r
    else if (a.cut >= 1 and a.cut <= 4) refuse(s, "IO")
    else if (a.cut >= 5) { s:{ ...r.s, pend:true }, st:"Indeterminate" }
    else r
  }

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0, 0, 0), status' = "Ok"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  // The guards come before the values they do not need. Quint tries the next
  // value of every choice made above a false guard.
  action step = {
    nondet k = 0.to(19).oneOf()
    nondet i = 1.to(3).oneOf()
    nondet j = 1.to(3).oneOf()
    val op = if (k < 4) "create" else if (k < 8) "status" else if (k < 10) "move"
      else if (k == 10) "unplace" else if (k < 13) "locate" else if (k == 13) "unlocate"
      else if (k < 16) "comment" else if (k < 18) "promote" else if (k == 18) "reopen" else "status"
    all {
      op == "create" implies cur.t[i-1].id == 0,
      op == "locate" implies cur.t[i-1].loc.length() < 2,
      op == "comment" implies not(cur.c.present),
      op == "promote" implies cur.t[j-1].id == 0,
      command(op, i, j)
    }
  }

  action command(op: str, i: int, j: int): bool = {
    nondet tp = 1.to(2).oneOf()
    nondet par = 0.to(3).oneOf()
    nondet st = 0.to(10).oneOf()
    nondet noise = 0.to(39).oneOf()
    val ver = if (noise == 0 and cur.ver > 0) cur.ver - 1 else cur.ver
    val cut = if (noise >= 1 and noise <= 7) noise else 0
    val rev = if (noise == 8) cur.t[i-1].rev + 1 else cur.t[i-1].rev
    act(mk(op, i, tp, par, if (op == "promote") j else st, rev, ver, cut))
  }

  pure def promotedLive(s: State): bool = if (s.c.promoted == 0) true else s.t[s.c.promoted-1].id != 0
  val safe = and {
    cur.ver >= prev.ver,
    status == "Ok" or status == "Indeterminate" or cur == prev,
    promotedLive(cur),
    cur.next == 1 + cur.t.select(t => t.id != 0).length() + cur.anchor.select(x => x != 0).length(),
    1.to(3).forall(i => and {
      cur.t[i-1].loc.length() <= 2,
      cur.t[i-1].loc.length() == 0 or cur.t[i-1].loc.select(l => l.prim).length() == 1,
      not(up1(cur, up1(cur, up1(cur, parentsOf(cur, i)))).contains(i))
    })
  }

  // Named witnesses: every success and every rejection kind appears here.
  action first = init.then(act(mk("create", 1, 1, 0, 0, 0, 0, 0)))
  action chain = first.then(act(mk("create", 2, 1, 0, 0, 0, 1, 0))).then(act(mk("create", 3, 1, 1, 0, 0, 2, 0)))
  run stale_run = first.then(act(mk("create", 2, 1, 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale_Version" and cur.ver == 1)
  run cycle_run = chain.then(act(mk("move", 1, 1, 3, 0, 0, 3, 0)))
    .expect(safe and status == "Cycle" and cur.ver == 3)
  run secondary_cycle_run = chain.then(act(mk("locate", 2, 1, 1, 0, 0, 3, 0)))
    .then(act(mk("move", 3, 1, 2, 0, 0, 4, 0)))
    .then(act(mk("move", 1, 1, 3, 0, 1, 5, 0)))
    .expect(safe and status == "Cycle" and cur.ver == 5)
  run invalid_parent_run = chain.then(act(mk("move", 1, 1, 1, 0, 0, 3, 0)))
    .expect(safe and status == "Invalid_Parent")
  run illegal_run = first.then(act(mk("status", 1, 1, 0, 9, 0, 1, 0)))
    .expect(safe and status == "Illegal_Transition")
    .then(act(mk("status", 1, 1, 0, 3, 5, 1, 0))).expect(safe and status == "Stale_Revision")
    .then(act(mk("status", 1, 1, 0, 3, 0, 1, 0))).expect(safe and status == "Ok" and cur.t[0].rev == 1)
  run promote_run = first.then(act(mk("comment", 1, 1, 0, 0, 0, 1, 0)))
    .then(act(mk("promote", 1, 1, 0, 2, 0, 2, 0)))
    .expect(safe and status == "Ok" and cur.c.promoted == 2 and cur.t[1].id == 3)
    .then(act(mk("promote", 1, 1, 0, 3, 0, 3, 0)))
    .expect(safe and status == "Already_Promoted" and cur.ver == 3)
  run promote_scope_run = first.then(act(mk("comment", 1, 1, 0, 0, 0, 1, 0)))
    .then(act(mk("promote", 1, 2, 0, 2, 0, 2, 0)))
    .expect(safe and status == "Scope_Mismatch" and cur.c.promoted == 0)
  run reopen_promote_run = first.then(act(mk("comment", 1, 1, 0, 0, 0, 1, 0)))
    .then(act(mk("promote", 1, 1, 0, 2, 0, 2, 0)))
    .then(act(mk("status", 2, 1, 0, 8, 0, 3, 0))).then(act(mk("reopen", 0, 0, 0, 0, 0, 0, 0)))
    .then(act(mk("status", 2, 1, 0, 2, 1, 4, 0)))
    .then(act(mk("promote", 1, 1, 0, 3, 0, 5, 0)))
    .expect(safe and status == "Already_Promoted" and cur.t[2].id == 0)
  run unplace_run = chain.then(act(mk("unplace", 3, 1, 0, 0, 0, 3, 0)))
    .expect(safe and status == "Ok" and cur.t[2].loc.length() == 0)
  run fault_pre_run = first.then(act(mk("create", 2, 1, 0, 0, 0, 1, 3)))
    .expect(safe and status == "IO" and cur.ver == 1)
  run fault_post_run = first.then(act(mk("create", 2, 1, 0, 0, 0, 1, 6)))
    .expect(safe and status == "Indeterminate" and cur.ver == 2 and cur.pend)
    .then(act(mk("create", 3, 1, 0, 0, 0, 2, 0))).expect(safe and status == "Indeterminate" and cur.ver == 2)
    .then(act(mk("reopen", 0, 0, 0, 0, 0, 0, 0)))
    .then(act(mk("create", 3, 1, 0, 0, 0, 2, 0))).expect(safe and status == "Ok" and cur.ver == 3)
}
