// Independent finite model of external references and filtered lists. It never
// reads the implementation. tests/boardlinks/replay drives the production
// planner, a real store and the production projection with each input and
// compares every variable below against the files.
//
// Slots: 1 parent and 3 sibling sit under the anchor of topic 1, 2 is a child
// of 1, 4 sits under the anchor of topic 2. Slot 3 can gain a secondary
// placement under 1. Row 0 is an anchor. A reference code is kind*10+target.
// Statuses: 1 backlog 2 todo 8 blocked. A list parent of 0 is the anchor, 5 is
// the whole topic and 9 is missing. late=1 commits a competing write between
// the decision and the dispatch. Cut 1..4 fails before the rename, 5..7 after.
module external {
  type World = { ver:int, st:List[int], sec:bool, refs:List[List[int]], pend:bool }
  type Input = { op:str, slot:int, topic:int, kind:int, tgt:int, par:int, filt:int, grant:int, late:int, ver:int, cut:int }
  type Out = { w:World, res:str, changed:bool, rows:List[int], links:List[List[int]], items:int }

  pure val blank: World = { ver:4, st:List(1,1,1,1), sec:false,
    refs:List(List(), List(), List(), List()), pend:false }

  var cur: World
  var prev: World
  var inp: Input
  var res: str
  var changed: bool
  var rows: List[int]
  var links: List[List[int]]
  var items: int

  pure def mk(op: str, slot: int, topic: int, kind: int, tgt: int, par: int, filt: int, grant: int, late: int, ver: int, cut: int): Input =
    { op:op, slot:slot, topic:topic, kind:kind, tgt:tgt, par:par, filt:filt, grant:grant, late:late, ver:ver, cut:cut }
  pure def link(slot: int, topic: int, kind: int, tgt: int, ver: int): Input =
    mk("link", slot, topic, kind, tgt, 0, 0, 0, 0, ver, 0)
  pure def query(topic: int, par: int, filt: int): Input =
    mk("list", 0, topic, 0, 0, par, filt, 0, 0, 0, 0)

  pure def known(slot: int): bool = slot >= 1 and slot <= 4
  pure def topicOf(slot: int): int = if (slot == 4) 2 else 1

  pure def quiet(w: World, why: str): Out =
    { w:w, res:why, changed:false, rows:List(), links:List(), items:0 }
  pure def wrote(w: World): Out =
    { w:w, res:"Ok", changed:true, rows:List(), links:List(), items:0 }
  pure def commit(w: World, candidate: World, cut: int): Out =
    if (cut >= 1 and cut <= 4) quiet(w, "IO")
    else if (cut >= 5) { w:{ ...candidate, pend:true }, res:"Indeterminate", changed:true, rows:List(), links:List(), items:0 }
    else wrote(candidate)

  pure def insertCode(held: List[int], code: int): List[int] =
    held.select(x => x < code).concat(List(code)).concat(held.select(x => x > code))

  pure def doLink(w: World, a: Input): Out =
    if (a.grant == 1) quiet(w, "Denied_Write")
    else if (a.grant == 2) quiet(w, "Denied_Operation")
    else if (a.ver != w.ver) quiet(w, "Stale_Store")
    else if (not(known(a.slot))) quiet(w, "Missing_Task")
    else if (topicOf(a.slot) != a.topic) quiet(w, "Scope_Mismatch")
    else if (a.late == 1) {
      val raced = { ...w, ver:w.ver+1 }
      quiet(raced, if (w.pend) "Indeterminate" else "Stale_Version")
    } else if (w.pend) quiet(w, "Indeterminate")
    else {
      val code = a.kind * 10 + a.tgt
      val held = w.refs[a.slot-1]
      if (held.select(x => x == code).length() > 0) quiet(w, "Ok")
      else commit(w, { ...w, ver:w.ver+1, refs:w.refs.replaceAt(a.slot-1, insertCode(held, code)) }, a.cut)
    }

