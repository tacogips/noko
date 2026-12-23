// Independent finite model of record version history. Two records have their own
// workflow, node, visible projection, retained edges and counters. The model
// never reads the implementation. odin/memoryrecords/versions_replay drives the
// public production decisions from the decoded requests and compares the whole
// state, status, page and count.
//
// tags is a bit mask of two tags. ver is a target or a through version. fence
// is the expected head. Zero means no parent, bound or owner constraint.
module versions {
  type Shot = { v:int, up:int, body:int, tags:int, link:int, files:int }
  type Subj = { wf:int, nd:int, cur:int, last:int, rev:int, body:int, tags:int, link:int, files:int, shots:List[Shot] }
  type Req = { op:str, id:int, wf:int, nd:int, ver:int, fence:int, bound:int, lim:int, tags:int, body:int, link:int, files:int, dry:bool }
  type Out = { s:List[Subj], st:str, page:List[int], count:int }

  var db: List[Subj]
  var req: Req
  var status: str
  var page: List[int]
  var count: int

  pure def blank(op: str, id: int): Req =
    { op:op, id:id, wf:0, nd:0, ver:0, fence:0, bound:0, lim:0, tags:0, body:0, link:0, files:0, dry:false }
  pure def edit(id: int, wf: int, body: int, tags: int, link: int, files: int): Req =
    { ...blank("update", id), wf:wf, body:body, tags:tags, link:link, files:files }
  pure def undo(id: int, fence: int): Req = { ...blank("undo", id), fence:fence }
  pure def redo(id: int, fence: int): Req = { ...blank("redo", id), fence:fence }
  pure def restore(id: int, ver: int, fence: int): Req = { ...blank("restore", id), ver:ver, fence:fence }
  pure def show(id: int, ver: int): Req = { ...blank("show", id), ver:ver }
  pure def history(id: int, bound: int, lim: int): Req = { ...blank("history", id), bound:bound, lim:lim }
  pure def retire(id: int, wf: int, nd: int, tags: int, ver: int, fence: int, dry: bool): Req =
    { ...blank("retire", id), wf:wf, nd:nd, tags:tags, ver:ver, fence:fence, dry:dry }

  pure def seeded(wf: int): Subj = {
    wf:wf, nd:wf, cur:1, last:1, rev:1, body:1, tags:1, link:0, files:0,
    shots:List({ v:1, up:0, body:1, tags:1, link:0, files:0 }),
  }

  pure def stay(s: List[Subj], why: str): Out = { s:s, st:why, page:List(), count:0 }
  pure def holds(x: Subj, ver: int): bool = x.shots.select(h => h.v == ver).length() > 0
  pure def shot(x: Subj, ver: int): Shot = x.shots.select(h => h.v == ver)[0]
  pure def child(x: Subj): int =
    x.shots.foldl(0, (best, h) => if (h.up == x.cur and h.v > best) h.v else best)
  pure def subset(want: int, have: int): bool = want != 0 and (want == have or have == 3)
  pure def done(s: List[Subj], id: int, x: Subj): Out =
    { s:s.replaceAt(id - 1, x), st:"Ok", page:List(), count:0 }
  pure def moveTo(x: Subj, h: Shot, ver: int): Subj =
    { ...x, cur:ver, rev:x.rev + 1, body:h.body, tags:h.tags, link:h.link, files:h.files }

  pure def doUpdate(s: List[Subj], x: Subj, a: Req): Out =
    if (a.wf != x.wf) stay(s, "Owner")
    else if (a.link != 0 and a.link != a.id) stay(s, "Link")
    else {
      val h = { v:x.last + 1, up:x.cur, body:a.body, tags:a.tags, link:a.link, files:a.files }
      done(s, a.id, { ...moveTo(x, h, h.v), last:h.v, shots:x.shots.append(h) })
    }

  pure def doRestore(s: List[Subj], x: Subj, a: Req): Out =
    if (not(holds(x, a.ver))) stay(s, "Missing")
    else {
      val h = { ...shot(x, a.ver), v:x.last + 1, up:x.cur }
      done(s, a.id, { ...moveTo(x, h, h.v), last:h.v, shots:x.shots.append(h) })
    }

