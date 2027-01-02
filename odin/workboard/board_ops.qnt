// Independent finite model of the public board edits. It never reads the
// implementation. tests/board_operations/replay drives the production
// planner and the default store with each input and compares every variable.
//
// An item number is its creation order and 1 is the topic anchor. A comment
// number is its creation order. Lanes are the eleven ordinals, 1 is backlog,
// 6 and 7 record approval. A parent of 99 names no item.
module board_ops {
  type Place = { parent: int, pos: int, primary: bool }
  type Note = { owner: int, child: int }
  type World = { ver: int, places: List[List[Place]], lanes: List[int], revs: List[int], notes: List[Note] }
  type Input = { op: str, a: int, p: int, lane: int, rev: int }
  type Out = { w: World, res: str, changed: bool }

  pure val blank: World = { ver: 0, places: List(), lanes: List(), revs: List(), notes: List() }
  pure val cap: int = 20

  var cur: World
  var inp: Input
  var res: str
  var changed: bool

  pure def known(w: World, a: int): bool = a >= 1 and a <= w.lanes.length()
  pure def refused(w: World, why: str): Out = { w: w, res: why, changed: false }
  pure def quiet(w: World): Out = { w: w, res: "None", changed: false }
  pure def done(w: World): Out = { w: { ...w, ver: w.ver + 1 }, res: "None", changed: true }

  pure def freePos(places: List[List[Place]], p: int): int =
    places.foldl(0, (top, row) => row.foldl(top, (most, e) => if (e.parent == p and e.pos + 1 > most) e.pos + 1 else most))

  pure def reaches(w: World, start: int, target: int): bool =
    range(0, w.lanes.length()).foldl(Set(start), (seen, _) =>
      seen.union(seen.map(x => w.places[x - 1].foldl(Set(), (ups, e) => ups.union(Set(e.parent)))).flatten())
    ).contains(target)

  pure def holds(row: List[Place], p: int): bool = row.select(e => e.parent == p).length() > 0

  pure def elect(row: List[Place]): List[Place] =
    if (row.length() == 0) row
    else {
      val best = row.foldl(row[0], (b, e) => if (e.pos < b.pos or (e.pos == b.pos and e.parent < b.parent)) e else b)
      row.foldl(List(), (out, e) => out.concat(List({ ...e, primary: e.parent == best.parent })))
    }

  pure def placeIn(w: World, a: int, row: List[Place]): Out = done({ ...w, places: w.places.replaceAt(a - 1, row) })

  pure def spawn(w: World, p: int): World = {
    ...w,
    places: w.places.concat(List(List({ parent: p, pos: freePos(w.places, p), primary: true }))),
    lanes: w.lanes.concat(List(1)),
    revs: w.revs.concat(List(0))
  }

  pure def doTopic(w: World): Out = {
    val anchored = if (w.lanes.length() > 0) w
      else { ...w, places: List(List()), lanes: List(1), revs: List(0) }
    done(spawn(anchored, 1))
  }

  pure def doChild(w: World, i: Input): Out =
    if (not(known(w, i.p))) refused(w, "Not_Found") else done(spawn(w, i.p))

  pure def parentRefusal(w: World, i: Input): str =
    if (not(known(w, i.a)) or not(known(w, i.p))) "Not_Found"
    else if (i.p == i.a) "Cycle"
    else if (i.a == 1) "Topic_Child"
    else if (reaches(w, i.p, i.a)) "Cycle"
    else "None"

  pure def doLocate(w: World, i: Input): Out = {
    val why = parentRefusal(w, i)
    if (why != "None") refused(w, why)
    else {
      val row = w.places[i.a - 1]
      if (holds(row, i.p)) quiet(w)
      else if (row.length() >= cap) refused(w, "Location_Cap")
      else placeIn(w, i.a, row.concat(List({ parent: i.p, pos: freePos(w.places, i.p), primary: row.length() == 0 })))
    }
  }

  pure def doMove(w: World, i: Input): Out = {
    val why = parentRefusal(w, i)
    if (why != "None") refused(w, why)
    else {
      val row = w.places[i.a - 1]
      if (row.select(e => e.parent == i.p and not(e.primary)).length() > 0) {
        val marked = row.foldl(List(), (out, e) => out.concat(List(if (e.parent == i.p) { ...e, primary: true } else e)))
        placeIn(w, i.a, marked.select(e => e.parent == i.p or not(e.primary)))
      } else {
        val kept = row.select(e => not(e.primary))
        val places = w.places.replaceAt(i.a - 1, kept)
        placeIn(w, i.a, kept.concat(List({ parent: i.p, pos: freePos(places, i.p), primary: true })))
      }
    }
  }

