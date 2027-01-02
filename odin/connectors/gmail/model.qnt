// Independent finite model of one durable Gmail page collection. It never
// reads the implementation. odin/connectors/gmail/replay turns each recorded
// input into a real page admission and commit through the public production
// decisions and a real private store, then compares every field below.
//
// Messages are the integers 1 to 4 and cursors are the integers 1 to 4. Cursor
// 0 is the initial head and, as a next cursor, the explicit end. The model
// keeps initial and complete apart with the done flag. calls counts admitted
// page reads. It belongs to one process and is not durable.
//
// auth 0 granted, 1 denied before the read, 2 expired before the read and
// 3 expired between the read and the commit. cancel 0 none, 1 observed before
// the read and 2 observed after the read before the commit.
module gmail {
  type State = { rows:List[int], gen:int, head:int, done:bool, hist:List[int], calls:int }
  type Input = { op:str, auth:int, cancel:int, pgen:int, pcur:int, ids:List[int], next:int }
  type Out = { s:State, st:str }

  pure val blank: State = { rows:List(), gen:0, head:0, done:false, hist:List(), calls:0 }
  pure val noInput: Input = { op:"init", auth:0, cancel:0, pgen:0, pcur:0, ids:List(), next:0 }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, auth: int, cancel: int, pgen: int, pcur: int, ids: List[int], nx: int): Input =
    { op:op, auth:auth, cancel:cancel, pgen:pgen, pcur:pcur, ids:ids, next:nx }

  pure def has(l: List[int], x: int): bool = l.select(y => y == x).length() > 0
  pure def insert(l: List[int], x: int): List[int] =
    if (has(l, x)) l else l.select(y => y < x).append(x).concat(l.select(y => y > x))
  pure def core(s: State): State = { ...s, calls:0 }
  pure def refuse(s: State, why: str): Out = { s:s, st:why }

  pure def decide(s: State, a: Input): Out =
    if (a.op == "restart") { s:s, st:"Ok" }
    else if (a.auth == 1 or a.auth == 2) refuse(s, "Denied")
    else if (a.cancel == 1) refuse(s, "Cancelled")
    else if (s.done) refuse(s, "Complete")
    else {
      val read = { ...s, calls:s.calls + 1 }
      if (a.auth == 3) refuse(read, "Denied")
      else if (a.cancel == 2) refuse(read, "Cancelled")
      else if (a.pgen != s.gen or a.pcur != s.head) refuse(read, "Stale")
      else if (a.next != 0 and (a.next == a.pcur or has(s.hist, a.next))) refuse(read, "Cycle")
      else {
        s:{ rows:a.ids.foldl(s.rows, (acc, i) => insert(acc, i)), gen:s.gen + 1, head:a.next, done:a.next == 0,
            hist:if (a.pcur != 0) insert(s.hist, a.pcur) else s.hist, calls:read.calls },
        st:"Ok"
      }
    }

  action init = all {
    cur' = blank, prev' = blank, inp' = noInput, status' = "Ok"
  }
  action act(a: Input): bool = {
    val d = decide(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(9).oneOf()
    nondet a = 0.to(9).oneOf()
    nondet c = 0.to(9).oneOf()
    nondet n = 0.to(4).oneOf()
    nondet x = 1.to(4).oneOf()
    nondet y = 1.to(4).oneOf()
    nondet z = 0.to(9).oneOf()
    nondet nx = 0.to(4).oneOf()
    val op = if (k == 0) "restart" else "page"
    val auth = if (a == 0) 1 else if (a == 1) 2 else if (a == 2) 3 else 0
    val cancel = if (c == 0) 1 else if (c == 1) 2 else 0
    val pgen = if (z == 0) cur.gen + 1 else if (z == 1 and cur.gen > 0) cur.gen - 1 else cur.gen
    val pcur = if (z == 2) (cur.head % 4) + 1 else cur.head
    val ids = if (n == 0) List(x) else if (n == 1) List(x, y) else if (n == 2) List(x, x, y) else List()
    act(mk(op, auth, cancel, pgen, pcur, ids, nx))
  }

  pure def sorted(l: List[int]): bool =
    l.length() < 2 or range(0, l.length() - 1).foldl(true, (b, i) => b and l[i] < l[i + 1])

  val safe = and {
    // Rows and the consumed cursors are unique and bytewise ordered.
    sorted(cur.rows),
    sorted(cur.hist),
    // One consumed cursor per committed page after the first.
    cur.hist.length() == (if (cur.gen > 0) cur.gen - 1 else 0),
    not(has(cur.hist, 0)),
    not(has(cur.hist, cur.head)) or cur.head == 0,
    // Complete means at least one page ended the scan and the head is the end.
    cur.done implies (cur.gen > 0 and cur.head == 0),
    // Rows only grow and the generation moves by one on success only.
    prev.rows.select(r => not(has(cur.rows, r))).length() == 0,
    status == "Ok" implies (inp.op == "restart" or inp.op == "init" or cur.gen == prev.gen + 1),
    status != "Ok" implies core(cur) == core(prev),
    status == "Ok" implies (inp.op == "restart" implies cur == prev),
    // A refusal before the read dispatches nothing. A later one dispatches one.
    cur.calls >= prev.calls and cur.calls <= prev.calls + 1,
    (status == "Denied" and inp.auth != 3) implies cur.calls == prev.calls,
    (status == "Cancelled" and inp.cancel == 1) implies cur.calls == prev.calls,
    status == "Complete" implies cur.calls == prev.calls,
    // Authority, cancellation, a stale head and a cycle never reach the rows.
    (inp.op == "page" and (inp.auth == 1 or inp.auth == 2)) implies status == "Denied",
    status == "Ok" implies (inp.op == "restart" or inp.op == "init" or (inp.auth == 0 and inp.cancel == 0 and not(prev.done)
      and inp.pgen == prev.gen and inp.pcur == prev.head))
  }

  action first = init.then(act(mk("page", 0, 0, 0, 0, List(1, 2), 1)))
  action second = first.then(act(mk("page", 0, 0, 1, 1, List(2, 3), 0)))

  run denial_run = init.then(act(mk("page", 1, 0, 0, 0, List(1), 1)))
    .expect(safe and status == "Denied" and cur.calls == 0 and cur.rows == List() and cur.gen == 0)
    .then(act(mk("page", 2, 0, 0, 0, List(1), 1)))
    .expect(safe and status == "Denied" and cur.calls == 0 and cur.gen == 0)
    .then(act(mk("page", 0, 0, 0, 0, List(1), 1)))
    .expect(safe and status == "Ok" and cur.gen == 1 and cur.rows == List(1))
  run expiry_run = first.then(act(mk("page", 3, 0, 1, 1, List(3), 2)))
    .expect(safe and status == "Denied" and cur.calls == 2 and cur.rows == List(1, 2) and cur.head == 1 and cur.gen == 1)
    .then(act(mk("page", 2, 0, 1, 1, List(3), 2)))
    .expect(safe and status == "Denied" and cur.calls == 2 and cur.gen == 1)
    .then(act(mk("page", 0, 0, 1, 1, List(3), 2)))
    .expect(safe and status == "Ok" and cur.rows == List(1, 2, 3) and cur.head == 2)
  run duplicate_run = first.then(act(mk("page", 0, 0, 1, 1, List(2, 3, 3), 2)))
    .expect(safe and status == "Ok" and cur.rows == List(1, 2, 3) and cur.gen == 2)
    .then(act(mk("page", 0, 0, 2, 2, List(1, 2, 3), 0)))
    .expect(safe and status == "Ok" and cur.rows == List(1, 2, 3) and cur.gen == 3 and cur.done)
  run cycle_run = first.then(act(mk("page", 0, 0, 1, 1, List(3), 2)))
    .then(act(mk("page", 0, 0, 2, 2, List(4), 1)))
    .expect(safe and status == "Cycle" and cur.rows == List(1, 2, 3) and cur.head == 2 and cur.gen == 2)
    .then(act(mk("page", 0, 0, 2, 2, List(4), 2)))
    .expect(safe and status == "Cycle" and cur.head == 2 and cur.gen == 2)
    .then(act(mk("page", 0, 0, 2, 2, List(4), 3)))
    .expect(safe and status == "Ok" and cur.head == 3 and cur.rows == List(1, 2, 3, 4))
  run cancel_run = first.then(act(mk("page", 0, 1, 1, 1, List(3), 2)))
    .expect(safe and status == "Cancelled" and cur.calls == 1 and cur.head == 1 and cur.gen == 1)
    .then(act(mk("page", 0, 2, 1, 1, List(3), 2)))
    .expect(safe and status == "Cancelled" and cur.calls == 2 and cur.head == 1 and cur.rows == List(1, 2))
    .then(act(mk("page", 0, 0, 1, 1, List(3), 2)))
    .expect(safe and status == "Ok" and cur.head == 2 and cur.gen == 2)
  run stale_run = first.then(act(mk("page", 0, 0, 0, 1, List(3), 2)))
    .expect(safe and status == "Stale" and cur.gen == 1 and cur.rows == List(1, 2) and cur.calls == 2)
    .then(act(mk("page", 0, 0, 1, 2, List(3), 3)))
    .expect(safe and status == "Stale" and cur.head == 1)
    .then(act(mk("page", 0, 0, 2, 1, List(3), 3)))
    .expect(safe and status == "Stale" and cur.gen == 1)
  run restart_run = first.then(act(mk("restart", 0, 0, 0, 0, List(), 0)))
    .expect(safe and status == "Ok" and cur == prev)
    .then(act(mk("page", 0, 0, 1, 1, List(3), 0)))
    .expect(safe and status == "Ok" and cur.done and cur.rows == List(1, 2, 3))
  run completion_run = second.expect(safe and cur.done and cur.head == 0 and cur.gen == 2 and cur.rows == List(1, 2, 3))
    .then(act(mk("page", 0, 0, 2, 0, List(4), 0)))
    .expect(safe and status == "Complete" and cur.calls == prev.calls and cur.rows == List(1, 2, 3))
    .then(act(mk("restart", 0, 0, 0, 0, List(), 0)))
    .expect(safe and cur.done)
  run empty_page_run = init.then(act(mk("page", 0, 0, 0, 0, List(), 1)))
    .expect(safe and status == "Ok" and cur.gen == 1 and cur.rows == List() and not(cur.done))
    .then(act(mk("page", 0, 0, 1, 1, List(), 0)))
    .expect(safe and status == "Ok" and cur.done and cur.gen == 2)
}