  pure def doRetire(s: List[Subj], x: Subj, a: Req): Out =
    if (a.wf != x.wf or a.nd != x.nd or not(subset(a.tags, x.tags))) stay(s, "Scope")
    else {
      val gone = x.shots.select(h => h.v <= a.ver and h.v != x.cur).length()
      val kept = x.shots.foldl(List(), (acc, h) =>
        if (h.v <= a.ver and h.v != x.cur) acc
        else acc.append(if (h.up != 0 and h.up <= a.ver and h.up != x.cur) { ...h, up:0 } else h))
      val after = if (a.dry) s else s.replaceAt(a.id - 1, { ...x, shots:kept })
      { s:after, st:"Ok", page:List(), count:gone }
    }

  pure def doMove(s: List[Subj], x: Subj, a: Req): Out =
    if (a.wf != 0 and a.wf != x.wf and a.op != "retire") stay(s, "Owner")
    else if (a.fence != x.cur) stay(s, "Conflict")
    else if (a.op == "undo") {
      val up = shot(x, x.cur).up
      if (up == 0) stay(s, "Missing") else done(s, a.id, moveTo(x, shot(x, up), up))
    }
    else if (a.op == "redo") {
      val target = child(x)
      if (target == 0) stay(s, "Missing") else done(s, a.id, moveTo(x, shot(x, target), target))
    }
    else if (a.op == "retire") doRetire(s, x, a)
    else doRestore(s, x, a)

  pure def doHistory(s: List[Subj], x: Subj, a: Req): Out = {
    val newest = x.shots.foldl(List(), (acc, h) =>
      if (a.bound == 0 or h.v < a.bound) List(h.v).concat(acc) else acc)
    val width = if (a.lim < newest.length()) a.lim else newest.length()
    { s:s, st:"Ok", page:newest.slice(0, width), count:0 }
  }

  pure def advance(s: List[Subj], a: Req): Out = {
    val x = s[a.id - 1]
    if (a.op == "update") doUpdate(s, x, a)
    else if (a.op == "show")
      if (holds(x, a.ver)) { s:s, st:"Ok", page:List(a.ver), count:0 } else stay(s, "Missing")
    else if (a.op == "history") doHistory(s, x, a)
    else if (a.op == "rollback") {
      val out = doMove(s, x, { ...a, op:"restore" })
      stay(s, if (out.st == "Ok") "RolledBack" else out.st)
    }
    else doMove(s, x, a)
  }

  action init = all {
    db' = List(seeded(1), seeded(2)),
    req' = blank("init", 1),
    status' = "Init",
    page' = List(),
    count' = 0,
  }

  action perform(a: Req): bool = {
    val r = advance(db, a)
    all {
      db' = r.s,
      req' = a,
      status' = r.st,
      page' = r.page,
      count' = r.count,
    }
  }

  action updateRecord = {
    nondet id = oneOf(Set(1, 2))
    nondet wf = oneOf(Set(1, 2))
    nondet body = oneOf(Set(1, 2, 3))
    nondet tags = oneOf(Set(1, 2, 3))
    nondet link = oneOf(Set(0, 1, 2))
    nondet files = oneOf(Set(0, 1, 2))
    all {
      db[id - 1].last < 6,
      perform(edit(id, wf, body, tags, link, files)),
    }
  }
  action moveRecord = {
    nondet op = oneOf(Set("undo", "redo", "restore", "rollback"))
    nondet id = oneOf(Set(1, 2))
    nondet wf = oneOf(Set(0, 0, 1, 2))
    nondet ver = oneOf(Set(1, 2, 3, 4))
    nondet stale = oneOf(Set(0, 0, 0, 1))
    all {
      db[id - 1].last < 8,
      perform({ ...blank(op, id), wf:wf, ver:ver, fence:db[id - 1].cur + stale }),
    }
  }
  action readRecord = {
    nondet op = oneOf(Set("show", "history"))
    nondet id = oneOf(Set(1, 2))
    nondet ver = oneOf(Set(1, 2, 3, 4))
    nondet bound = oneOf(Set(0, 1, 3, 4))
    nondet lim = oneOf(Set(1, 2, 8))
    perform({ ...blank(op, id), ver:ver, bound:bound, lim:lim })
  }
  action retireRecord = {
    nondet id = oneOf(Set(1, 2))
    nondet wf = oneOf(Set(1, 2))
    nondet nd = oneOf(Set(1, 2))
    nondet tags = oneOf(Set(1, 2, 3))
    nondet ver = oneOf(Set(1, 2, 3, 4))
    nondet stale = oneOf(Set(0, 0, 0, 1))
    nondet dry = oneOf(Set(true, false))
    perform(retire(id, wf, nd, tags, ver, db[id - 1].cur + stale, dry))
  }
  action step = any { updateRecord, moveRecord, readRecord, retireRecord }

