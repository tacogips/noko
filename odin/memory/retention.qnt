// Independent finite model of R5 memory retention. Two scopes share one key
// k, three digests and contending writers. One writer holds the store lock at
// a time, so every store operation during a pending append is Busy. A begin
// stages one append that no reader sees. A commit selects it, clears the
// query index validity and advances the generation. A crash before commit
// discards it on reopen. A crash after commit loses only the reply.
//
// Digest 1 and 2 are the values of appends. Digest 3 exists only as staged
// output bytes. Digest 0 marks a tombstone. Scope numbers are 1 and 2. Each
// scope has one snapshot slot and one output slot, both named by ID 1.
// A snapshot manifest is the (version, digest) of the head at capture. An
// output is none (0), active (1) or released (2). The index holds a present
// flag, a validity flag, a mark over all revisions and one row per scope.
// A plan holds the generation and the candidate flags it saw.
//
// The model never reads the implementation. odin/memory/retention_replay
// drives the production decisions (decide, stage, select, reopen,
// decide_capture, decide_stage, decide_release, fresh, after_append,
// collectable and admit) with each input and compares heads, history, blobs,
// receipts, snapshots, outputs, index, generation, plan and the outcome at
// every step including init.
module retention {
  type Rev = { ver:int, par:int, st:int, dig:int }
  type Rc = { used:bool, sc:int, verb:int, rev:Rev }
  type Pend = { act:bool, sc:int, verb:int, dl:int, rev:Rev }
  type Snap = { used:bool, ver:int, dig:int, pin:bool }
  type Out = { st:int, dig:int }
  type Idx = { present:bool, valid:bool, mark:int, rows:List[int] }
  type Plan = { act:bool, gen:int, cands:List[bool] }
  type State = { h:List[List[Rev]], blob:List[bool], rc:List[Rc], pend:Pend, snap:List[Snap], out:List[Out], idx:Idx, gen:int, plan:Plan }
  type Input = { op:str, sc:int, verb:int, exp:int, dl:int, dig:int }
  type Dec = { out:str, rev:Rev }
  type Res = { s:State, st:str }

