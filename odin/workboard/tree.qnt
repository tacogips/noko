// Independent finite model of the R5 hierarchy and prerequisite contract. It
// never reads the implementation. One board of one topic holds task slots 1 to
// 4 in a fixed diamond (1 over 2 and 3, both over 4). Slot 5 lives in another
// topic and slot 6 names an absent identifier. The replay in
// odin/workboard/treereplay drives the production planner, domain and view with
// every action and compares each field below, the blockers of every slot and
// every read output.
//
// Status numbers follow the lane order: 1 backlog 2 todo 3 in-progress
// 4 waiting-user 5 pending_review 8 blocked 9 done 10 cancelled.
// Managed phase ph: 0 none, 1 active, 2 pending, 3 accepted.
// dm is the 4x4 prerequisite matrix, row task, column required, row major.
// lk holds link codes from*10+to in creation order, lid their identifiers.
module treemodel {
  type S = { ver:int, st:List[int], rev:List[int], ph:List[int], dm:List[int], lk:List[int], lid:List[int], nl:int }
  type Read = { tn:int, te:int, tt:int, dd:int, bk:int, rd:int }
  type Input = { op:str, slot:int, other:int, tgt:int, rev:int, ver:int, depth:int }
  type Out = { s:S, st:str, chg:bool, r:Read }

  pure val noread: Read = { tn:0, te:0, tt:0, dd:0, bk:0, rd:0 }
  pure val POW = List(1, 2, 4, 8, 16, 32)
  pure val DIST = List(0, 1, 1, 2)
  pure val PARENT = List(1, 1, 2, 3)
  pure val CHILD = List(2, 3, 4, 4)
  pure val blank: S = {
    ver:6, st:List(1, 1, 1, 1, 1), rev:List(0, 0, 0, 1, 0), ph:List(0, 0, 0, 0, 0),
    dm:range(0, 16).foldl(List(), (a, i) => a.append(0)), lk:List(), lid:List(), nl:1
  }

  var cur: S
  var prev: S
  var inp: Input
  var status: str
  var chg: bool
  var rd: Read
  var blk: List[int]

  pure def mk(op: str, slot: int, other: int, tgt: int, rev: int, ver: int, depth: int): Input =
    { op:op, slot:slot, other:other, tgt:tgt, rev:rev, ver:ver, depth:depth }
  pure def refuse(s: S, why: str): Out = { s:s, st:why, chg:false, r:noread }
  pure def good(s: S): Out = { s:{ ...s, ver:s.ver + 1 }, st:"Ok", chg:true, r:noread }

  // ---- prerequisites -------------------------------------------------------
  pure def depAt(s: S, a: int, b: int): bool = s.dm[(a - 1) * 4 + (b - 1)] == 1
  pure def setDep(s: S, a: int, b: int, v: int): S = { ...s, dm:s.dm.replaceAt((a - 1) * 4 + (b - 1), v) }
  pure def depsOf(s: S, i: int): Set[int] = 1.to(4).filter(j => depAt(s, i, j))
  pure def reach1(s: S, x: Set[int]): Set[int] = x.fold(x, (acc, i) => acc.union(depsOf(s, i)))
  // Every prerequisite reachable by one or more edges. Three more rounds cover
  // the longest path of four slots.
  pure def reach(s: S, i: int): Set[int] = reach1(s, reach1(s, reach1(s, depsOf(s, i))))
  pure def blockSet(s: S, i: int): Set[int] = reach(s, i).filter(j => s.st[j - 1] != 9)
  pure def mask(x: Set[int]): int = x.fold(0, (m, j) => m + POW[j - 1])
  pure def blocked(s: S, i: int): bool = blockSet(s, i).size() > 0
  pure def blockMasks(s: S): List[int] = range(1, 5).foldl(List(), (l, i) => l.append(mask(blockSet(s, i))))