  val safe = db.indices().forall(i => {
    val x = db[i]
    and {
      x.cur >= 1,
      x.cur <= x.last,
      x.last <= x.rev,
      holds(x, x.cur),
      shot(x, x.cur).body == x.body,
      shot(x, x.cur).tags == x.tags,
      shot(x, x.cur).link == x.link,
      shot(x, x.cur).files == x.files,
      x.shots.indices().forall(k => {
        val h = x.shots[k]
        h.v <= x.last and (h.up == 0 or (h.up < h.v and holds(x, h.up)))
      }),
    }
  })

  run undo_redo_run = init
    .then(perform(edit(1, 1, 2, 2, 1, 2)))
    .then(perform(undo(1, 2)))
    .then(perform(redo(1, 1)))
    .expect(status == "Ok" and db[0].cur == 2 and db[0].rev == 4)
  run branch_run = init
    .then(perform(edit(1, 1, 2, 1, 0, 0)))
    .then(perform(undo(1, 2)))
    .then(perform(edit(1, 1, 3, 1, 0, 0)))
    .then(perform(edit(1, 1, 2, 1, 0, 0)))
    .then(perform(undo(1, 4)))
    .then(perform(undo(1, 3)))
    .then(perform(redo(1, 1)))
    .expect(status == "Ok" and db[0].cur == 3 and db[1].cur == 1)
  run restore_run = init
    .then(perform(edit(1, 1, 2, 2, 1, 2)))
    .then(perform(undo(1, 2)))
    .then(perform(restore(1, 1, 1)))
    .expect(status == "Ok" and db[0].cur == 3 and db[0].body == 1)
  run partial_run = init
    .then(perform(edit(1, 1, 2, 2, 1, 2)))
    .then(perform(restore(1, 1, 2)))
    .expect(status == "Ok" and db[0].files == 0)
  run stale_run = init
    .then(perform(edit(1, 1, 2, 1, 0, 0)))
    .then(perform(restore(1, 1, 1)))
    .expect(status == "Conflict" and db[0].rev == 2)
  run missing_run = init
    .then(perform(undo(1, 1)))
    .then(perform(redo(1, 1)))
    .then(perform(show(1, 4)))
    .expect(status == "Missing")
  run owner_run = init
    .then(perform({ ...undo(1, 1), wf:2 }))
    .expect(status == "Owner")
  run page_run = init
    .then(perform(edit(1, 1, 2, 1, 0, 0)))
    .then(perform(edit(1, 1, 3, 1, 0, 0)))
    .then(perform(edit(1, 1, 1, 1, 0, 0)))
    .then(perform(history(1, 4, 2)))
    .expect(page == List(3, 2))
  run retire_run = init
    .then(perform(edit(1, 1, 2, 3, 0, 0)))
    .then(perform(retire(1, 1, 1, 3, 1, 2, false)))
    .then(perform(restore(1, 1, 2)))
    .expect(status == "Missing" and db[0].shots.length() == 1 and db[1].shots.length() == 1)
  run preview_run = init
    .then(perform(edit(1, 1, 2, 3, 0, 0)))
    .then(perform(retire(1, 1, 1, 1, 2, 2, true)))
    .expect(status == "Ok" and count == 1 and db[0].shots.length() == 2)
  run anytag_run = init
    .then(perform(edit(1, 1, 2, 1, 0, 0)))
    .then(perform(retire(1, 1, 1, 3, 1, 2, false)))
    .expect(status == "Scope")
  run rollback_run = init
    .then(perform(edit(1, 1, 2, 2, 0, 1)))
    .then(perform({ ...restore(1, 1, 2), op:"rollback" }))
    .expect(status == "RolledBack" and db[0].cur == 2 and db[0].files == 1)
}