  pure val noRev: Rev = { ver:0, par:0, st:0, dig:0 }
  pure val noRc: Rc = { used:false, sc:0, verb:0, rev:noRev }
  pure val noPend: Pend = { act:false, sc:0, verb:0, dl:0, rev:noRev }
  pure val noSnap: Snap = { used:false, ver:0, dig:0, pin:false }
  pure val noOut: Out = { st:0, dig:0 }
  pure val noPlan: Plan = { act:false, gen:0, cands:List(false, false, false) }
  pure val blank: State = {
    h:List(List(), List()), blob:List(false, false, false), rc:List(noRc, noRc, noRc, noRc), pend:noPend,
    snap:List(noSnap, noSnap), out:List(noOut, noOut),
    idx:{ present:false, valid:false, mark:0, rows:List(0, 0) }, gen:0, plan:noPlan
  }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, sc: int, verb: int, exp: int, dl: int, dig: int): Input =
    { op:op, sc:sc, verb:verb, exp:exp, dl:dl, dig:dig }
  pure def refuse(s: State, why: str): Res = { s:s, st:why }

  pure def headVer(s: State, sc: int): int = s.h[sc-1].length()
  pure def headRev(s: State, sc: int): Rev =
    if (s.h[sc-1].length() == 0) noRev else s.h[sc-1][s.h[sc-1].length() - 1]
  pure def headLive(s: State, sc: int): bool =
    s.h[sc-1].length() > 0 and s.h[sc-1][s.h[sc-1].length() - 1].st == 1
  pure def headCode(s: State, sc: int): int =
    if (s.h[sc-1].length() == 0) 0 else headRev(s, sc).ver * 10 + headRev(s, sc).dig

  // The mark covers every revision of every scope.
  pure def revSum(l: List[Rev], sc: int): int = l.foldl(0, (a, r) => a + sc * 17 + r.ver * 7 + r.dig * 3 + 1)
  pure def markOf(s: State): int = revSum(s.h[0], 1) + revSum(s.h[1], 2)
  pure def rowsOf(s: State): List[int] = List(headCode(s, 1), headCode(s, 2))
  pure def indexFresh(s: State): bool =
    s.idx.present and s.idx.valid and s.idx.mark == markOf(s) and s.idx.rows == rowsOf(s)

  // Reachability from every root kind.
  pure def isHead(s: State, d: int): bool =
    1.to(2).exists(sc => headLive(s, sc) and headRev(s, sc).dig == d)
  pure def isHist(s: State, d: int): bool =
    1.to(2).exists(sc => 0.to(s.h[sc-1].length() - 2).exists(j => s.h[sc-1][j].st == 1 and s.h[sc-1][j].dig == d))
  pure def isSnap(s: State, d: int): bool =
    1.to(2).exists(sc => s.snap[sc-1].used and not(s.snap[sc-1].pin) and s.snap[sc-1].dig == d)
  pure def isPinned(s: State, d: int): bool =
    1.to(2).exists(sc => s.snap[sc-1].used and s.snap[sc-1].pin and s.snap[sc-1].dig == d)
  pure def isActive(s: State, d: int): bool =
    1.to(2).exists(sc => s.out[sc-1].st == 1 and s.out[sc-1].dig == d)
  pure def isRooted(s: State, d: int): bool =
    isHead(s, d) or isHist(s, d) or isSnap(s, d) or isPinned(s, d) or isActive(s, d)
  pure def candsOf(s: State): List[bool] =
    range(0, 3).foldl(List(), (a, i) => a.append(s.blob[i] and not(isRooted(s, i + 1))))
  pure def anyCand(c: List[bool]): bool = c.foldl(false, (x, y) => x or y)
  pure def dropped(b: List[bool], c: List[bool]): List[bool] = range(0, 3).foldl(List(), (a, i) => a.append(b[i] and not(c[i])))

  // The same delivery replays only for the same scope, verb, parent and value.
  pure def same(r: Rc, a: Input): bool =
    r.sc == a.sc and r.verb == a.verb and r.rev.par == a.exp and r.rev.dig == a.dig

  pure def decide(s: State, a: Input): Dec = {
    val r = s.rc[a.dl-1]
    val hv = headVer(s, a.sc)
    val live = headLive(s, a.sc)
    if (r.used) (if (same(r, a)) { out:"Replay", rev:r.rev } else { out:"Conflict", rev:noRev })
    else if (a.exp != hv) { out:"Conflict", rev:noRev }
    else if (a.verb == 0 and live) { out:"Conflict", rev:noRev }
    else if (a.verb != 0 and not(live)) { out:"Conflict", rev:noRev }
    else { out:"Append", rev:{ ver:hv + 1, par:hv, st:(if (a.verb == 2) 0 else 1), dig:a.dig } }
  }

  pure def doBegin(s: State, a: Input): Res =
    if (s.pend.act) refuse(s, "Busy")
    else {
      val d = decide(s, a)
      if (d.out == "Append") { s:{ ...s, pend:{ act:true, sc:a.sc, verb:a.verb, dl:a.dl, rev:d.rev } }, st:"Staged" }
      else refuse(s, d.out)
    }

  // The commit publishes the blob, the row and the receipt together, clears
  // the index validity and advances the generation.
  pure def publish(s: State): State = {
    val p = s.pend
    { ...s,
      h:s.h.replaceAt(p.sc-1, s.h[p.sc-1].append(p.rev)),
      blob:(if (p.rev.st == 1) s.blob.replaceAt(p.rev.dig-1, true) else s.blob),
      rc:s.rc.replaceAt(p.dl-1, { used:true, sc:p.sc, verb:p.verb, rev:p.rev }),
      pend:noPend,
      idx:{ ...s.idx, valid:false },
      gen:s.gen + 1 }
  }

  pure def doCommit(s: State, a: Input, lost: bool): Res =
    if (not(s.pend.act)) refuse(s, "NoPending")
    else if (s.pend.sc != a.sc) refuse(s, "Mismatch")
    else { s:publish(s), st:(if (lost) "Lost" else "Ok") }

  pure def doSnapshot(s: State, a: Input): Res = {
    val sn = s.snap[a.sc-1]
    val v = headVer(s, a.sc)
    val dg = if (headLive(s, a.sc)) headRev(s, a.sc).dig else 0
    if (not(sn.used))
      { s:{ ...s, snap:s.snap.replaceAt(a.sc-1, { used:true, ver:v, dig:dg, pin:false }), gen:s.gen + 1 }, st:"Captured" }
    else if (sn.ver == v and sn.dig == dg) refuse(s, "SnapReplay")
    else refuse(s, "SnapConflict")
  }

  pure def doPin(s: State, a: Input, target: bool): Res = {
    val sn = s.snap[a.sc-1]
    if (not(sn.used)) refuse(s, "NotFound")
    else if (sn.pin == target) refuse(s, "PinReplay")
    else { s:{ ...s, snap:s.snap.replaceAt(a.sc-1, { ...sn, pin:target }), gen:s.gen + 1 }, st:(if (target) "Pinned" else "Unpinned") }
  }

  pure def doStage(s: State, a: Input): Res = {
    val o = s.out[a.sc-1]
    if (o.st == 0)
      { s:{ ...s, blob:s.blob.replaceAt(a.dig-1, true), out:s.out.replaceAt(a.sc-1, { st:1, dig:a.dig }), gen:s.gen + 1 }, st:"OutStaged" }
    else if (o.st == 1 and o.dig == a.dig) refuse(s, "OutReplay")
    else refuse(s, "OutConflict")
  }

  pure def doRelease(s: State, a: Input): Res = {
    val o = s.out[a.sc-1]
    if (o.st == 0) refuse(s, "NotFound")
    else if (o.st == 1) { s:{ ...s, out:s.out.replaceAt(a.sc-1, { st:2, dig:0 }), gen:s.gen + 1 }, st:"Released" }
    else refuse(s, "ReleaseReplay")
  }

  pure def doRebuild(s: State): Res =
    { s:{ ...s, idx:{ present:true, valid:true, mark:markOf(s), rows:rowsOf(s) } }, st:"Rebuilt" }

  pure def doQuery(s: State): Res = refuse(s, if (indexFresh(s)) "Fresh" else "Stale")

  // A derived row damaged outside the store, mark first and then one row.
  pure def doCorrupt(s: State, a: Input): Res =
    if (not(s.idx.present)) refuse(s, "NoIndex")
    else if (a.verb == 0) { s:{ ...s, idx:{ ...s.idx, mark:s.idx.mark + 1 } }, st:"Corrupted" }
    else { s:{ ...s, idx:{ ...s.idx, rows:s.idx.rows.replaceAt(a.sc-1, s.idx.rows[a.sc-1] + 1) } }, st:"Corrupted" }

  pure def doPlan(s: State): Res =
    { s:{ ...s, plan:{ act:true, gen:s.gen, cands:candsOf(s) } }, st:"Planned" }

  // Apply admits only the exact plan and then deletes exactly its candidates.
  pure def doApply(s: State, lost: bool): Res = {
    val now = candsOf(s)
    if (not(s.plan.act)) refuse(s, "NoPlan")
    else if (s.plan.gen == s.gen and s.plan.cands == now)
      { s:{ ...s, blob:dropped(s.blob, now), gen:(if (anyCand(now)) s.gen + 1 else s.gen), plan:(if (anyCand(now)) noPlan else s.plan) },
        st:(if (lost) "AppliedLost" else "Applied") }
    else refuse(s, "StalePlan")
  }

  pure def advance(s: State, a: Input): Res =
    if (a.op == "begin") doBegin(s, a)
    else if (a.op == "commit") doCommit(s, a, false)
    else if (a.op == "commit_lost") doCommit(s, a, true)
    else if (a.op == "reopen") refuse({ ...s, pend:noPend }, "Reopened")
    else if (s.pend.act) refuse(s, "Busy")
    else if (a.op == "snapshot") doSnapshot(s, a)
    else if (a.op == "pin") doPin(s, a, true)
    else if (a.op == "unpin") doPin(s, a, false)
    else if (a.op == "stage") doStage(s, a)
    else if (a.op == "release") doRelease(s, a)
    else if (a.op == "rebuild") doRebuild(s)
    else if (a.op == "rebuild_stop") refuse(s, "Stopped")
    else if (a.op == "query") doQuery(s)
    else if (a.op == "corrupt") doCorrupt(s, a)
    else if (a.op == "plan") doPlan(s)
    else if (a.op == "apply") doApply(s, false)
    else if (a.op == "apply_stop") refuse(s, "Stopped")
    else if (a.op == "apply_lost") doApply(s, true)
    else refuse(s, "Invalid")

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0), status' = "Init"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  pure val OPS = List("begin", "begin", "begin", "commit", "commit", "commit_lost", "commit_other", "reopen",
    "snapshot", "pin", "unpin", "stage", "stage", "release", "rebuild", "rebuild_stop", "query", "corrupt",
    "plan", "plan", "apply", "apply", "apply_stop", "apply_lost")

  action step = {
    nondet k = 0.to(OPS.length() - 1).oneOf()
    nondet sc = 1.to(2).oneOf()
    nondet dl = 1.to(4).oneOf()
    nondet dg = 1.to(2).oneOf()
    nondet sg = 1.to(3).oneOf()
    nondet noise = 0.to(5).oneOf()
    val hv = headVer(cur, sc)
    val live = headLive(cur, sc)
    val exp = if (noise == 0 and hv > 0) hv - 1 else if (noise == 1) hv + 1 else hv
    val verb = if (not(live)) 0 else if (noise < 4) 1 else 2
    val dig = if (verb == 2) 0 else dg
    val op = OPS[k]
    val opn = if (op == "commit_other") "commit" else op
    val fsc = if (op == "commit_other") 3 - sc else sc
    val fdg = if (op == "stage") sg else dig
    all {
      op == "begin" implies headVer(cur, sc) < 3,
      act(mk(opn, fsc, (if (op == "corrupt") noise % 2 else verb), exp, dl, fdg))
    }
  }

  val safe = and {
    1.to(2).forall(i => and {
      // Monotone append only history that keeps every earlier row.
      cur.h[i-1].length() >= prev.h[i-1].length(),
      cur.h[i-1].length() <= prev.h[i-1].length() + 1,
      0.to(prev.h[i-1].length() - 1).forall(j => cur.h[i-1][j] == prev.h[i-1][j]),
      0.to(cur.h[i-1].length() - 1).forall(j => and { cur.h[i-1][j].ver == j + 1, cur.h[i-1][j].par == j }),
      // A snapshot manifest never changes after capture, only its pin.
      prev.snap[i-1].used implies and {
        cur.snap[i-1].used, cur.snap[i-1].ver == prev.snap[i-1].ver, cur.snap[i-1].dig == prev.snap[i-1].dig
      },
      // An output never returns to active and never changes bytes while active.
      prev.out[i-1].st == 2 implies cur.out[i-1].st == 2,
      prev.out[i-1].st == 1 implies and { cur.out[i-1].st >= 1, cur.out[i-1].st == 1 implies cur.out[i-1].dig == prev.out[i-1].dig },
      // Every root resolves to a blob.
      0.to(cur.h[i-1].length() - 1).forall(j =>
        if (cur.h[i-1][j].st == 1) cur.blob[cur.h[i-1][j].dig - 1] else cur.h[i-1][j].dig == 0),
      cur.snap[i-1].used and cur.snap[i-1].dig > 0 implies cur.blob[cur.snap[i-1].dig - 1],
      cur.out[i-1].st == 1 implies cur.blob[cur.out[i-1].dig - 1]
    }),
    // Receipts are unique and each points at one committed row.
    1.to(4).forall(i =>
      if (cur.rc[i-1].used)
        and {
          cur.h[cur.rc[i-1].sc - 1].length() >= cur.rc[i-1].rev.ver,
          cur.h[cur.rc[i-1].sc - 1][cur.rc[i-1].rev.ver - 1] == cur.rc[i-1].rev
        }
      else true),
    // A staged append is invisible until selected.
    cur.pend.act implies and {
      cur.pend.rev.par == headVer(cur, cur.pend.sc),
      cur.pend.rev.ver == cur.pend.rev.par + 1
    },
    status == "Staged" implies cur.h == prev.h,
    // A blob row disappears only by an applied plan and only when no root named it.
    1.to(3).forall(d => (prev.blob[d-1] and not(cur.blob[d-1])) implies and {
      status == "Applied" or status == "AppliedLost",
      not(isRooted(prev, d))
    }),
    // Published blobs otherwise never retract.
    (status != "Applied" and status != "AppliedLost") implies 1.to(3).forall(d => prev.blob[d-1] implies cur.blob[d-1]),
    // A commit clears index validity and an index answers only when fresh.
    (status == "Ok" or status == "Lost") implies not(cur.idx.valid),
    status == "Fresh" implies and { cur.idx.valid, cur.idx.mark == markOf(cur), cur.idx.rows == rowsOf(cur) },
    // A refusal, a replay, an interrupted step and a read change nothing.
    (status == "Conflict" or status == "Replay" or status == "Busy" or status == "Mismatch" or status == "NoPending"
      or status == "SnapConflict" or status == "SnapReplay" or status == "PinReplay" or status == "OutConflict"
      or status == "OutReplay" or status == "ReleaseReplay" or status == "NotFound" or status == "Stale"
      or status == "Fresh" or status == "Stopped" or status == "StalePlan" or status == "NoPlan" or status == "NoIndex")
      implies cur == prev
  }

  // Named witnesses.
  action put1 = init.then(act(mk("begin", 1, 0, 0, 1, 1)))
  action first = put1.then(act(mk("commit", 1, 0, 0, 0, 0)))
  action second = first.then(act(mk("begin", 1, 1, 1, 2, 2))).then(act(mk("commit", 1, 0, 0, 0, 0)))
  action staged3 = init.then(act(mk("stage", 1, 0, 0, 0, 3)))
  action released3 = staged3.then(act(mk("release", 1, 0, 0, 0, 0)))

  run capture_run = first.then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Captured" and cur.snap[0].used and cur.snap[0].ver == 1 and cur.snap[0].dig == 1
      and not(cur.snap[0].pin) and cur.gen == 2 and not(cur.snap[1].used))
    .then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .expect(safe and status == "SnapReplay" and cur.gen == 2)
  run changed_capture_run = first.then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .then(act(mk("begin", 1, 1, 1, 2, 2)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .expect(safe and status == "SnapConflict" and cur.snap[0].ver == 1 and cur.snap[0].dig == 1 and cur.h[0].length() == 2)
  run pin_run = first.then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .then(act(mk("pin", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Pinned" and cur.snap[0].pin and cur.gen == 3)
    .then(act(mk("pin", 1, 0, 0, 0, 0)))
    .expect(safe and status == "PinReplay" and cur.gen == 3)
    .then(act(mk("pin", 2, 0, 0, 0, 0)))
    .expect(safe and status == "NotFound")
  run unpin_twice_run = first.then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .then(act(mk("pin", 1, 0, 0, 0, 0)))
    .then(act(mk("unpin", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Unpinned" and not(cur.snap[0].pin) and cur.snap[0].used and cur.gen == 4)
    .then(act(mk("unpin", 1, 0, 0, 0, 0)))
    .expect(safe and status == "PinReplay" and not(cur.snap[0].pin) and cur.gen == 4)
  run stage_out_run = staged3
    .expect(safe and status == "OutStaged" and cur.blob == List(false, false, true) and cur.out[0].st == 1 and cur.out[0].dig == 3 and cur.gen == 1)
    .then(act(mk("stage", 1, 0, 0, 0, 3)))
    .expect(safe and status == "OutReplay" and cur.gen == 1)
    .then(act(mk("stage", 1, 0, 0, 0, 2)))
    .expect(safe and status == "OutConflict" and cur.out[0].dig == 3)
  run release_run = released3
    .expect(safe and status == "Released" and cur.out[0].st == 2 and cur.out[0].dig == 0 and cur.blob == List(false, false, true))
    .then(act(mk("release", 1, 0, 0, 0, 0)))
    .expect(safe and status == "ReleaseReplay")
    .then(act(mk("stage", 1, 0, 0, 0, 3)))
    .expect(safe and status == "OutConflict" and cur.out[0].st == 2)
    .then(act(mk("release", 2, 0, 0, 0, 0)))
    .expect(safe and status == "NotFound")
  run pending_run = put1
    .expect(safe and status == "Staged" and cur.blob == blank.blob and cur.h == blank.h and cur.gen == 0)
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Busy" and cur.pend.act)
    .then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Busy")
    .then(act(mk("stage", 2, 0, 0, 0, 1)))
    .expect(safe and status == "Busy" and cur.blob == blank.blob)
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and cur.blob == List(true, false, false) and cur.gen == 1)
  run invalidate_run = first.then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale" and not(cur.idx.present))
    .then(act(mk("rebuild", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Rebuilt" and cur.idx.valid and cur.gen == 1)
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Fresh")
    .then(act(mk("begin", 1, 1, 1, 2, 1)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and not(cur.idx.valid) and cur.idx.present)
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale")
    .then(act(mk("begin", 1, 1, 2, 3, 1)))
    .then(act(mk("begin", 1, 0, 0, 1, 1)))
    .expect(safe and status == "Busy")
  run interrupted_rebuild_run = first.then(act(mk("rebuild_stop", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stopped" and not(cur.idx.present))
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale")
    .then(act(mk("rebuild", 0, 0, 0, 0, 0)))
    .then(act(mk("begin", 1, 1, 1, 2, 2)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .then(act(mk("rebuild_stop", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stopped" and cur.idx.present and not(cur.idx.valid))
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale")
    .then(act(mk("rebuild", 0, 0, 0, 0, 0)))
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Fresh")
  run corrupt_query_run = second.then(act(mk("rebuild", 0, 0, 0, 0, 0)))
    .then(act(mk("corrupt", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Corrupted" and cur.idx.valid)
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale")
    .then(act(mk("rebuild", 0, 0, 0, 0, 0)))
    .then(act(mk("corrupt", 1, 1, 0, 0, 0)))
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stale")
    .then(act(mk("rebuild", 0, 0, 0, 0, 0)))
    .then(act(mk("query", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Fresh")
  run plan_drift_run = released3.then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Planned" and cur.plan.cands == List(false, false, true) and cur.plan.gen == 2)
    .then(act(mk("stage", 2, 0, 0, 0, 3)))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "StalePlan" and cur.blob == List(false, false, true) and cur.out[1].st == 1)
  run protected_run = second.then(act(mk("stage", 2, 0, 0, 0, 3)))
    .then(act(mk("snapshot", 1, 0, 0, 0, 0)))
    .then(act(mk("pin", 1, 0, 0, 0, 0)))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Planned" and cur.plan.cands == List(false, false, false))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Applied" and cur.blob == List(true, true, true))
  run delete_run = released3.then(act(mk("plan", 0, 0, 0, 0, 0)))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Applied" and cur.blob == List(false, false, false) and cur.out[0].st == 2 and cur.gen == 3 and not(cur.plan.act))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "NoPlan")
  run shared_run = staged3.then(act(mk("stage", 2, 0, 0, 0, 3)))
    .then(act(mk("release", 1, 0, 0, 0, 0)))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Planned" and cur.plan.cands == List(false, false, false))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Applied" and cur.blob == List(false, false, true))
    .then(act(mk("release", 2, 0, 0, 0, 0)))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Planned" and cur.plan.cands == List(false, false, true))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Applied" and cur.blob == List(false, false, false))
  run historical_run = second.then(act(mk("begin", 1, 2, 2, 3, 0)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Planned" and cur.plan.cands == List(false, false, false) and cur.blob == List(true, true, false))
  run mismatch_run = put1.then(act(mk("commit", 2, 0, 0, 0, 0)))
    .expect(safe and status == "Mismatch" and cur.pend.act and cur.pend.sc == 1 and cur.h == blank.h and cur.blob == blank.blob)
  run crash_before_run = put1.then(act(mk("reopen", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Reopened" and not(cur.pend.act) and cur.h == blank.h and cur.blob == blank.blob and cur.gen == 0)
    .then(act(mk("begin", 1, 0, 0, 1, 1)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and cur.h[0].length() == 1)
    .then(act(mk("stage", 1, 0, 0, 0, 3)))
    .then(act(mk("release", 1, 0, 0, 0, 0)))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .then(act(mk("apply_stop", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Stopped" and cur.blob == List(true, false, true))
    .then(act(mk("apply", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Applied" and cur.blob == List(true, false, false))
  run crash_after_run = put1.then(act(mk("commit_lost", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Lost" and cur.h[0].length() == 1 and cur.rc[0].used and not(cur.idx.valid))
    .then(act(mk("reopen", 0, 0, 0, 0, 0)))
    .then(act(mk("begin", 1, 0, 0, 1, 1)))
    .expect(safe and status == "Replay" and cur.h[0].length() == 1 and not(cur.pend.act))
    .then(act(mk("stage", 1, 0, 0, 0, 3)))
    .then(act(mk("release", 1, 0, 0, 0, 0)))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .then(act(mk("apply_lost", 0, 0, 0, 0, 0)))
    .expect(safe and status == "AppliedLost" and cur.blob == List(true, false, false))
    .then(act(mk("plan", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Planned" and cur.plan.cands == List(false, false, false))
}
