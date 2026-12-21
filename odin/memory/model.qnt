// Independent finite model of versioned durable memory. Two scopes share the
// key k, two values, four deliveries and contending writers. One writer holds
// the store lock at a time, so a second begin is Busy. A begin decides and
// stages one append that no reader can see. A commit selects it. A crash
// before commit discards it on reopen. A crash after commit loses only the
// reply, so a retry of the same delivery replays the original revision.
//
// The model never reads the implementation. odin/memory/replay drives the
// production decision (decide, stage, select, reopen) with each input and
// compares heads, history, published blobs, pending state, receipts and the
// outcome at every step including init.
//
// Digest 1 and 2 are the two values. Digest 0 marks a tombstone. Scope
// numbers are 1 and 2. Verb 0 is put, 1 update and 2 delete. The parent of a
// revision is its version minus one. Revisions are bounded by the step guard.
module model {
  type Rev = { ver:int, par:int, st:int, dig:int }
  type Rc = { used:bool, sc:int, verb:int, rev:Rev }
  type Pend = { act:bool, sc:int, verb:int, dl:int, rev:Rev }
  type State = { h:List[List[Rev]], blob:List[bool], rc:List[Rc], pend:Pend }
  type Input = { op:str, sc:int, verb:int, exp:int, dl:int, dig:int }
  type Dec = { out:str, rev:Rev }
  type Out = { s:State, st:str }

