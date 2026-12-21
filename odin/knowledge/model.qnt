// Independent finite model of the knowledge store: two notes, two content
// digests, one directed link per source, competing writers (a stale expected
// version), duplicate and deduplicated attachments, faults at the publication
// boundaries, deletion with tombstones and reopen. It never reads the
// implementation. odin/knowledge/replay drives real on-disk stores with each
// action and compares status, version, revisions, bindings, edges, physical
// objects and the whole change feed against files re-read through fresh
// handles; contents and attachment bytes are compared with what the replay
// itself sent.
//
// Note identifiers equal slots (1 and 2). Digest 1 is the smaller of the two
// attachment digests. Fault cut 1 fails inside a fresh object install (no
// object, image unchanged), cut 2 fails after the object is installed but
// before the image is replaced (an orphan object may remain), cut 3 fails
// after the atomic replacement (Indeterminate, durable, handle must reopen).
module model {
  type Note = { live:bool, tomb:bool, rev:int, b:List[bool] }
  type Row = { kind:str, op:str, note:int, peer:int, rev:int, dig:int }
  type State = { ver:int, reg:bool, n:List[Note], edge:List[bool], obj:List[bool], feed:List[Row], pend:bool }
  type Input = { op:str, slot:int, dig:int, ver:int, rev:int, drev:int, cut:int }
  type Out = { s:State, st:str }