  pure def doStatus(w: World, a: Input): Out =
    if (w.pend) quiet(w, "Indeterminate")
    else {
      val newStatus = if (w.st[a.slot-1] == 2) 8 else 2
      wrote({ ...w, ver:w.ver+1, st:w.st.replaceAt(a.slot-1, newStatus) })
    }

  pure def doPlace(w: World): Out =
    if (w.pend) quiet(w, "Indeterminate")
    else if (w.sec) quiet(w, "Ok")
    else wrote({ ...w, ver:w.ver+1, sec:true })

  pure def doUnplace(w: World): Out =
    if (w.pend) quiet(w, "Indeterminate")
    else if (not(w.sec)) quiet(w, "Not_Located")
    else wrote({ ...w, ver:w.ver+1, sec:false })

  pure def members(w: World, topic: int, par: int): List[int] =
    if (par == 0) (if (topic == 1) List(1, 3) else List(4))
    else if (par == 5) (if (topic == 1) List(0, 1, 2, 3) else List(0, 4))
    else if (par == 1) (if (w.sec) List(2, 3) else List(2))
    else List()

  pure def doList(w: World, a: Input): Out =
    if (a.par == 9) quiet(w, "Missing_Task")
    else if (known(a.par) and topicOf(a.par) != a.topic) quiet(w, "Scope_Mismatch")
    else {
      val kept = members(w, a.topic, a.par).select(r => a.filt == 0 or (if (r == 0) 1 else w.st[r-1]) == a.filt)
      { w:w, res:"Ok", changed:false, rows:kept,
        links:kept.foldl(List(), (acc, r) => acc.concat(List(if (r == 0) List() else w.refs[r-1]))),
        items:kept.select(r => r != 0).length() }
    }