  // ---- links ---------------------------------------------------------------
  pure def removeAt(l: List[int], k: int): List[int] =
    range(0, l.length()).foldl(List(), (acc, i) => if (i == k) acc else acc.append(l[i]))
  pure def indexOf(l: List[int], v: int): int =
    range(0, l.length()).foldl(-1, (acc, i) => if (acc < 0 and l[i] == v) i else acc)
  pure def lnext(s: S, i: int): Set[int] = 1.to(4).filter(j => indexOf(s.lk, i * 10 + j) >= 0)
  pure def lreach1(s: S, x: Set[int]): Set[int] = x.fold(x, (acc, i) => acc.union(lnext(s, i)))
  pure def lreach(s: S, i: int): Set[int] = lreach1(s, lreach1(s, lreach1(s, lnext(s, i))))

  // ---- shared checks -------------------------------------------------------
  // The planner resolves the first and then the second referenced slot.
  pure def refOf(i: int): str = if (i == 6) "Missing_Task" else if (i == 5) "Scope_Mismatch" else "Ok"
  pure def refs(a: int, b: int): str = if (refOf(a) != "Ok") refOf(a) else refOf(b)
  pure def bump(s: S, i: int): S = { ...s, rev:s.rev.replaceAt(i - 1, s.rev[i - 1] + 1) }
  pure def setSt(s: S, i: int, v: int): S = { ...s, st:s.st.replaceAt(i - 1, v) }
  pure def setPh(s: S, i: int, v: int): S = { ...s, ph:s.ph.replaceAt(i - 1, v) }

  pure def allowed(src: int, dst: int): bool =
    if (src == 1) Set(2, 3, 8, 10).contains(dst)
    else if (src == 2) Set(3, 8, 10).contains(dst)
    else if (src == 3) Set(3, 4, 9, 8, 10).contains(dst)
    else if (src == 4) Set(3, 8, 10).contains(dst)
    else if (src == 8) Set(2, 10).contains(dst)
    else false

  // ---- edits ---------------------------------------------------------------
  pure def doStatus(s: S, a: Input): Out =
    if (refs(a.slot, a.slot) != "Ok") refuse(s, refs(a.slot, a.slot))
    else if (s.ph[a.slot - 1] != 0) refuse(s, "Managed_Task")
    else if (a.rev != s.rev[a.slot - 1]) refuse(s, "Stale_Revision")
    else if (not(allowed(s.st[a.slot - 1], a.tgt))) refuse(s, "Illegal_Transition")
    else if (Set(2, 3, 9).contains(a.tgt) and blocked(s, a.slot)) refuse(s, "Unsatisfied_Dependency")
    else good(setSt(bump(s, a.slot), a.slot, a.tgt))

  pure def doUnblock(s: S, a: Input): Out =
    if (refs(a.slot, a.slot) != "Ok") refuse(s, refs(a.slot, a.slot))
    else if (s.ph[a.slot - 1] != 0) refuse(s, "Managed_Task")
    else if (a.rev != s.rev[a.slot - 1]) refuse(s, "Stale_Revision")
    else if (s.st[a.slot - 1] != 8) refuse(s, "Illegal_Transition")
    else if (blocked(s, a.slot)) refuse(s, "Unsatisfied_Dependency")
    else good(setSt(bump(s, a.slot), a.slot, 2))

  pure def doDepend(s: S, a: Input): Out =
    if (refs(a.slot, a.other) != "Ok") refuse(s, refs(a.slot, a.other))
    else if (a.slot == a.other) refuse(s, "Self_Dependency")
    else if (depAt(s, a.slot, a.other)) refuse(s, "Duplicate_Dependency")
    else if (reach(s, a.other).contains(a.slot)) refuse(s, "Dependency_Cycle")
    else good(setDep(s, a.slot, a.other, 1))

  pure def doUndepend(s: S, a: Input): Out =
    if (refs(a.slot, a.other) != "Ok") refuse(s, refs(a.slot, a.other))
    else if (a.slot == a.other) refuse(s, "Not_Dependent")
    else if (not(depAt(s, a.slot, a.other))) refuse(s, "Not_Dependent")
    else good(setDep(s, a.slot, a.other, 0))