  pure val blankNote: Note = { live:false, tomb:false, rev:0, b:List(false, false) }
  pure val blank: State = { ver:0, reg:false, n:List(blankNote, blankNote), edge:List(false, false),
    obj:List(false, false), feed:List(), pend:false }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, slot: int, dig: int, ver: int, rev: int, drev: int, cut: int): Input =
    { op:op, slot:slot, dig:dig, ver:ver, rev:rev, drev:drev, cut:cut }
  pure def row(kind: str, op: str, note: int, peer: int, rev: int, dig: int): Row =
    { kind:kind, op:op, note:note, peer:peer, rev:rev, dig:dig }
  pure def refuse(s: State, why: str): Out = { s:s, st:why }
  pure def ok(s: State): Out = { s:s, st:"Ok" }
  pure def isLive(s: State, i: int): bool = s.n[i-1].live
  pure def setNote(s: State, i: int, t: Note): List[Note] = s.n.replaceAt(i-1, t)

  pure def doCreate(s: State, a: Input): Out =
    if (isLive(s, a.slot)) refuse(s, "Exists")
    else if (s.n[a.slot-1].tomb) refuse(s, "Tombstoned")
    else if (a.rev != 0) refuse(s, "Stale_Revision")
    else {
      val pre = if (s.reg) List() else List(row("Library", "Put", 0, 0, 0, 0), row("Notebook", "Put", 0, 0, 0, 0))
      val fresh = { live:true, tomb:false, rev:1, b:List(false, false) }
      ok({ ...s, ver:s.ver + 1, reg:true, n:setNote(s, a.slot, fresh),
           feed:s.feed.concat(pre).append(row("Note", "Put", a.slot, 0, 1, 0)) })
    }

  pure def doEdit(s: State, a: Input): Out =
    if (not(isLive(s, a.slot))) refuse(s, "Missing")
    else if (a.rev != s.n[a.slot-1].rev) refuse(s, "Stale_Revision")
    else {
      val t = { ...s.n[a.slot-1], rev:s.n[a.slot-1].rev + 1 }
      ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, t), feed:s.feed.append(row("Note", "Put", a.slot, 0, t.rev, 0)) })
    }

  pure def doAttach(s: State, a: Input): Out =
    if (not(isLive(s, a.slot))) refuse(s, "Missing")
    else if (a.rev != s.n[a.slot-1].rev) refuse(s, "Stale_Revision")
    else if (s.n[a.slot-1].b[a.dig-1]) ok({ ...s, obj:s.obj.replaceAt(a.dig-1, true) })
    else {
      val o = s.n[a.slot-1]
      val t = { ...o, rev:o.rev + 1, b:o.b.replaceAt(a.dig-1, true) }
      ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, t), obj:s.obj.replaceAt(a.dig-1, true),
           feed:s.feed.append(row("Note", "Put", a.slot, 0, t.rev, 0)).append(row("Binding", "Put", a.slot, 0, t.rev, a.dig)) })
    }

  pure def doLink(s: State, a: Input): Out = {
    val dst = 3 - a.slot
    if (not(isLive(s, a.slot))) refuse(s, "Missing")
    else if (not(isLive(s, dst))) refuse(s, "Missing")
    else if (a.rev != s.n[a.slot-1].rev or a.drev != s.n[dst-1].rev) refuse(s, "Stale_Revision")
    else if (s.edge[a.slot-1]) ok(s)
    else {
      val t = { ...s.n[a.slot-1], rev:s.n[a.slot-1].rev + 1 }
      ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, t), edge:s.edge.replaceAt(a.slot-1, true),
           feed:s.feed.append(row("Note", "Put", a.slot, 0, t.rev, 0)).append(row("Edge", "Put", a.slot, dst, t.rev, 0)) })
    }
  }

  pure def doDelete(s: State, a: Input): Out =
    if (not(isLive(s, a.slot))) refuse(s, "Missing")
    else if (a.rev != s.n[a.slot-1].rev) refuse(s, "Stale_Revision")
    else {
      val o = s.n[a.slot-1]
      val r1 = if (s.edge[0]) List(row("Edge", "Delete", 1, 2, 0, 0)) else List()
      val r2 = if (s.edge[1]) List(row("Edge", "Delete", 2, 1, 0, 0)) else List()
      val r3 = if (o.b[0]) List(row("Binding", "Delete", a.slot, 0, 0, 1)) else List()
      val r4 = if (o.b[1]) List(row("Binding", "Delete", a.slot, 0, 0, 2)) else List()
      val gone = { live:false, tomb:true, rev:o.rev + 1, b:List(false, false) }
      ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, gone), edge:List(false, false),
           feed:s.feed.concat(r1).concat(r2).concat(r3).concat(r4).append(row("Note", "Delete", a.slot, 0, o.rev + 1, 0)) })
    }

  pure def exec(s: State, a: Input): Out =
    if (a.op == "create") doCreate(s, a)
    else if (a.op == "edit") doEdit(s, a)
    else if (a.op == "attach") doAttach(s, a)
    else if (a.op == "link") doLink(s, a)
    else if (a.op == "delete") doDelete(s, a)
    else refuse(s, "Invalid")

  // Reopen is the only action that clears an Indeterminate handle. A stale
  // expected version wins over every other rejection, and a rejected or
  // unchanged command never reaches a publication boundary.
  pure def advance(s: State, a: Input): Out = {
    val r = exec(s, a)
    if (a.op == "reopen") ok({ ...s, pend:false })
    else if (s.pend) refuse(s, "Indeterminate")
    else if (a.ver != s.ver) refuse(s, "Stale_Version")
    else if (r.st != "Ok" or r.s == s) r
    else if (a.cut == 1) refuse(s, "IO")
    else if (a.cut == 2) refuse({ ...s, obj:(if (a.op == "attach") r.s.obj else s.obj) }, "IO")
    else if (a.cut == 3) { s:{ ...r.s, pend:true }, st:"Indeterminate" }
    else r
  }

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0, 0), status' = "Ok"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(15).oneOf()
    nondet i = 1.to(2).oneOf()
    nondet d = 1.to(2).oneOf()
    nondet noise = 0.to(29).oneOf()
    val ver = if (noise == 0 and cur.ver > 0) cur.ver - 1 else cur.ver
    val rev = if (noise == 1) cur.n[i-1].rev + 1 else cur.n[i-1].rev
    val drev = cur.n[2-i].rev
    val cut = if (noise >= 2 and noise <= 4) noise - 1 else 0
    val op = if (k < 4) "create" else if (k < 7) "edit" else if (k < 10) "attach"
      else if (k < 12) "link" else if (k < 14) "delete" else "reopen"
    all {
      op == "create" implies cur.n[i-1].live == false,
      cut == 1 implies (op == "attach" and not(cur.obj[d-1])),
      act(mk(op, i, d, ver, if (op == "create") 0 else rev, drev, cut))
    }
  }

  val safe = and {
    cur.ver >= prev.ver,
    cur.feed.length() >= prev.feed.length(),
    status == "Ok" or status == "Indeterminate" or cur == prev or status == "IO",
    1.to(2).forall(i => and {
      cur.n[i-1].live implies cur.n[i-1].rev >= 1,
      cur.n[i-1].live implies not(cur.n[i-1].tomb),
      not(cur.n[i-1].live) implies cur.n[i-1].b == List(false, false),
      not(cur.n[i-1].live) implies not(cur.edge[i-1]),
      cur.edge[i-1] implies cur.n[2-i].live,
      cur.n[i-1].b[0] implies cur.obj[0],
      cur.n[i-1].b[1] implies cur.obj[1]
    }),
    // Every durable version is one effective command: the feed ends there.
    cur.feed.length() == 0 or cur.ver >= 1
  }

  // Named witnesses.
  action first = init.then(act(mk("create", 1, 1, 0, 0, 0, 0)))
  action two = first.then(act(mk("create", 2, 1, 1, 0, 0, 0)))
  run stale_run = first.then(act(mk("create", 2, 1, 0, 0, 0, 0)))
    .expect(safe and status == "Stale_Version" and cur.ver == 1 and cur.n[1].live == false)
  run exists_run = first.then(act(mk("create", 1, 1, 1, 0, 0, 0)))
    .expect(safe and status == "Exists" and cur.ver == 1)
  run revision_run = two.then(act(mk("edit", 1, 1, 2, 5, 0, 0)))
    .expect(safe and status == "Stale_Revision" and cur.n[0].rev == 1)
    .then(act(mk("edit", 1, 1, 2, 1, 0, 0)))
    .expect(safe and status == "Ok" and cur.n[0].rev == 2 and cur.ver == 3)
  run link_run = two.then(act(mk("link", 1, 1, 2, 1, 1, 0)))
    .expect(safe and status == "Ok" and cur.edge[0] and cur.n[0].rev == 2)
    .then(act(mk("link", 1, 1, 3, 2, 1, 0)))
    .expect(safe and status == "Ok" and cur.ver == 3)
    .then(act(mk("link", 1, 1, 3, 1, 1, 0)))
    .expect(safe and status == "Stale_Revision")
  run dedupe_run = two.then(act(mk("attach", 1, 1, 2, 1, 0, 0)))
    .then(act(mk("attach", 2, 1, 3, 1, 0, 0)))
    .expect(safe and status == "Ok" and cur.n[0].b[0] and cur.n[1].b[0] and cur.obj == List(true, false) and cur.ver == 4)
    .then(act(mk("attach", 1, 1, 4, 2, 0, 0)))
    .expect(safe and status == "Ok" and cur.ver == 4 and cur.n[0].rev == 2)
  run orphan_run = two.then(act(mk("attach", 1, 2, 2, 1, 0, 2)))
    .expect(safe and status == "IO" and cur.ver == 2 and cur.obj == List(false, true) and not(cur.n[0].b[1]))
    .then(act(mk("attach", 1, 2, 2, 1, 0, 0)))
    .expect(safe and status == "Ok" and cur.ver == 3 and cur.n[0].b[1])
  run object_fault_run = two.then(act(mk("attach", 1, 1, 2, 1, 0, 1)))
    .expect(safe and status == "IO" and cur.obj == List(false, false) and cur.ver == 2)
  run indeterminate_run = two.then(act(mk("edit", 1, 1, 2, 1, 0, 3)))
    .expect(safe and status == "Indeterminate" and cur.pend and cur.ver == 3 and cur.n[0].rev == 2)
    .then(act(mk("edit", 1, 1, 3, 2, 0, 0)))
    .expect(safe and status == "Indeterminate" and cur.ver == 3)
    .then(act(mk("reopen", 0, 0, 0, 0, 0, 0)))
    .then(act(mk("edit", 1, 1, 3, 2, 0, 0)))
    .expect(safe and status == "Ok" and cur.ver == 4 and cur.n[0].rev == 3)
  run attach_indeterminate_run = two.then(act(mk("attach", 2, 2, 2, 1, 0, 3)))
    .expect(safe and status == "Indeterminate" and cur.n[1].b[1] and cur.obj == List(false, true))
    .then(act(mk("reopen", 0, 0, 0, 0, 0, 0)))
    .then(act(mk("attach", 2, 2, 3, 2, 0, 0)))
    .expect(safe and status == "Ok" and cur.ver == 3)
  run delete_run = two.then(act(mk("link", 1, 1, 2, 1, 1, 0)))
    .then(act(mk("link", 2, 1, 3, 1, 2, 0)))
    .then(act(mk("attach", 2, 1, 4, 2, 0, 0)))
    .then(act(mk("delete", 2, 1, 5, 3, 0, 0)))
    .expect(safe and status == "Ok" and cur.n[1].tomb and not(cur.n[1].live) and cur.edge == List(false, false)
      and cur.obj == List(true, false) and cur.n[1].rev == 4 and cur.ver == 6
      and cur.n[0].live and cur.n[0].rev == 2)
    .then(act(mk("create", 2, 1, 6, 0, 0, 0)))
    .expect(safe and status == "Tombstoned")
    .then(act(mk("delete", 2, 1, 6, 4, 0, 0)))
    .expect(safe and status == "Missing")
    .then(act(mk("link", 1, 1, 6, 3, 0, 0)))
    .expect(safe and status == "Missing")
}
