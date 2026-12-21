// Independent finite model of the `noko knowledge` operator. Two scopes (A is
// the caller's, B is another), four slots, two competing writers that differ
// only in the version they claim, bad consent, failed input, duplicate links,
// deletion and reopen. It never reads the implementation. The replay in
// odin/knowledgecli/replay drives the compiled production code with the inputs
// alone (real argv, a real store, payload on a regular-file stdin) and compares
// the refusal reason, whether the payload was read, the store version, the
// visible IDs, revisions, links, content bytes and the state a fresh handle
// reopens.
//
// Slots: 1 and 2 are notes the caller may create in scope A. Slot 3 is a live
// user note of scope B and slot 4 a live protected (system) note of scope A;
// both are seeded at init, so the version starts at 2. Neither is ever visible
// to the caller: every action on them is not-found, as if absent.
module cli {
  type Note = { live:bool, tomb:bool, rev:int }
  type State = { ver:int, n:List[Note], edge:List[bool] }
  // bad: 0 consent matches, 1 verb, 2 ID, 3 scope, 4 version, 5 revision, 6 peer.
  // junk: 1 when the payload is not UTF-8 Markdown.
  type Input = { op:str, slot:int, peer:int, ver:int, rev:int, pre:int, bad:int, junk:int }
  type Out = { s:State, st:str, rd:bool }

  pure val dead: Note = { live:false, tomb:false, rev:0 }
  pure val seeded: Note = { live:true, tomb:false, rev:1 }
  pure val blank: State = { ver:2, n:List(dead, dead, seeded, seeded), edge:List(false, false) }

  var cur: State
  var prev: State
  var inp: Input
  var status: str
  var read: bool

  pure def mk(op: str, slot: int, peer: int, ver: int, rev: int, prv: int, bad: int, junk: int): Input =
    { op:op, slot:slot, peer:peer, ver:ver, rev:rev, pre:prv, bad:bad, junk:junk }
  pure def refuse(s: State, why: str, rd: bool): Out = { s:s, st:why, rd:rd }
  pure def ok(s: State, rd: bool): Out = { s:s, st:"ok", rd:rd }
  pure def visible(s: State, i: int): bool = i >= 1 and i <= 2 and s.n[i-1].live
  pure def setNote(s: State, i: int, t: Note): List[Note] = s.n.replaceAt(i-1, t)