  pure def doRoot(w: World, i: Input): Out =
    if (not(known(w, i.a))) refused(w, "Not_Found")
    else {
      val row = w.places[i.a - 1]
      if (row.select(e => e.primary).length() == 0) quiet(w)
      else placeIn(w, i.a, elect(row.select(e => not(e.primary))))
    }

  pure def doUnlocate(w: World, i: Input): Out =
    if (not(known(w, i.a))) refused(w, "Not_Found")
    else {
      val row = w.places[i.a - 1]
      if (not(holds(row, i.p))) quiet(w)
      else {
        val kept = row.select(e => e.parent != i.p)
        val wasPrimary = row.select(e => e.parent == i.p and e.primary).length() > 0
        placeIn(w, i.a, if (wasPrimary) elect(kept) else kept)
      }
    }

  pure def doStatus(w: World, i: Input): Out =
    if (not(known(w, i.a))) refused(w, "Not_Found")
    else if (w.revs[i.a - 1] != i.rev) refused(w, "Stale_Revision")
    else if (i.lane == 6 or i.lane == 7) refused(w, "Illegal_Transition")
    else done({ ...w, lanes: w.lanes.replaceAt(i.a - 1, i.lane), revs: w.revs.replaceAt(i.a - 1, i.rev + 1) })

  // p is the comment replied to, 0 for none.
  pure def doComment(w: World, i: Input): Out =
    if (not(known(w, i.a))) refused(w, "Not_Found")
    else if (i.p != 0 and (i.p > w.notes.length() or w.notes[i.p - 1].owner != i.a)) refused(w, "Reply_Unrelated")
    else done({ ...w, notes: w.notes.concat(List({ owner: i.a, child: 0 })) })

  // a is the comment number.
  pure def doPromote(w: World, i: Input): Out =
    if (i.a < 1 or i.a > w.notes.length()) refused(w, "Not_Found")
    else if (w.notes[i.a - 1].child != 0) refused(w, "Already_Promoted")
    else {
      val note = w.notes[i.a - 1]
      val grown = spawn(w, note.owner)
      done({ ...grown, notes: grown.notes.replaceAt(i.a - 1, { ...note, child: grown.lanes.length() }) })
    }

  pure def exec(w: World, i: Input): Out =
    if (i.op == "topic") doTopic(w)
    else if (i.op == "child") doChild(w, i)
    else if (i.op == "locate") doLocate(w, i)
    else if (i.op == "move") doMove(w, i)
    else if (i.op == "root") doRoot(w, i)
    else if (i.op == "unlocate") doUnlocate(w, i)
    else if (i.op == "status") doStatus(w, i)
    else if (i.op == "comment") doComment(w, i)
    else if (i.op == "promote") doPromote(w, i)
    else quiet(w)

  pure def mk(op: str, a: int, p: int): Input = { op: op, a: a, p: p, lane: 0, rev: 0 }
  pure def setLane(a: int, lane: int, rev: int): Input = { op: "status", a: a, p: 0, lane: lane, rev: rev }

  action init = all {
    cur' = blank, inp' = mk("init", 0, 0), res' = "None", changed' = false
  }

  action act(i: Input): bool = {
    val d = exec(cur, i)
    all { cur' = d.w, inp' = i, res' = d.res, changed' = d.changed }
  }

  action step = {
    nondet pick = 0.to(15).oneOf()
    nondet a = 1.to(6).oneOf()
    nondet p = Set(0, 1, 2, 3, 4, 5, 99).oneOf()
    nondet lane = 0.to(10).oneOf()
    nondet stale = 0.to(3).oneOf()
    val op = if (cur.lanes.length() == 0 or pick == 0) "topic" else if (pick < 3) "child"
      else if (pick < 5) "locate" else if (pick < 7) "move" else if (pick == 7) "root"
      else if (pick == 8) "unlocate" else if (pick < 11) "status" else if (pick < 13) "comment"
      else if (pick < 15) "promote" else "reopen"
    val grows = op == "topic" or op == "child" or op == "promote"
    val chosen = if (grows and cur.lanes.length() > 9) "reopen" else op
    val rev = if (stale > 0 and known(cur, a)) cur.revs[a - 1] else 7
    act({ op: chosen, a: a, p: p, lane: lane, rev: rev })
  }