  pure def exec(w: World, a: Input): Out =
    if (a.op == "link") doLink(w, a)
    else if (a.op == "status") doStatus(w, a)
    else if (a.op == "place") doPlace(w)
    else if (a.op == "unplace") doUnplace(w)
    else if (a.op == "list") doList(w, a)
    else quiet({ ...w, pend:false }, "Ok")

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
    res' = "Ok", changed' = false, rows' = List(), links' = List(), items' = 0
  }

  action act(a: Input): bool = {
    val d = exec(cur, a)
    all {
      cur' = d.w, prev' = cur, inp' = a, res' = d.res, changed' = d.changed,
      rows' = d.rows, links' = d.links, items' = d.items
    }
  }

  action step = {
    nondet pick = 0.to(19).oneOf()
    nondet slot = Set(1, 2, 3, 4, 9).oneOf()
    nondet kind = 1.to(2).oneOf()
    nondet tgt = 1.to(2).oneOf()
    nondet tp = 1.to(2).oneOf()
    nondet par = Set(0, 1, 2, 4, 5, 9).oneOf()
    nondet filt = Set(0, 1, 2, 8).oneOf()
    nondet noise = 0.to(19).oneOf()
    val op = if (pick < 8) "link" else if (pick < 11) "status" else if (pick == 11) "place"
      else if (pick == 12) "unplace" else if (pick < 18) "list" else "reopen"
    val grant = if (noise == 8) 1 else if (noise == 9) 2 else 0
    val late = if (noise == 10) 1 else 0
    val ver = if (noise == 0) cur.ver - 1 else cur.ver
    val cut = if (noise >= 1 and noise <= 7) noise else 0
    val topic = if (op != "link") tp else if (noise == 11) 3 - topicOf(slot) else topicOf(slot)
    // A status edit needs an existing item. A disabled step would end the trace.
    val chosen = if (op == "status" and slot == 9) 1 else slot
    act(mk(op, chosen, topic, kind, tgt, par, filt, grant, late, ver, cut))
  }

  val safe = and {
    cur.ver >= prev.ver,
    (res == "Ok" or res == "Indeterminate" or cur.refs == prev.refs),
    1.to(4).forall(i => cur.refs[i-1].indices().forall(k => (k == 0 or cur.refs[i-1][k-1] < cur.refs[i-1][k]))),
    (inp.op != "list" or inp.topic != 1 or rows.select(r => r == 4).length() == 0)
  }

  // Named witnesses for every branch.
  run kinds_run = init.then(act(link(1, 1, 2, 2, 4))).then(act(link(1, 1, 1, 1, 5)))
    .then(act(link(1, 1, 2, 1, 6)))
    .expect(safe and res == "Ok" and cur.refs[0] == List(11, 21, 22))
  run duplicate_run = init.then(act(link(1, 1, 1, 1, 4))).then(act(link(1, 1, 1, 1, 5)))
    .expect(safe and res == "Ok" and not(changed) and cur.ver == 5)
  run reopen_duplicate_run = init.then(act(link(2, 1, 2, 1, 4)))
    .then(act(mk("reopen", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))).then(act(link(2, 1, 2, 1, 5)))
    .expect(safe and res == "Ok" and not(changed) and cur.ver == 5)
  run stale_run = init.then(act(link(1, 1, 1, 1, 3)))
    .expect(safe and res == "Stale_Store" and cur.ver == 4)
  run late_writer_run = init.then(act(mk("link", 1, 1, 1, 1, 0, 0, 0, 1, 4, 0)))
    .expect(safe and res == "Stale_Version" and cur.ver == 5 and cur.refs[0] == List())
  run denied_run = init.then(act(mk("link", 1, 1, 1, 1, 0, 0, 1, 0, 4, 0)))
    .expect(safe and res == "Denied_Write")
    .then(act(mk("link", 1, 1, 1, 1, 0, 0, 2, 0, 4, 0))).expect(safe and res == "Denied_Operation")
  run missing_run = init.then(act(link(9, 1, 1, 1, 4)))
    .expect(safe and res == "Missing_Task" and cur.ver == 4)
  run foreign_link_run = init.then(act(link(4, 1, 1, 1, 4)))
    .expect(safe and res == "Scope_Mismatch" and cur.refs[3] == List())
  run secondary_run = init.then(act(mk("place", 3, 1, 0, 0, 0, 0, 0, 0, 0, 0)))
    .then(act(query(1, 1, 0))).expect(safe and res == "Ok" and rows == List(2, 3) and items == 2)
    .then(act(mk("unplace", 3, 1, 0, 0, 0, 0, 0, 0, 0, 0)))
    .then(act(query(1, 1, 0))).expect(safe and rows == List(2))
    .then(act(mk("unplace", 3, 1, 0, 0, 0, 0, 0, 0, 0, 0))).expect(safe and res == "Not_Located")
  run filter_run = init.then(act(mk("status", 1, 1, 0, 0, 0, 0, 0, 0, 0, 0)))
    .then(act(query(1, 0, 2))).expect(safe and rows == List(1) and items == 1)
    .then(act(query(1, 0, 8))).expect(safe and res == "Ok" and rows == List() and items == 0)
    .then(act(query(1, 5, 1))).expect(safe and rows == List(0, 2, 3) and items == 2)
  run foreign_parent_run = init.then(act(query(1, 4, 0)))
    .expect(safe and res == "Scope_Mismatch" and rows == List())
    .then(act(query(1, 9, 0))).expect(safe and res == "Missing_Task")
    .then(act(query(2, 0, 0))).expect(safe and res == "Ok" and rows == List(4))
  run fault_pre_run = init.then(act(mk("link", 1, 1, 1, 1, 0, 0, 0, 0, 4, 4)))
    .expect(safe and res == "IO" and cur.ver == 4 and cur.refs[0] == List())
    .then(act(link(1, 1, 1, 1, 4))).expect(safe and res == "Ok" and cur.ver == 5)
  run fault_post_run = init.then(act(mk("link", 1, 1, 1, 1, 0, 0, 0, 0, 4, 5)))
    .expect(safe and res == "Indeterminate" and cur.ver == 5 and cur.pend)
    .then(act(link(1, 1, 2, 1, 5))).expect(safe and res == "Indeterminate" and cur.ver == 5)
    .then(act(mk("reopen", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
    .then(act(link(1, 1, 1, 1, 5))).expect(safe and res == "Ok" and not(changed))
}