  pure def doCreate(s: State, a: Input): Out =
    if (a.slot < 1 or a.slot > 4 or s.n[a.slot-1].live or s.n[a.slot-1].tomb) refuse(s, "id-unavailable", false)
    else if (a.junk == 1) refuse(s, "input-not-text", true)
    else ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, { live:true, tomb:false, rev:1 }) }, true)

  pure def doEdit(s: State, a: Input): Out =
    if (not(visible(s, a.slot))) refuse(s, "not-found", false)
    else if (a.rev != s.n[a.slot-1].rev) refuse(s, "stale-revision", false)
    else if (a.junk == 1) refuse(s, "input-not-text", true)
    else ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, { ...s.n[a.slot-1], rev:s.n[a.slot-1].rev + 1 }) }, true)

  pure def doLink(s: State, a: Input): Out =
    if (not(visible(s, a.slot))) refuse(s, "not-found", false)
    else if (a.rev != s.n[a.slot-1].rev) refuse(s, "stale-revision", false)
    else if (not(visible(s, a.peer))) refuse(s, "not-found", false)
    else if (a.pre != s.n[a.peer-1].rev) refuse(s, "stale-revision", false)
    else if (s.edge[a.slot-1]) ok(s, false)
    else ok({ ...s, ver:s.ver + 1, n:setNote(s, a.slot, { ...s.n[a.slot-1], rev:s.n[a.slot-1].rev + 1 }),
              edge:s.edge.replaceAt(a.slot-1, true) }, false)

  pure def doDelete(s: State, a: Input): Out =
    if (not(visible(s, a.slot))) refuse(s, "not-found", false)
    else if (a.rev != s.n[a.slot-1].rev) refuse(s, "stale-revision", false)
    else ok({ ver:s.ver + 1, n:setNote(s, a.slot, { live:false, tomb:true, rev:s.n[a.slot-1].rev + 1 }),
              edge:List(false, false) }, false)

  // Consent is compared before the store version, and both before any target
  // or payload. A refusal never reads input and never changes state.
  pure def advance(s: State, a: Input): Out =
    if (a.op == "reopen") ok(s, false)
    else if (a.bad != 0) refuse(s, "consent-mismatch", false)
    else if (a.ver != s.ver) refuse(s, "stale-version", false)
    else if (a.op == "create") doCreate(s, a)
    else if (a.op == "edit") doEdit(s, a)
    else if (a.op == "link") doLink(s, a)
    else if (a.op == "delete") doDelete(s, a)
    else refuse(s, "invalid", false)

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init", 0, 0, 0, 0, 0, 0, 0), status' = "ok", read' = false
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st, read' = d.rd }
  }

  action step = {
    nondet k = 0.to(15).oneOf()
    nondet i = 1.to(4).oneOf()
    nondet j = 1.to(4).oneOf()
    nondet noise = 0.to(29).oneOf()
    val ver = if (noise == 0) cur.ver - 1 else cur.ver
    val rev = if (noise == 1) cur.n[i-1].rev + 1 else cur.n[i-1].rev
    val prv = if (noise == 2) cur.n[j-1].rev + 1 else cur.n[j-1].rev
    val bad = if (noise >= 3 and noise <= 8) noise - 2 else 0
    val junk = if (noise == 9) 1 else 0
    val op = if (k < 4) "create" else if (k < 8) "edit" else if (k < 11) "link"
      else if (k < 14) "delete" else "reopen"
    all {
      op == "link" implies (i <= 2 and j != i),
      act(mk(op, i, if (op == "link") j else 0, ver, if (op == "create") 0 else rev, prv, bad, junk))
    }
  }

  val safe = and {
    cur.ver >= prev.ver,
    // Only effective commands move the version, and only by one.
    cur.ver == prev.ver or cur.ver == prev.ver + 1,
    status != "ok" implies cur == prev,
    status != "ok" implies cur.ver == prev.ver,
    // Refusals before admission never read the payload.
    (status == "consent-mismatch" or status == "stale-version" or status == "not-found"
      or status == "stale-revision" or status == "id-unavailable") implies not(read),
    read implies (inp.op == "create" or inp.op == "edit"),
    // Hidden material is never touched by the caller.
    cur.n[2] == seeded and cur.n[3] == seeded,
    1.to(2).forall(i => and {
      cur.n[i-1].live implies cur.n[i-1].rev >= 1,
      cur.n[i-1].live implies not(cur.n[i-1].tomb),
      cur.edge[i-1] implies and { cur.n[i-1].live, cur.n[2-i].live }
    })
  }

  // Named witnesses.
  action first = init.then(act(mk("create", 1, 0, 2, 0, 0, 0, 0)))
  action two = first.then(act(mk("create", 2, 0, 3, 0, 0, 0, 0)))
  run create_edit_run = two.then(act(mk("edit", 1, 0, 4, 1, 0, 0, 0)))
    .expect(safe and status == "ok" and read and cur.n[0].rev == 2 and cur.ver == 5)
  run stale_writer_run = first.then(act(mk("create", 2, 0, 2, 0, 0, 0, 0)))
    .expect(safe and status == "stale-version" and not(read) and cur.ver == 3 and not(cur.n[1].live))
  run consent_run = first.then(act(mk("edit", 1, 0, 3, 1, 0, 2, 0)))
    .expect(safe and status == "consent-mismatch" and not(read) and cur.n[0].rev == 1)
    .then(act(mk("create", 2, 0, 3, 0, 0, 4, 0)))
    .expect(safe and status == "consent-mismatch" and not(read) and not(cur.n[1].live))
  run hidden_peer_run = two.then(act(mk("link", 1, 3, 4, 1, 1, 0, 0)))
    .expect(safe and status == "not-found" and not(cur.edge[0]) and cur.ver == 4)
    .then(act(mk("link", 1, 4, 4, 1, 1, 0, 0)))
    .expect(safe and status == "not-found" and cur.ver == 4)
  run hidden_target_run = two.then(act(mk("edit", 3, 0, 4, 1, 0, 0, 0)))
    .expect(safe and status == "not-found" and not(read) and cur.n[2] == seeded)
    .then(act(mk("delete", 4, 0, 4, 1, 0, 0, 0)))
    .expect(safe and status == "not-found" and cur.n[3] == seeded)
    .then(act(mk("create", 3, 0, 4, 0, 0, 0, 0)))
    .expect(safe and status == "id-unavailable" and not(read))
  run link_run = two.then(act(mk("link", 1, 2, 4, 1, 1, 0, 0)))
    .expect(safe and status == "ok" and cur.edge[0] and cur.n[0].rev == 2 and cur.ver == 5)
    .then(act(mk("link", 1, 2, 5, 2, 1, 0, 0)))
    .expect(safe and status == "ok" and cur.ver == 5 and cur.n[0].rev == 2)
    .then(act(mk("link", 2, 1, 5, 1, 1, 0, 0)))
    .expect(safe and status == "stale-revision" and cur.ver == 5)
  run failed_input_run = first.then(act(mk("edit", 1, 0, 3, 1, 0, 0, 1)))
    .expect(safe and status == "input-not-text" and read and cur.n[0].rev == 1 and cur.ver == 3)
    .then(act(mk("edit", 1, 0, 3, 1, 0, 0, 0)))
    .expect(safe and status == "ok" and cur.n[0].rev == 2 and cur.ver == 4)
  run delete_run = two.then(act(mk("link", 1, 2, 4, 1, 1, 0, 0)))
    .then(act(mk("delete", 2, 0, 5, 1, 0, 0, 0)))
    .expect(safe and status == "ok" and cur.n[1].tomb and not(cur.n[1].live) and cur.edge == List(false, false) and cur.ver == 6)
    .then(act(mk("create", 2, 0, 6, 0, 0, 0, 0)))
    .expect(safe and status == "id-unavailable" and not(read))
    .then(act(mk("delete", 2, 0, 6, 2, 0, 0, 0)))
    .expect(safe and status == "not-found")
    .then(act(mk("reopen", 0, 0, 0, 0, 0, 0, 0)))
    .expect(safe and cur.ver == 6 and cur.n[0].live)
  run stale_revision_run = two.then(act(mk("edit", 1, 0, 4, 5, 0, 0, 0)))
    .expect(safe and status == "stale-revision" and not(read) and cur.n[0].rev == 1)
    .then(act(mk("delete", 1, 0, 4, 5, 0, 0, 0)))
    .expect(safe and status == "stale-revision" and cur.n[0].live)
}
