// Finite model of one durable cache. Two scopes hold two keys each. Slot
// order 0 to 3 equals binary (scope, key) order. Every row charges one unit,
// times are whole seconds and ttl is in seconds. A contender may hold the
// store lock. A staged write is invisible until committed and a crash drops
// it. The model never reads the implementation. odin/cachepolicy/replay
// drives the production decisions with each input and compares every
// observable from init onward.
module model {
  type Row = { live:bool, rev:int, fetched:int, seq:int, prot:bool }
  type Staged = { act:bool, slot:int, fetched:int, prot:int }
  type State = { rows:List[Row], ttl:int, cap:int, seq:int, clock:int, nrev:int, locked:bool, staged:Staged }
  type Input = { op:str, slot:int, rev:int, other:int, fetched:int, prot:int, ttl:int, cap:int }
  type Out = { s:State, st:str }

  pure val noRow: Row = { live:false, rev:0, fetched:0, seq:0, prot:false }
  pure val noStaged: Staged = { act:false, slot:0, fetched:0, prot:0 }
  pure val blank: State = { rows:List(noRow, noRow, noRow, noRow), ttl:3, cap:3, seq:0, clock:1, nrev:1,
    locked:false, staged:noStaged }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, slot: int, rev: int, other: int, fetched: int, prot: int, ttl: int, cap: int): Input =
    { op:op, slot:slot, rev:rev, other:other, fetched:fetched, prot:prot, ttl:ttl, cap:cap }
  pure def plain(op: str): Input = mk(op, 0, 0, 0, 0, 0, 0, 0)
  pure def refuse(s: State, why: str): Out = { s:s, st:why }

  pure def isExpired(fetched: int, clock: int, ttl: int): bool = fetched <= clock - ttl

  pure def expire(s: State): State =
    { ...s, rows: List(0, 1, 2, 3).foldl(s.rows, (rs, i) =>
      if (rs[i].live and isExpired(rs[i].fetched, s.clock, s.ttl)) rs.replaceAt(i, noRow) else rs) }

  pure def countLive(s: State): int =
    List(0, 1, 2, 3).foldl(0, (n, i) => if (s.rows[i].live) n + 1 else n)
  pure def countProtected(s: State): int =
    List(0, 1, 2, 3).foldl(0, (n, i) => if (s.rows[i].live and s.rows[i].prot) n + 1 else n)

  // Least (sequence, slot) among unprotected live rows, or -1.
  pure def victim(s: State): int =
    List(0, 1, 2, 3).foldl(-1, (best, i) =>
      if (not(s.rows[i].live) or s.rows[i].prot) best
      else if (best == -1) i
      else if (s.rows[i].seq < s.rows[best].seq) i
      else best)

  pure def evictOne(s: State): State = {
    val v = victim(s)
    if (countLive(s) <= s.cap or v == -1) s else { ...s, rows: s.rows.replaceAt(v, noRow) }
  }
  pure def evict(s: State): State = List(0, 1, 2, 3).foldl(s, (acc, unused) => evictOne(acc))

  // Write one row under a fresh sequence and revision. Protection only grows.
  pure def write(s: State, slot: int, fetched: int, prot: bool): State = {
    val old = s.rows[slot]
    { ...s, seq: s.seq + 1, nrev: s.nrev + 1,
      rows: s.rows.replaceAt(slot, { live:true, rev:s.nrev, fetched:fetched, seq:s.seq + 1,
        prot: prot or (old.live and old.prot) }) }
  }

  pure def doStore(s: State, slot: int, fetched: int, prot: int): Out = {
    val old = s.rows[slot]
    if (fetched < 0 or fetched > s.clock or isExpired(fetched, s.clock, s.ttl)) refuse(s, "Invalid")
    else if (old.live and fetched < old.fetched) refuse(s, "Invalid")
    else {
      val written = write(expire(s), slot, fetched, prot == 1)
      val batch = if (written.rows[slot].prot) 1 else 0
      val done = evict(written)
      if (countProtected(written) - batch + 1 > s.cap) refuse(s, "Capacity")
      else if (countLive(done) > done.cap) refuse(s, "Capacity")
      else { s:done, st:"Stored" }
    }
  }

  pure def doLookup(s: State, slot: int): Out = {
    val old = s.rows[slot]
    if (not(old.live)) { s:expire(s), st:"NotFound" }
    else if (isExpired(old.fetched, s.clock, s.ttl)) { s:expire(s), st:"Expired" }
    else {
      val touched = { ...s, seq: s.seq + 1, rows: s.rows.replaceAt(slot, { ...old, seq: s.seq + 1 }) }
      { s:expire(touched), st:"Hit" }
    }
  }

  pure def doProtect(s: State, a: Input): Out = {
    val live = expire(s)
    val row = live.rows[a.slot]
    if (not(row.live) or row.rev != a.rev) refuse(s, "Conflict")
    else { s:{ ...live, rows: live.rows.replaceAt(a.slot, { ...row, prot: a.prot == 1 }) },
      st: if (a.prot == 1) "Protected" else "Released" }
  }

  // Delete a two row batch. A late conflict publishes nothing.
  pure def doRemove(s: State, a: Input): Out = {
    val live = expire(s)
    val first = live.rows[a.slot]
    val pair = if (a.slot % 2 == 0) a.slot + 1 else a.slot - 1
    if (first.live and first.rev != a.rev) refuse(s, "Conflict")
    else {
      val once = { ...live, rows: live.rows.replaceAt(a.slot, noRow) }
      val second = once.rows[pair]
      if (a.other == 0) { s:once, st: if (first.live) "Deleted" else "Noop" }
      else if (second.live and second.rev != a.other) refuse(s, "Conflict")
      else { s:{ ...once, rows: once.rows.replaceAt(pair, noRow) }, st:"Deleted" }
    }
  }

  pure def doConfigure(s: State, a: Input): Out = {
    val old = expire(s)
    val changed = expire({ ...old, ttl: a.ttl, cap: a.cap })
    val done = evict(changed)
    if (countLive(done) > done.cap) refuse(s, "Capacity") else { s:done, st:"Configured" }
  }

  pure def doPrune(s: State): Out = {
    val done = evict(expire(s))
    if (countLive(done) > done.cap) refuse(s, "Capacity") else { s:done, st:"Pruned" }
  }

  // rev 0 requires live absence.
  pure def doExchange(s: State, a: Input): Out = {
    val row = s.rows[a.slot]
    val live = row.live and not(isExpired(row.fetched, s.clock, s.ttl))
    if (a.fetched < 0 or a.fetched > s.clock or isExpired(a.fetched, s.clock, s.ttl)) refuse(s, "Invalid")
    else if (live != (a.rev != 0) or (live and row.rev != a.rev)) refuse(s, "Conflict")
    else {
      val written = write(expire(s), a.slot, a.fetched, false)
      val kept = if (live and row.prot) 1 else 0
      val done = evict(written)
      if (countProtected(expire(s)) - kept + 1 > s.cap) refuse(s, "Capacity")
      else if (countLive(done) > done.cap) refuse(s, "Capacity")
      else { s:done, st:"Exchanged" }
    }
  }

  // Rows from a historical store may share an access sequence.
  pure def doImport(s: State): Out = {
    val row = { live:true, rev:s.nrev, fetched:s.clock, seq:0, prot:false }
    { s:{ ...s, nrev: s.nrev + 2, rows: s.rows.replaceAt(1, row).replaceAt(2, { ...row, rev: s.nrev + 1 }) },
      st:"Imported" }
  }

  pure def advance(s: State, a: Input): Out =
    if (a.op == "tick") { s:{ ...s, clock: s.clock + 1 }, st:"Tick" }
    else if (a.op == "lock") refuse({ ...s, locked:true }, "Locked")
    else if (a.op == "unlock") refuse({ ...s, locked:false }, "Unlocked")
    else if (a.op == "crash") refuse({ ...s, staged:noStaged }, "Crashed")
    else if (s.locked) refuse(s, "Busy")
    else if (a.op == "stage") refuse({ ...s, staged:{ act:true, slot:a.slot, fetched:a.fetched, prot:a.prot } }, "Staged")
    else if (a.op == "commit") {
      if (not(s.staged.act)) refuse(s, "Noop")
      else {
        val d = doStore(s, s.staged.slot, s.staged.fetched, s.staged.prot)
        { s:{ ...d.s, staged:noStaged }, st:d.st }
      }
    }
    else if (a.op == "store") doStore(s, a.slot, a.fetched, a.prot)
    else if (a.op == "lookup") doLookup(s, a.slot)
    else if (a.op == "protect") doProtect(s, a)
    else if (a.op == "remove") doRemove(s, a)
    else if (a.op == "configure") doConfigure(s, a)
    else if (a.op == "prune") doPrune(s)
    else if (a.op == "exchange") doExchange(s, a)
    else if (a.op == "import") doImport(s)
    else refuse(s, "Unknown")

  action init = all {
    cur' = blank, prev' = blank, inp' = plain("init"), status' = "Init"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(19).oneOf()
    nondet slot = 0.to(3).oneOf()
    nondet age = 0.to(3).oneOf()
    nondet prot = 0.to(1).oneOf()
    nondet stale = 0.to(4).oneOf()
    nondet ttl = 1.to(4).oneOf()
    nondet cap = 1.to(3).oneOf()
    val row = cur.rows[slot]
    val rev = if (stale == 0) row.rev + 1 else row.rev
    val pair = if (slot % 2 == 0) slot + 1 else slot - 1
    val other = if (age == 0) 0 else if (stale == 1) cur.nrev + 1 else cur.rows[pair].rev
    val op = if (k < 5) "store" else if (k < 7) "lookup" else if (k < 8) "protect" else if (k < 9) "remove"
      else if (k < 10) "configure" else if (k < 11) "prune" else if (k < 13) "exchange"
      else if (k < 15) "tick" else if (k < 16) "lock" else if (k < 17) "unlock"
      else if (k < 18) "stage" else if (k < 19) "commit" else "crash"
    act(mk(op, slot, rev, other, cur.clock - age, prot, ttl, cap))
  }

  val safe = and {
    countLive(cur) <= 4,
    cur.seq >= prev.seq,
    cur.nrev >= prev.nrev,
    // Refusals publish nothing durable.
    (status == "Invalid" or status == "Capacity" or status == "Conflict" or status == "Busy") implies and {
      cur.rows == prev.rows, cur.seq == prev.seq, cur.nrev == prev.nrev, cur.ttl == prev.ttl, cur.cap == prev.cap
    },
    status == "Stored" implies countLive(cur) <= cur.cap,
    status == "Staged" implies cur.rows == prev.rows,
    status == "Crashed" implies cur.rows == prev.rows
  }

  action storeAt(slot: int, prot: int): bool = act(mk("store", slot, 0, 0, cur.clock, prot, 0, 0))
  action onRow(op: str, slot: int, rev: int, other: int, prot: int): bool =
    act(mk(op, slot, rev, other, cur.clock, prot, 0, 0))
  action setPolicy(ttl: int, cap: int): bool = act(mk("configure", 0, 0, 0, 0, 0, ttl, cap))

  // Named witnesses.
  run commit_run = init.then(storeAt(0, 0)).then(onRow("lookup", 0, 0, 0, 0))
    .expect(safe and status == "Hit" and cur.rows[0].seq == 2)
  run scope_run = init.then(storeAt(0, 0)).then(onRow("lookup", 2, 0, 0, 0))
    .expect(safe and status == "NotFound" and cur.rows[0].live)
  run stale_run = init.then(storeAt(0, 0)).then(onRow("remove", 0, 9, 0, 0))
    .expect(safe and status == "Conflict" and cur.rows[0].live)
    .then(onRow("protect", 0, 9, 0, 1))
    .expect(safe and status == "Conflict" and not(cur.rows[0].prot))
    .then(onRow("exchange", 0, 9, 0, 0))
    .expect(safe and status == "Conflict")
  run partial_run = init.then(storeAt(0, 0)).then(storeAt(1, 0)).then(onRow("remove", 0, 1, 9, 0))
    .expect(safe and status == "Conflict" and cur.rows[0].live and cur.rows[1].live)
    .then(onRow("remove", 0, 1, 2, 0))
    .expect(safe and status == "Deleted" and not(cur.rows[0].live) and not(cur.rows[1].live))
  run boundary_run = init.then(storeAt(0, 1)).then(act(plain("tick"))).then(act(plain("tick")))
    .then(onRow("lookup", 0, 0, 0, 0))
    .expect(safe and status == "Hit")
    .then(act(plain("tick")))
    .then(onRow("lookup", 0, 0, 0, 0))
    .expect(safe and status == "Expired" and not(cur.rows[0].live))
  run tie_run = init.then(act(plain("import"))).then(setPolicy(3, 1))
    .expect(safe and status == "Configured" and not(cur.rows[1].live) and cur.rows[2].live)
  run protected_run = init.then(storeAt(0, 1)).then(storeAt(1, 0)).then(setPolicy(3, 1))
    .expect(safe and status == "Configured" and cur.rows[0].live and not(cur.rows[1].live))
    .then(storeAt(2, 0))
    .expect(safe and status == "Capacity" and cur.rows[0].live)
  run lru_run = init.then(storeAt(0, 0)).then(storeAt(1, 0)).then(storeAt(2, 0))
    .then(onRow("lookup", 0, 0, 0, 0)).then(storeAt(3, 0))
    .expect(safe and status == "Stored" and cur.rows[0].live and not(cur.rows[1].live))
  run crash_run = init.then(onRow("stage", 0, 0, 0, 0))
    .expect(safe and status == "Staged" and not(cur.rows[0].live))
    .then(act(plain("crash")))
    .then(act(plain("commit")))
    .expect(safe and status == "Noop" and not(cur.rows[0].live))
    .then(onRow("stage", 0, 0, 0, 0)).then(act(plain("commit")))
    .expect(safe and status == "Stored" and cur.rows[0].live)
  run busy_run = init.then(act(plain("lock"))).then(storeAt(0, 0))
    .expect(safe and status == "Busy" and not(cur.rows[0].live))
    .then(act(plain("unlock"))).then(storeAt(0, 0))
    .expect(safe and status == "Stored")
  run exchange_run = init.then(onRow("exchange", 0, 0, 0, 0))
    .expect(safe and status == "Exchanged" and cur.rows[0].rev == 1)
    .then(onRow("exchange", 0, 1, 0, 0))
    .expect(safe and status == "Exchanged" and cur.rows[0].rev == 2)
    .then(onRow("exchange", 0, 1, 0, 0))
    .expect(safe and status == "Conflict")
}