  pure def wellPlaced(row: List[Place]): bool = and {
    row.length() <= cap,
    row.indices().forall(i => row.indices().forall(j => i == j or row[i].parent != row[j].parent)),
    row.select(e => e.primary).length() == (if (row.length() == 0) 0 else 1)
  }

  val safe = and {
    cur.places.indices().forall(i => wellPlaced(cur.places[i])),
    (cur.places.length() == 0 or cur.places[0].length() == 0),
    cur.places.length() == cur.lanes.length(),
    cur.revs.length() == cur.lanes.length()
  }

  // Named witnesses.
  run multiple_items_run = init.then(act(mk("topic", 0, 0))).then(act(mk("child", 0, 2)))
    .then(act(mk("topic", 0, 0))).then(act(mk("reopen", 0, 0)))
    .expect(safe and res == "None" and cur.ver == 3 and cur.lanes.length() == 4)

  run secondary_cycle_run = init.then(act(mk("topic", 0, 0))).then(act(mk("child", 0, 2)))
    .then(act(mk("child", 0, 1))).then(act(mk("locate", 4, 3)))
    .expect(safe and res == "None" and changed)
    .then(act(mk("locate", 2, 4))).expect(safe and res == "Cycle")
    .then(act(mk("move", 2, 4))).expect(safe and res == "Cycle" and cur.ver == 4)

  run capacity_run = init.then(act(mk("topic", 0, 0)))
    .then(20.reps(_ => act(mk("child", 0, 1))))
    .then(19.reps(i => act(mk("locate", 2, 3 + i))))
    .expect(safe and res == "None" and cur.places[1].length() == 20)
    .then(act(mk("locate", 2, 22))).expect(safe and res == "Location_Cap")
    .then(act(mk("locate", 2, 3))).expect(safe and res == "None" and not(changed) and cur.ver == 40)

  run root_election_run = init.then(act(mk("topic", 0, 0))).then(act(mk("child", 0, 1)))
    .then(act(mk("child", 0, 1))).then(act(mk("child", 0, 3))).then(act(mk("child", 0, 4)))
    .then(act(mk("locate", 5, 4))).then(act(mk("locate", 5, 2)))
    .then(act(mk("root", 5, 0)))
    .expect(safe and res == "None" and cur.places[4].select(e => e.primary)[0].parent == 2)

  run last_removal_run = init.then(act(mk("topic", 0, 0))).then(act(mk("unlocate", 2, 99)))
    .expect(safe and res == "None" and not(changed))
    .then(act(mk("unlocate", 2, 1))).expect(safe and changed and cur.places[1] == List())
    .then(act(mk("root", 2, 0))).expect(safe and not(changed))
    .then(act(mk("locate", 2, 1))).expect(safe and cur.places[1].length() == 1)

  run stale_status_run = init.then(act(mk("topic", 0, 0))).then(act(setLane(2, 2, 0)))
    .then(act(setLane(2, 9, 0))).expect(safe and res == "Stale_Revision" and cur.revs[1] == 1)
    .then(act(setLane(2, 2, 1))).expect(safe and changed and cur.revs[1] == 2)
    .then(act(setLane(2, 6, 2))).expect(safe and res == "Illegal_Transition")

  run reply_mismatch_run = init.then(act(mk("topic", 0, 0))).then(act(mk("topic", 0, 0)))
    .then(act(mk("comment", 2, 0))).then(act(mk("comment", 3, 1)))
    .expect(safe and res == "Reply_Unrelated")
    .then(act(mk("comment", 2, 9))).expect(safe and res == "Reply_Unrelated")
    .then(act(mk("comment", 2, 1))).expect(safe and res == "None" and cur.notes.length() == 2)

  run promotion_twice_run = init.then(act(mk("topic", 0, 0))).then(act(mk("comment", 2, 0)))
    .then(act(mk("promote", 1, 0))).expect(safe and cur.notes[0].child == 3)
    .then(act(mk("promote", 1, 0))).expect(safe and res == "Already_Promoted" and cur.lanes.length() == 3)

  run reopen_run = init.then(act(mk("topic", 0, 0))).then(act(mk("reopen", 0, 0)))
    .then(act(mk("move", 2, 1))).then(act(mk("reopen", 0, 0)))
    .expect(safe and res == "None" and cur.ver == 2)
}