  pure def doLink(s: S, a: Input): Out =
    if (refs(a.slot, a.other) != "Ok") refuse(s, refs(a.slot, a.other))
    else if (a.slot == a.other) refuse(s, "Self_Link")
    else if (indexOf(s.lk, a.slot * 10 + a.other) >= 0) refuse(s, "Duplicate_Link")
    else if (lreach(s, a.other).contains(a.slot)) refuse(s, "Link_Cycle")
    else good({ ...s, lk:s.lk.append(a.slot * 10 + a.other), lid:s.lid.append(s.nl), nl:s.nl + 1 })

  pure def doUnlink(s: S, a: Input): Out =
    if (refs(a.slot, a.other) != "Ok") refuse(s, refs(a.slot, a.other))
    else if (indexOf(s.lk, a.slot * 10 + a.other) < 0) refuse(s, "Not_Linked")
    else {
      val k = indexOf(s.lk, a.slot * 10 + a.other)
      good({ ...s, lk:removeAt(s.lk, k), lid:removeAt(s.lid, k) })
    }

  // Signed actions. The planner has already resolved the slot. Machine errors
  // come before the readiness predicate.
  pure def doAssign(s: S, a: Input): Out =
    if (refs(a.slot, a.slot) != "Ok") refuse(s, refs(a.slot, a.slot))
    else if (s.ph[a.slot - 1] != 0 or s.st[a.slot - 1] != 2) refuse(s, "Illegal_Transition")
    else if (blocked(s, a.slot)) refuse(s, "Unsatisfied_Dependency")
    else good(setPh(setSt(bump(s, a.slot), a.slot, 3), a.slot, 1))

  pure def doDeliver(s: S, a: Input): Out =
    if (refs(a.slot, a.slot) != "Ok") refuse(s, refs(a.slot, a.slot))
    else if (s.ph[a.slot - 1] != 1) refuse(s, "Illegal_Transition")
    else good(setPh(setSt(bump(s, a.slot), a.slot, 5), a.slot, 2))

  pure def doAccept(s: S, a: Input): Out =
    if (refs(a.slot, a.slot) != "Ok") refuse(s, refs(a.slot, a.slot))
    else if (s.ph[a.slot - 1] != 2) refuse(s, "Illegal_Transition")
    else if (blocked(s, a.slot)) refuse(s, "Unsatisfied_Dependency")
    else good(setPh(setSt(bump(s, a.slot), a.slot, 9), a.slot, 3))

  pure def doReopen(s: S, a: Input): Out =
    if (refs(a.slot, a.slot) != "Ok") refuse(s, refs(a.slot, a.slot))
    else if (s.ph[a.slot - 1] != 3) refuse(s, "Illegal_Transition")
    else if (blocked(s, a.slot)) refuse(s, "Unsatisfied_Dependency")
    else good(setPh(setSt(bump(s, a.slot), a.slot, 3), a.slot, 1))

  // ---- reads ---------------------------------------------------------------
  pure def readOut(s: S, r: Read): Out = { s:s, st:"Ok", chg:false, r:r }

  // The walk starts at slot 1. Nodes are those within the depth and every edge
  // whose parent is strictly above it is traversed. A cut is reported when
  // some edge starts exactly at the depth.
  pure def doTree(s: S, a: Input): Out =
    if (a.slot == 6) refuse(s, "Missing_Task")
    else if (a.slot == 5) refuse(s, "Scope_Mismatch")
    else {
      val nodes = DIST.select(d => d <= a.depth).length()
      val edges = range(0, 4).select(k => DIST[PARENT[k] - 1] < a.depth).length()
      val cut = range(0, 4).select(k => DIST[PARENT[k] - 1] == a.depth).length() > 0
      readOut(s, { tn:nodes, te:edges, tt:if (cut) 1 else 0, dd:0, bk:0, rd:0 })
    }

  pure def doDeps(s: S, a: Input): Out =
    if (a.slot == 6) refuse(s, "Missing_Task")
    else if (a.slot == 5) refuse(s, "Scope_Mismatch")
    else readOut(s, { tn:0, te:0, tt:0, dd:mask(depsOf(s, a.slot)), bk:mask(blockSet(s, a.slot)), rd:if (blocked(s, a.slot)) 0 else 1 })

