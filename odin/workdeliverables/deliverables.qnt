// Independent finite model of the local work deliverables for one task. It
// never reads the implementation. The replay in tests/workdeliverables/model
// drives real signed boards and the real store with the recorded inputs and
// compares status, board phase and attempt, the next sequence and the ordered
// visible rows after every step including init.
//
// Phase numbers are 0 unmanaged, 1 active, 2 pending review and 3 accepted.
// The head counts committed board events. A row keeps the attempt and head of
// the parent it was recorded under. Metadata variants are 1 to 3 and 0 is an
// invalid typed value. Input flags break one fence after the inputs are read.
module deliverables {
  type Board = { phase:int, att:int, head:int }
  type Row = { seq:int, att:int, head:int, meta:int }
  type State = { b:Board, rows:List[Row], seq:int }
  // sstale 1 breaks the attempt and 2 breaks the head. spay 1 stages other
  // bytes of the same size. sver 1 sends a stale board version. which names
  // the nth stored row for verify and zero names an unknown ID. cut is the
  // fault point of the commit path, 1 to 4.
  type Input = { op:str, meta:int, sstale:int, spay:int, sver:int, which:int, cut:int }

  pure val blank: State = { b:{ phase:0, att:0, head:0 }, rows:List(), seq:0 }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str): Input = { op:op, meta:1, sstale:0, spay:0, sver:0, which:0, cut:0 }

  // ---- decisions -----------------------------------------------------------

  // An unmanaged board is a foreign store for the decision. Anything short of
  // an accepted delivery is denied. Stale fences come after that.
  pure def gate(s: State, a: Input): str =
    if (s.b.phase == 0) "Foreign"
    else if (s.b.phase != 3) "Denied"
    else if (a.sstale != 0) "Stale"
    else "Ok"

  pure def recordWhy(s: State, a: Input): str =
    if (a.meta == 0) "Invalid"
    else if (gate(s, a) != "Ok") gate(s, a)
    else if (a.spay == 1) "Invalid"
    else if (a.sver == 1) "Stale"
    else "Ok"

  pure def sameRow(r: Row, b: Board, m: int): bool =
    r.att == b.att and r.head == b.head and r.meta == m

  pure def hasRow(s: State, m: int): bool =
    s.rows.select(r => sameRow(r, s.b, m)).length() > 0

  pure def visOf(s: State): List[int] =
    if (s.b.phase == 3)
      s.rows.select(r => r.att == s.b.att and r.head == s.b.head).foldl(List(), (acc, r) => acc.append(r.seq))
    else List()

  pure def verifyWhy(s: State, a: Input): str =
    if (gate(s, a) != "Ok") gate(s, a)
    else if (a.which < 1 or a.which > s.rows.length()) "Absent"
    else if (s.rows[a.which - 1].att != s.b.att or s.rows[a.which - 1].head != s.b.head) "Absent"
    else "Ok"

  type Out = { s:State, st:str }

  pure def insertRow(s: State, a: Input): State =
    { ...s, rows:s.rows.append({ seq:s.seq + 1, att:s.b.att, head:s.b.head, meta:a.meta }), seq:s.seq + 1 }

  pure def recordOut(s: State, a: Input): Out = {
    val why = recordWhy(s, a)
    if (why != "Ok") { s:s, st:why }
    else if (hasRow(s, a.meta)) { s:s, st:"Ok" }
    else if (a.cut == 1 or a.cut == 2) { s:s, st:"IO" }
    else if (a.cut == 3) { s:insertRow(s, a), st:"Indeterminate" }
    else if (a.cut == 4) { s:s, st:"Indeterminate" }
    else { s:insertRow(s, a), st:"Ok" }
  }

  pure def board(s: State, a: Input): Out = {
    val b = s.b
    if (a.op == "assign" and b.phase == 0) { s:{ ...s, b:{ phase:1, att:1, head:1 } }, st:"Ok" }
    else if (a.op == "deliver" and b.phase == 1) { s:{ ...s, b:{ ...b, phase:2, head:b.head + 1 } }, st:"Ok" }
    else if (a.op == "accept" and b.phase == 2) { s:{ ...s, b:{ ...b, phase:3, head:b.head + 1 } }, st:"Ok" }
    else if (a.op == "reopen" and b.phase == 3) { s:{ ...s, b:{ phase:1, att:b.att + 1, head:b.head + 1 } }, st:"Ok" }
    else { s:s, st:"Illegal" }
  }

  pure def advance(s: State, a: Input): Out =
    if (a.op == "record") recordOut(s, a)
    else if (a.op == "list") { s:s, st:gate(s, a) }
    else if (a.op == "verify") { s:s, st:verifyWhy(s, a) }
    else if (a.op == "restart") { s:s, st:"Ok" }
    else board(s, a)

  action init = all {
    cur' = blank, prev' = blank, inp' = mk("init"), status' = "Ok"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  // ---- random walk ---------------------------------------------------------

  pure val ops = List("record", "list", "verify", "restart")

  action step = {
    nondet k = 0.to(11).oneOf()
    nondet m = 0.to(3).oneOf()
    nondet noise = 0.to(15).oneOf()
    nondet w = 0.to(4).oneOf()
    val b = cur.b
    val op = if (k < 3) (if (b.phase == 0) "assign" else if (b.phase == 1) "deliver" else if (b.phase == 2) "accept" else "reopen")
      else ops[k % 4]
    val base = { ...mk(op), meta:m, which:w }
    val flagged = if (noise == 0) { ...base, sstale:1 }
      else if (noise == 1) { ...base, sstale:2 }
      else if (noise == 2) { ...base, spay:1 }
      else if (noise == 3) { ...base, sver:1 }
      else if (noise == 4) { ...base, cut:1 }
      else if (noise == 5) { ...base, cut:2 }
      else if (noise == 6) { ...base, cut:3 }
      else if (noise == 7) { ...base, cut:4 }
      else base
    act(flagged)
  }

  // ---- invariants ----------------------------------------------------------

  pure def prefixOk(a: List[Row], b: List[Row]): bool =
    b.length() >= a.length() and a.indices().forall(i => b[i] == a[i])

  pure def rowsOk(s: State): bool = and {
    s.seq == s.rows.length(),
    s.rows.indices().forall(i => s.rows[i].seq == i + 1),
    s.rows.indices().forall(i => s.rows[i].att >= 1 and s.rows[i].att <= s.b.att),
    s.rows.indices().forall(i => s.rows[i].head >= 1 and s.rows[i].head <= s.b.head)
  }

  // A record only ever lands under an accepted parent, with the exact fences.
  val recordOk: bool = (inp.op == "record" and (status == "Ok" or status == "Indeterminate") and cur.rows.length() > prev.rows.length()) implies and {
    prev.b.phase == 3, inp.sstale == 0, inp.spay == 0, inp.sver == 0, inp.meta != 0,
    cur.rows[cur.rows.length() - 1].att == prev.b.att, cur.rows[cur.rows.length() - 1].head == prev.b.head
  }

  val stepOk: bool = and {
    // A refusal, a read and a restart change nothing. The board ops are the
    // only way the board moves and rows are only ever appended.
    prefixOk(prev.rows, cur.rows),
    (inp.op != "record") implies (cur.rows == prev.rows and cur.seq == prev.seq),
    (inp.op == "record" and status != "Ok" and status != "Indeterminate") implies cur == prev,
    (inp.op == "record" and status == "Ok") implies cur.rows.length() <= prev.rows.length() + 1,
    (inp.op == "record" and cur.rows.length() > prev.rows.length()) implies cur.seq == prev.seq + 1,
    (inp.op == "list" or inp.op == "verify" or inp.op == "restart") implies cur == prev,
    // Only an accepted parent shows rows, and only its own.
    (cur.b.phase != 3) implies (visOf(cur) == List()),
    visOf(cur).indices().forall(i => cur.rows.indices().exists(j =>
      cur.rows[j].seq == visOf(cur)[i] and cur.rows[j].att == cur.b.att and cur.rows[j].head == cur.b.head)),
    visOf(cur).indices().forall(i => i == 0 or visOf(cur)[i] > visOf(cur)[i - 1]),
    // A moved parent retires old rows without removing them.
    (inp.op == "reopen" and status == "Ok") implies and { visOf(cur) == List(), cur.rows == prev.rows },
    recordOk
  }

  val safe = and { rowsOk(cur), stepOk }

  // ---- named witnesses -----------------------------------------------------

  action assigned = init.then(act(mk("assign")))
  action delivered = assigned.then(act(mk("deliver")))
  action accepted = delivered.then(act(mk("accept")))

  run pending_run = init
    .then(act(mk("record"))).expect(safe and status == "Foreign" and cur == blank)
    .then(act(mk("assign")))
    .then(act(mk("record"))).expect(safe and status == "Denied" and cur.rows == List())
    .then(act(mk("deliver")))
    .then(act(mk("record"))).expect(safe and status == "Denied" and cur.b.phase == 2 and cur.rows == List())
    .then(act(mk("list"))).expect(safe and status == "Denied")
    .then(act(mk("accept")))
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1)

  run record_run = accepted
    .then(act(mk("list"))).expect(safe and status == "Ok" and visOf(cur) == List())
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1 and visOf(cur) == List(1))
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1 and cur == prev)
    .then(act({ ...mk("record"), meta:2 })).expect(safe and status == "Ok" and cur.seq == 2 and visOf(cur) == List(1, 2))
    .then(act({ ...mk("record"), meta:3 })).expect(safe and status == "Ok" and visOf(cur) == List(1, 2, 3))
    .then(act(mk("restart"))).expect(safe and status == "Ok" and cur == prev)
    .then(act(mk("list"))).expect(safe and status == "Ok" and visOf(cur) == List(1, 2, 3))
    .then(act({ ...mk("verify"), which:2 })).expect(safe and status == "Ok")

  run refusal_run = accepted
    .then(act({ ...mk("record"), meta:0 })).expect(safe and status == "Invalid" and cur.rows == List())
    .then(act({ ...mk("record"), sstale:1 })).expect(safe and status == "Stale" and cur.rows == List())
    .then(act({ ...mk("record"), sstale:2 })).expect(safe and status == "Stale" and cur.rows == List())
    .then(act({ ...mk("record"), spay:1 })).expect(safe and status == "Invalid" and cur.rows == List())
    .then(act({ ...mk("record"), sver:1 })).expect(safe and status == "Stale" and cur.rows == List())
    .then(act({ ...mk("list"), sstale:1 })).expect(safe and status == "Stale")
    .then(act({ ...mk("list"), sstale:2 })).expect(safe and status == "Stale")
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1)

  run retire_run = accepted
    .then(act(mk("record"))).expect(safe and status == "Ok" and visOf(cur) == List(1))
    .then(act(mk("reopen"))).expect(safe and status == "Ok" and cur.rows.length() == 1 and cur.b.att == 2)
    .then(act(mk("list"))).expect(safe and status == "Denied")
    .then(act(mk("record"))).expect(safe and status == "Denied" and cur.seq == 1)
    .then(act({ ...mk("verify"), which:1 })).expect(safe and status == "Denied")
    .then(act(mk("deliver")))
    .then(act(mk("accept")))
    .then(act(mk("list"))).expect(safe and status == "Ok" and visOf(cur) == List())
    .then(act({ ...mk("verify"), which:1 })).expect(safe and status == "Absent")
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 2 and visOf(cur) == List(2))
    .then(act({ ...mk("verify"), which:2 })).expect(safe and status == "Ok")

  run verify_run = accepted
    .then(act(mk("record")))
    .then(act({ ...mk("verify"), which:0 })).expect(safe and status == "Absent")
    .then(act({ ...mk("verify"), which:9 })).expect(safe and status == "Absent")
    .then(act({ ...mk("verify"), which:1, sstale:1 })).expect(safe and status == "Stale")
    .then(act({ ...mk("verify"), which:1 })).expect(safe and status == "Ok")

  run uncertain_lost_run = accepted
    .then(act({ ...mk("record"), cut:3 })).expect(safe and status == "Indeterminate" and cur.seq == 1 and visOf(cur) == List(1))
    .then(act(mk("restart")))
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1 and cur == prev)
    .then(act({ ...mk("record"), meta:2 })).expect(safe and status == "Ok" and cur.seq == 2)

  run uncertain_rollback_run = accepted
    .then(act({ ...mk("record"), cut:4 })).expect(safe and status == "Indeterminate" and cur.seq == 0 and visOf(cur) == List())
    .then(act(mk("restart")))
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1 and visOf(cur) == List(1))

  run cut_run = accepted
    .then(act({ ...mk("record"), cut:1 })).expect(safe and status == "IO" and cur.seq == 0)
    .then(act({ ...mk("record"), cut:2 })).expect(safe and status == "IO" and cur.seq == 0)
    .then(act(mk("record"))).expect(safe and status == "Ok" and cur.seq == 1)
    .then(act({ ...mk("record"), cut:3 })).expect(safe and status == "Ok" and cur.seq == 1 and cur == prev)

  run phase_run = init
    .then(act(mk("list"))).expect(safe and status == "Foreign")
    .then(act({ ...mk("verify"), which:1 })).expect(safe and status == "Foreign")
    .then(act(mk("assign"))).then(act(mk("list"))).expect(safe and status == "Denied")
}