  pure val noRev: Rev = { ver:0, par:0, st:0, dig:0 }
  pure val noRc: Rc = { used:false, sc:0, verb:0, rev:noRev }
  pure val noPend: Pend = { act:false, sc:0, verb:0, dl:0, rev:noRev }
  pure val blank: State = { h:List(List(), List()), blob:List(false, false), rc:List(noRc, noRc, noRc, noRc), pend:noPend }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, sc: int, verb: int, exp: int, dl: int, dig: int): Input =
    { op:op, sc:sc, verb:verb, exp:exp, dl:dl, dig:dig }
  pure def refuse(s: State, why: str): Out = { s:s, st:why }

  pure def headVer(s: State, sc: int): int = s.h[sc-1].length()
  pure def headLive(s: State, sc: int): bool =
    s.h[sc-1].length() > 0 and s.h[sc-1][s.h[sc-1].length() - 1].st == 1

  // The same delivery replays only for the same scope, verb, parent and value.
  pure def same(r: Rc, a: Input): bool =
    r.sc == a.sc and r.verb == a.verb and r.rev.par == a.exp and r.rev.dig == a.dig

  // Delivery resolves before freshness.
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

  pure def doBegin(s: State, a: Input): Out =
    if (s.pend.act) refuse(s, "Busy")
    else {
      val d = decide(s, a)
      if (d.out == "Append") { s:{ ...s, pend:{ act:true, sc:a.sc, verb:a.verb, dl:a.dl, rev:d.rev } }, st:"Staged" }
      else refuse(s, d.out)
    }

  // The commit publishes the blob, the row and the receipt together.
  pure def publish(s: State): State = {
    val p = s.pend
    { h:s.h.replaceAt(p.sc-1, s.h[p.sc-1].append(p.rev)),
      blob:(if (p.rev.st == 1) s.blob.replaceAt(p.rev.dig-1, true) else s.blob),
      rc:s.rc.replaceAt(p.dl-1, { used:true, sc:p.sc, verb:p.verb, rev:p.rev }),
      pend:noPend }
  }

  // A commit that names another scope never selects the staged append.
  pure def doCommit(s: State, a: Input, lost: bool): Out =
    if (not(s.pend.act)) refuse(s, "NoPending")
    else if (s.pend.sc != a.sc) refuse(s, "Mismatch")
    else { s:publish(s), st:(if (lost) "Lost" else "Ok") }

  pure def advance(s: State, a: Input): Out =
    if (a.op == "begin") doBegin(s, a)
    else if (a.op == "commit") doCommit(s, a, false)
    else if (a.op == "commit_lost") doCommit(s, a, true)
    else if (a.op == "reopen") refuse({ ...s, pend:noPend }, "Reopened")
    else refuse(s, "Invalid")

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0), status' = "Init"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(13).oneOf()
    nondet sc = 1.to(2).oneOf()
    nondet dl = 1.to(4).oneOf()
    nondet dg = 1.to(2).oneOf()
    nondet noise = 0.to(5).oneOf()
    val hv = headVer(cur, sc)
    val live = headLive(cur, sc)
    val exp = if (noise == 0 and hv > 0) hv - 1 else if (noise == 1) hv + 1 else hv
    val verb = if (not(live)) 0 else if (k < 5) 1 else 2
    val dig = if (verb == 2) 0 else dg
    val op = if (k < 7) "begin" else if (k < 10) "commit" else if (k < 11) "commit_lost"
      else if (k < 12) "reopen" else "commit"
    // The last commit slot names the other scope.
    val csc = if (k >= 13) 3 - sc else sc
    all {
      op == "begin" implies headVer(cur, sc) < 4,
      act(mk(op, (if (op == "begin") sc else csc), verb, exp, dl, dig))
    }
  }

  val safe = and {
    1.to(2).forall(i => and {
      // Monotone append only history that keeps every earlier row.
      cur.h[i-1].length() >= prev.h[i-1].length(),
      cur.h[i-1].length() <= prev.h[i-1].length() + 1,
      0.to(prev.h[i-1].length() - 1).forall(j => cur.h[i-1][j] == prev.h[i-1][j]),
      // Versions never reset and each parent is the version before.
      0.to(cur.h[i-1].length() - 1).forall(j => and { cur.h[i-1][j].ver == j + 1, cur.h[i-1][j].par == j }),
      // Every live row has a published blob and a tombstone has none.
      0.to(cur.h[i-1].length() - 1).forall(j =>
        if (cur.h[i-1][j].st == 1) cur.blob[cur.h[i-1][j].dig - 1] else cur.h[i-1][j].dig == 0),
      // Only the pending scope changes, and only by a commit.
      cur.h[i-1] != prev.h[i-1] implies and { prev.pend.act, prev.pend.sc == i, not(cur.pend.act) }
    }),
    // A staged append is invisible until selected and is bound to its head.
    cur.pend.act implies and {
      cur.pend.rev.par == headVer(cur, cur.pend.sc),
      cur.pend.rev.ver == cur.pend.rev.par + 1
    },
    status == "Staged" implies cur.h == prev.h,
    // Receipts are unique and each points at one committed row.
    1.to(4).forall(i =>
      if (cur.rc[i-1].used)
        and {
          cur.h[cur.rc[i-1].sc - 1].length() >= cur.rc[i-1].rev.ver,
          cur.h[cur.rc[i-1].sc - 1][cur.rc[i-1].rev.ver - 1] == cur.rc[i-1].rev
        }
      else true),
    1.to(4).forall(i => 1.to(4).forall(j =>
      (i < j and cur.rc[i-1].used and cur.rc[j-1].used) implies
        not(cur.rc[i-1].sc == cur.rc[j-1].sc and cur.rc[i-1].rev.ver == cur.rc[j-1].rev.ver))),
    // Published blobs never retract.
    1.to(2).forall(i => prev.blob[i-1] implies cur.blob[i-1]),
    // Rejections and replays change nothing.
    (status == "Conflict" or status == "Replay" or status == "Busy" or status == "Mismatch" or status == "NoPending")
      implies cur == prev
  }

  // Named witnesses.
  action put1 = init.then(act(mk("begin", 1, 0, 0, 1, 1)))
  action first = put1.then(act(mk("commit", 1, 0, 0, 0, 0)))
  action second = first.then(act(mk("begin", 1, 1, 1, 2, 2))).then(act(mk("commit", 1, 0, 0, 0, 0)))

  run stage_run = put1
    .expect(safe and status == "Staged" and cur.h == blank.h and cur.blob == blank.blob and cur.pend.act and cur.rc == blank.rc)
  run append_run = first
    .expect(safe and status == "Ok" and cur.h[0].length() == 1 and cur.h[1].length() == 0 and cur.blob == List(true, false)
      and cur.rc[0].used and not(cur.pend.act) and cur.h[0][0].par == 0)
  run busy_run = put1.then(act(mk("begin", 2, 0, 0, 2, 2)))
    .expect(safe and status == "Busy" and cur.pend.sc == 1 and cur.h == blank.h)
  run crash_before_run = put1.then(act(mk("reopen", 0, 0, 0, 0, 0)))
    .expect(safe and status == "Reopened" and not(cur.pend.act) and cur.h == blank.h and cur.blob == blank.blob and cur.rc == blank.rc)
    .then(act(mk("begin", 1, 0, 0, 1, 1)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and cur.h[0].length() == 1 and cur.h[0][0].ver == 1)
  run crash_after_run = put1.then(act(mk("commit_lost", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Lost" and cur.h[0].length() == 1 and cur.rc[0].used)
    .then(act(mk("reopen", 0, 0, 0, 0, 0)))
    .then(act(mk("begin", 1, 0, 0, 1, 1)))
    .expect(safe and status == "Replay" and cur.h[0].length() == 1 and not(cur.pend.act))
  run stale_run = first.then(act(mk("begin", 1, 1, 0, 2, 2)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 1 and not(cur.pend.act))
    .then(act(mk("begin", 1, 0, 0, 2, 2)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 1)
    .then(act(mk("begin", 1, 1, 2, 2, 2)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 1)
  run duplicate_run = second
    .expect(safe and status == "Ok" and cur.h[0].length() == 2 and cur.h[0][1].par == 1)
    .then(act(mk("begin", 1, 0, 0, 1, 1)))
    .expect(safe and status == "Replay" and cur.h[0].length() == 2 and not(cur.pend.act))
    .then(act(mk("begin", 1, 1, 1, 2, 2)))
    .expect(safe and status == "Replay" and cur.h[0].length() == 2)
  run changed_run = first.then(act(mk("begin", 1, 0, 0, 1, 2)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 1)
    .then(act(mk("begin", 1, 2, 1, 1, 0)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 1)
    .then(act(mk("begin", 2, 0, 0, 1, 1)))
    .expect(safe and status == "Conflict" and cur.h[1].length() == 0)
  run scope_run = first.then(act(mk("begin", 2, 0, 0, 2, 1)))
    .then(act(mk("commit", 2, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and cur.h[0].length() == 1 and cur.h[1].length() == 1 and cur.h[1][0].par == 0)
    .then(act(mk("begin", 1, 1, 1, 3, 2)))
    .then(act(mk("commit", 2, 0, 0, 0, 0)))
    .expect(safe and status == "Mismatch" and cur.pend.act and cur.pend.sc == 1 and cur.h[0].length() == 1 and cur.h[1].length() == 1)
    .then(act(mk("reopen", 0, 0, 0, 0, 0)))
    .expect(safe and not(cur.pend.act) and cur.h[0].length() == 1 and cur.h[1].length() == 1)
  run delete_run = second.then(act(mk("begin", 1, 2, 2, 3, 0)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and cur.h[0].length() == 3 and cur.h[0][2].st == 0 and cur.h[0][2].dig == 0 and cur.blob == List(true, true))
    .then(act(mk("begin", 1, 1, 3, 4, 1)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 3)
    .then(act(mk("begin", 1, 0, 0, 4, 1)))
    .expect(safe and status == "Conflict" and cur.h[0].length() == 3)
  run recreate_run = second.then(act(mk("begin", 1, 2, 2, 3, 0)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .then(act(mk("begin", 1, 0, 3, 4, 2)))
    .then(act(mk("commit", 1, 0, 0, 0, 0)))
    .expect(safe and status == "Ok" and cur.h[0].length() == 4 and cur.h[0][3].ver == 4 and cur.h[0][3].par == 3
      and cur.h[0][3].st == 1 and cur.h[0][1].st == 1 and cur.h[0][2].st == 0)
}