  pure def advance(s: S, a: Input): Out =
    if (a.op == "tree") doTree(s, a)
    else if (a.op == "deps") doDeps(s, a)
    else if (a.ver != s.ver) refuse(s, "Stale_Version")
    else if (a.op == "status") doStatus(s, a)
    else if (a.op == "unblock") doUnblock(s, a)
    else if (a.op == "depend") doDepend(s, a)
    else if (a.op == "undepend") doUndepend(s, a)
    else if (a.op == "link") doLink(s, a)
    else if (a.op == "unlink") doUnlink(s, a)
    else if (a.op == "assign") doAssign(s, a)
    else if (a.op == "deliver") doDeliver(s, a)
    else if (a.op == "accept") doAccept(s, a)
    else if (a.op == "reopen") doReopen(s, a)
    else refuse(s, "Invalid")

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0, 0), status' = "Ok",
    chg' = false, rd' = noread, blk' = blockMasks(blank)
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st, chg' = d.chg, rd' = d.r, blk' = blockMasks(d.s) }
  }
  // An edit at the current version.
  action now(op: str, slot: int, other: int, tgt: int, rev: int, depth: int): bool =
    act(mk(op, slot, other, tgt, rev, cur.ver, depth))

  action step = {
    nondet k = 0.to(26).oneOf()
    nondet i = 1.to(5).oneOf()
    val op = if (k < 5) "status" else if (k < 10) "depend" else if (k < 13) "undepend"
      else if (k < 15) "link" else if (k < 16) "unlink" else if (k < 18) "unblock"
      else if (k < 20) "assign" else if (k == 20) "deliver" else if (k == 21) "accept"
      else if (k == 22) "reopen" else if (k < 25) "deps" else "tree"
    all {
      op == "tree" implies (i == 1 or i >= 5),
      {
        nondet j = 1.to(6).oneOf()
        nondet tg = 0.to(10).oneOf()
        nondet dp = 0.to(4).oneOf()
        nondet noise = 0.to(29).oneOf()
        val ver = if (noise == 0 and cur.ver > 0) cur.ver - 1 else cur.ver
        val rev = if (noise == 1) cur.rev[i - 1] + 1 else cur.rev[i - 1]
        act(mk(op, i, j, tg, rev, ver, dp))
      }
    }
  }

  // ---- invariants ----------------------------------------------------------
  pure def acyclic(s: S): bool = 1.to(4).forall(i => not(reach(s, i).contains(i)))
  pure def phaseOk(s: S): bool = 1.to(5).forall(i => and {
    s.ph[i - 1] != 1 or s.st[i - 1] == 3,
    s.ph[i - 1] != 2 or s.st[i - 1] == 5,
    s.ph[i - 1] != 3 or s.st[i - 1] == 9
  })
  pure def linksOk(s: S): bool = and {
    s.lk.length() == s.lid.length(),
    s.lid.indices().forall(k => s.lid[k] < s.nl),
    s.lid.indices().forall(k => k == 0 or s.lid[k - 1] < s.lid[k])
  }
  // A status that starts or finishes work is reached only from a board whose
  // prerequisites were all done, which the last conjunct states.
  val safe = and {
    cur.ver >= prev.ver,
    status == "Ok" or cur == prev,
    chg implies cur.ver == prev.ver + 1,
    not(chg) implies cur.ver == prev.ver,
    acyclic(cur),
    phaseOk(cur),
    linksOk(cur),
    blk == blockMasks(cur),
    1.to(4).forall(i => cur.st[i - 1] == prev.st[i - 1] or not(Set(2, 3, 9).contains(cur.st[i - 1])) or not(blocked(prev, i)))
  }

  // ---- named witnesses -----------------------------------------------------
  run tree_depths_run = init
    .then(now("tree", 1, 0, 0, 0, 0))
    .expect(safe and status == "Ok" and rd.tn == 1 and rd.te == 0 and rd.tt == 1)
    .then(now("tree", 1, 0, 0, 0, 1))
    .expect(safe and rd.tn == 3 and rd.te == 2 and rd.tt == 1)
    .then(now("tree", 1, 0, 0, 0, 2))
    .expect(safe and rd.tn == 4 and rd.te == 4 and rd.tt == 0)
    .then(now("tree", 1, 0, 0, 0, 4))
    .expect(safe and rd.tn == 4 and rd.te == 4 and rd.tt == 0)
    .then(now("tree", 5, 0, 0, 0, 1)).expect(safe and status == "Scope_Mismatch")
    .then(now("tree", 6, 0, 0, 0, 1)).expect(safe and status == "Missing_Task")
  run stale_run = init
    .then(act(mk("depend", 1, 2, 0, 0, 5, 0)))
    .expect(safe and status == "Stale_Version" and cur.ver == 6 and not(chg))
  run foreign_run = init
    .then(now("depend", 1, 5, 0, 0, 0)).expect(safe and status == "Scope_Mismatch")
    .then(now("depend", 1, 6, 0, 0, 0)).expect(safe and status == "Missing_Task")
    .then(now("link", 5, 1, 0, 0, 0)).expect(safe and status == "Scope_Mismatch")
    .then(now("status", 5, 0, 2, 0, 0)).expect(safe and status == "Scope_Mismatch")
    .then(now("deps", 5, 0, 0, 0, 0)).expect(safe and status == "Scope_Mismatch")
  run cycle_run = init
    .then(now("depend", 1, 2, 0, 0, 0)).expect(safe and status == "Ok" and chg and cur.ver == 7)
    .then(now("depend", 2, 3, 0, 0, 0)).expect(safe and status == "Ok")
    .then(now("depend", 3, 1, 0, 0, 0)).expect(safe and status == "Dependency_Cycle" and cur.ver == 8)
    .then(now("depend", 1, 3, 0, 0, 0)).expect(safe and status == "Ok")
    .then(now("depend", 1, 3, 0, 0, 0)).expect(safe and status == "Duplicate_Dependency")
    .then(now("depend", 2, 2, 0, 0, 0)).expect(safe and status == "Self_Dependency")
    .then(now("link", 1, 2, 0, 0, 0)).then(now("link", 2, 3, 0, 0, 0))
    .then(now("link", 3, 1, 0, 0, 0)).expect(safe and status == "Link_Cycle")
  run generic_link_is_not_a_blocker_run = init
    .then(now("link", 1, 2, 0, 0, 0)).expect(safe and status == "Ok" and cur.lid == List(1))
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 0 and rd.rd == 1 and rd.dd == 0)
    .then(now("status", 1, 0, 2, 0, 0)).expect(safe and status == "Ok")
    .then(now("depend", 1, 2, 0, 0, 0))
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 2 and rd.rd == 0 and rd.dd == 2)
    .then(now("unlink", 1, 2, 0, 0, 0)).expect(safe and status == "Ok" and cur.lk == List())
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 2 and rd.rd == 0)
    .then(now("unlink", 1, 2, 0, 0, 0)).expect(safe and status == "Not_Linked")
    .then(now("link", 3, 4, 0, 0, 0)).expect(safe and cur.lid == List(2))
    .then(now("undepend", 2, 1, 0, 0, 0)).expect(safe and status == "Not_Dependent")
    .then(now("undepend", 1, 2, 0, 0, 0)).expect(safe and status == "Ok" and cur.lk == List(34))
    .then(now("undepend", 1, 2, 0, 0, 0)).expect(safe and status == "Not_Dependent")
  run done_bridge_run = init
    .then(now("status", 2, 0, 3, 0, 0)).then(now("status", 2, 0, 9, 1, 0))
    .expect(safe and status == "Ok" and cur.st[1] == 9)
    .then(now("depend", 1, 2, 0, 0, 0)).then(now("depend", 2, 3, 0, 0, 0))
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 4 and rd.dd == 2 and rd.rd == 0)
    .then(now("status", 1, 0, 8, 0, 0)).expect(safe and status == "Ok")
    .then(now("unblock", 1, 0, 0, 1, 0)).expect(safe and status == "Unsatisfied_Dependency")
    .then(now("status", 1, 0, 2, 1, 0)).expect(safe and status == "Unsatisfied_Dependency")
    .then(now("unblock", 1, 0, 0, 7, 0)).expect(safe and status == "Stale_Revision")
    .then(now("unblock", 2, 0, 0, 2, 0)).expect(safe and status == "Illegal_Transition")
    .then(now("undepend", 2, 3, 0, 0, 0))
    .then(now("unblock", 1, 0, 0, 1, 0)).expect(safe and status == "Ok" and cur.st[0] == 2)
  run two_paths_and_cancelled_run = init
    .then(now("depend", 1, 2, 0, 0, 0)).then(now("depend", 1, 3, 0, 0, 0))
    .then(now("depend", 2, 4, 0, 0, 0)).then(now("depend", 3, 4, 0, 0, 0))
    .then(now("status", 4, 0, 10, 1, 0)).expect(safe and status == "Ok")
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 14 and rd.rd == 0)
    .then(now("undepend", 2, 4, 0, 0, 0))
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 14)
    .then(now("undepend", 3, 4, 0, 0, 0))
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.bk == 6)
    .then(now("status", 1, 0, 3, 0, 0)).expect(safe and status == "Unsatisfied_Dependency")
  run exact_removal_run = init
    .then(now("depend", 1, 2, 0, 0, 0)).then(now("depend", 1, 3, 0, 0, 0))
    .then(now("undepend", 1, 3, 0, 0, 0))
    .expect(safe and status == "Ok" and cur.dm[1] == 1 and cur.dm[2] == 0)
    .then(now("deps", 1, 0, 0, 0, 0)).expect(safe and rd.dd == 2 and rd.bk == 2)
  run guarded_signed_run = init
    .then(now("status", 1, 0, 2, 0, 0))
    .then(now("depend", 1, 2, 0, 0, 0))
    .then(now("assign", 1, 0, 0, 0, 0)).expect(safe and status == "Unsatisfied_Dependency" and cur.ph[0] == 0)
    .then(now("status", 2, 0, 3, 0, 0)).then(now("status", 2, 0, 9, 1, 0))
    .then(now("assign", 1, 0, 0, 0, 0)).expect(safe and status == "Ok" and cur.ph[0] == 1 and cur.st[0] == 3)
    .then(now("depend", 1, 3, 0, 0, 0)).expect(safe and status == "Ok" and cur.rev[0] == 2)
    .then(now("deliver", 1, 0, 0, 0, 0)).expect(safe and status == "Ok" and cur.ph[0] == 2)
    .then(now("accept", 1, 0, 0, 0, 0)).expect(safe and status == "Unsatisfied_Dependency" and cur.ph[0] == 2)
    .then(now("status", 3, 0, 3, 0, 0)).then(now("status", 3, 0, 9, 1, 0))
    .then(now("accept", 1, 0, 0, 0, 0)).expect(safe and status == "Ok" and cur.ph[0] == 3 and cur.st[0] == 9)
    .then(now("depend", 1, 4, 0, 0, 0))
    .then(now("reopen", 1, 0, 0, 0, 0)).expect(safe and status == "Unsatisfied_Dependency" and cur.ph[0] == 3)
    .then(now("status", 1, 0, 3, 2, 0)).expect(safe and status == "Managed_Task")
    .then(now("unblock", 1, 0, 0, 2, 0)).expect(safe and status == "Managed_Task")
    .then(now("deliver", 2, 0, 0, 0, 0)).expect(safe and status == "Illegal_Transition")
  run reopen_after_prerequisite_run = init
    .then(now("status", 1, 0, 2, 0, 0)).then(now("assign", 1, 0, 0, 0, 0))
    .then(now("deliver", 1, 0, 0, 0, 0)).then(now("accept", 1, 0, 0, 0, 0))
    .expect(safe and cur.ph[0] == 3)
    .then(now("reopen", 1, 0, 0, 0, 0)).expect(safe and status == "Ok" and cur.ph[0] == 1 and cur.st[0] == 3)
}
