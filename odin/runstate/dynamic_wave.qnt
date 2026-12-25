// The life of one fan-out over items produced during the run, with replies in any
// order, crash, cancel and deadline (docs/migration/noko-dynamic-fanout.md
// section 13). The invariants are written over the state. dynamic_replay
// compares every field with production code.
//
// items: the number of items in the literal source, or -1 for a bad source
// n: -1 until the source result is committed
// live: ticket -> phase (1 reserved, 2 dispatched), attempt and serial. The
//       tickets are the items 0..n-1, -1 the source and -2 the join.
// cause: the production numbers, 0 none, 1 succeeded, 2 failed, 3 step limit,
//        4 timeout, 5 cancelled, 7 ambiguous
// first: the items in the order of their first issue
// stopped: the highest attempt when the run became terminal
// The workers repeat (a data step). The source is a literal and the join a pass
// step: a crash while one of them is dispatched ends the run as ambiguous.
module dynamic_wave {
  type Ticket = { phase:int, attempt:int, serial:int }
  type State = {
    items:int, conc:int, limit:int, n:int, used:int, next:int, done:Set[int], live:int -> Ticket,
    high:int, rev:int, cause:int, joinReady:bool, joins:int, first:List[int], owner:int, stopped:int
  }
  type Input = { op:str, item:int, cancel:bool, items:int, conc:int, limit:int }
  pure val SRC = -1
  pure val JOIN = -2
  pure val tickets = Set(-2, -1, 0, 1, 2, 3)

  var cur: State
  var status: str
  var inp: Input

  pure def input(op:str, item:int): Input = {op:op, item:item, cancel:false, items:0, conc:0, limit:0}

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }
  action note(st:str, op:str): bool = emit(cur, st, input(op, 0))
  // A committed record is one revision.
  pure def commit(s:State): State = { ...s, rev:s.rev+1 }
  // A terminal record closes every ticket.
  pure def stop(s:State, cause:int): State =
    commit({ ...s, cause:cause, live:Map(), joinReady:false, stopped:s.high })
  pure def without(m:int -> Ticket, k:int): int -> Ticket = m.keys().exclude(Set(k)).mapBy(i => m.get(i))
  pure def issue(s:State, k:int): State = commit({ ...s, used:s.used+1, high:s.high+1,
    live:s.live.put(k, {phase:1, attempt:s.high+1, serial:s.used+1}) })

  // The literal source is reserved and dispatched: three revisions.
  action init_with(items:int, conc:int, limit:int): bool = all {
    cur' = { items:items, conc:conc, limit:limit, n:-1, used:1, next:0, done:Set(),
      live:Map(-1 -> {phase:2, attempt:1, serial:1}), high:1, rev:3, cause:0, joinReady:false, joins:0,
      first:List(), owner:1, stopped:0 },
    status' = "Created",
    inp' = {op:"init", item:0, cancel:false, items:items, conc:conc, limit:limit}
  }
  action init = {
    nondet items = oneOf((-1).to(4))
    nondet conc = oneOf(1.to(2))
    nondet limit = oneOf(2.to(7))
    init_with(items, conc, limit)
  }

  action dispatch(k:int): bool = all {
    cur.owner == 1, cur.cause == 0, cur.live.keys().contains(k), cur.live.get(k).phase == 1,
    emit(commit({ ...cur, live:cur.live.set(k, {...cur.live.get(k), phase:2}) }), "Prepared", input("dispatch", k))
  }
  action source = all {
    cur.owner == 1, cur.cause == 0, cur.live.keys().contains(SRC), cur.live.get(SRC).phase == 2,
    emit(if (cur.items < 0) stop(cur, 2)
      else commit({ ...cur, n:cur.items, live:without(cur.live, SRC),
        joinReady:cur.items == 0, joins:if (cur.items == 0) 1 else 0 }), "Prepared", input("source", SRC))
  }
  action reserve = all {
    cur.owner == 1, cur.cause == 0,
    if (cur.n > 0 and cur.done.size() < cur.n) {
      // The wave: a free slot takes the next item.
      if (cur.next >= cur.n or cur.live.keys().size() >= cur.conc) note("Idle", "reserve")
      // Every item and the join must fit before the first worker.
      else if (cur.limit - cur.used < cur.n - cur.next + 1) emit(stop(cur, 3), "Prepared", input("reserve", 0))
      else emit({ ...issue(cur, cur.next), next:cur.next+1, first:cur.first.append(cur.next) },
        "Prepared", input("reserve", 0))
    } else if (cur.joinReady) {
      if (cur.limit - cur.used < 1) emit(stop(cur, 3), "Prepared", input("reserve", 0))
      else emit({ ...issue(cur, JOIN), joinReady:false }, "Prepared", input("reserve", 0))
    } else note("Idle", "reserve")
  }
  action complete(k:int): bool = all {
    k >= 0, cur.owner == 1, cur.cause == 0, cur.live.keys().contains(k), cur.live.get(k).phase == 2,
    val closed = cur.done.union(Set(k))
    val last = closed.size() == cur.n
    emit(commit({ ...cur, done:closed, live:without(cur.live, k), joinReady:last,
      joins:cur.joins + (if (last) 1 else 0) }), "Prepared", input("complete", k))
  }
  action broken(k:int): bool = all {
    k != SRC, cur.owner == 1, cur.cause == 0, cur.live.keys().contains(k), cur.live.get(k).phase == 2,
    emit(stop(cur, 2), "Prepared", input("fail", k))
  }
  action finish = all {
    cur.owner == 1, cur.cause == 0, cur.live.keys().contains(JOIN), cur.live.get(JOIN).phase == 2,
    emit(stop(cur, 1), "Prepared", input("finish", JOIN))
  }
  action cancel =
    if (cur.owner != 1) note("Down", "cancel")
    else if (cur.cause != 0) note("Frozen", "cancel")
    else emit(stop(cur, 5), "Prepared", input("cancel", 0))
  action deadline =
    if (cur.owner != 1) note("Down", "deadline")
    else if (cur.cause != 0) note("Frozen", "deadline")
    else emit(stop(cur, 4), "Prepared", input("deadline", 0))
  action crash = all {
    cur.owner == 1,
    emit({ ...cur, owner:0 }, "Env", input("crash", 0))
  }
  action recover_with(sampled:bool): bool = all {
    cur.owner == 0, cur.high < 9,
    val up = { ...cur, owner:1 }
    val msg = {op:"recover", item:0, cancel:sampled, items:0, conc:0, limit:0}
    val ks = cur.live.keys()
    if (cur.cause != 0) emit(up, "Frozen", msg)
    // Stops are decided before anything is repeated.
    else if (sampled) emit(stop(up, 5), "Prepared", msg)
    else if (ks.exists(k => k < 0 and cur.live.get(k).phase == 2)) emit(stop(up, 7), "Prepared", msg)
    else if (ks.size() == 0) emit(up, "Idle", msg)
    // Every live ticket gets a new attempt, in serial order.
    else emit(commit({ ...up, high:cur.high + ks.size(), live:ks.mapBy(k => {
        phase:1, serial:cur.live.get(k).serial,
        attempt:cur.high + ks.filter(j => cur.live.get(j).serial <= cur.live.get(k).serial).size()
      }) }), "Prepared", msg)
  }
  action recover = {
    nondet sampled = oneOf(Set(false,true))
    recover_with(sampled)
  }

  action step = any {
    source, reserve,
    { nondet k = oneOf(tickets) dispatch(k) },
    { nondet k = oneOf(tickets) complete(k) },
    { nondet k = oneOf(tickets) broken(k) },
    finish, cancel, deadline, crash, recover
  }

  val issuedOnce = cur.first.length() == cur.next and cur.first.indices().forall(i => cur.first[i] == i)
  val slots = cur.live.keys().size() <= cur.conc
  // used is next + 1 until the join is issued.
  val budget = (cur.next > 0 and cur.used == cur.next + 1) implies cur.used + (cur.n - cur.next) + 1 <= cur.limit
  val joinAfterAll = cur.joins == 1 implies cur.done == 0.to(cur.n - 1)
  val joinOnce = cur.joins <= 1
  val noWorkerOnBadItems = cur.items < 0 implies (cur.next == 0 and cur.used == 1)
  val stopsAreFinal = cur.cause != 0 implies (cur.live.keys().size() == 0 and cur.high == cur.stopped)
  val safe = issuedOnce and slots and budget and joinAfterAll and joinOnce and noWorkerOnBadItems and stopsAreFinal

  action done = all { cur' = cur, status' = status, inp' = inp }
  action work = reserve.then(dispatch(cur.next - 1))
  action joining = reserve.then(dispatch(JOIN)).then(finish)

  run empty_run = init_with(0, 1, 2).then(source).then(joining)
    .then(all { assert(cur.cause == 1 and cur.used == 2 and cur.next == 0 and safe), done })
  run one_run = init_with(1, 1, 3).then(source).then(work).then(complete(0)).then(joining)
    .then(all { assert(cur.cause == 1 and cur.used == 3 and safe), done })
  run serial_three_run = init_with(3, 1, 5).then(source).then(work).then(complete(0)).then(work).then(complete(1))
    .then(work).then(complete(2)).then(joining)
    .then(all { assert(cur.cause == 1 and cur.used == 5 and safe), done })
  // Item 0 stays live while the other slot takes items 1 and 2.
  run slot_reuse_run = init_with(3, 2, 5).then(source).then(work).then(work).then(complete(1)).then(work)
    .then(all { assert(cur.next == 3 and cur.live.keys() == Set(0, 2) and safe), done })
    .then(complete(2)).then(complete(0)).then(joining)
    .then(all { assert(cur.cause == 1 and safe), done })
  run reverse_reply_run = init_with(2, 2, 4).then(source).then(work).then(work).then(complete(1)).then(complete(0))
    .then(joining).then(all { assert(cur.cause == 1 and safe), done })
  run exact_budget_run = init_with(2, 1, 4).then(source).then(work).then(complete(0)).then(work).then(complete(1))
    .then(joining).then(all { assert(cur.cause == 1 and cur.used == 4 and safe), done })
  run short_budget_run = init_with(2, 1, 3).then(source).then(reserve)
    .then(all { assert(cur.cause == 3 and cur.next == 0 and cur.used == 1 and safe), done })
  run bad_items_run = init_with(-1, 2, 7).then(source)
    .then(all { assert(cur.cause == 2 and cur.n == -1 and safe), done })
  run fail_sibling_live_run = init_with(3, 2, 5).then(source).then(work).then(work).then(broken(1))
    .then(all { assert(cur.cause == 2 and cur.next == 2 and safe), done })
  run crash_reserved_run = init_with(1, 1, 3).then(source).then(reserve).then(crash).then(recover_with(false))
    .then(dispatch(0)).then(complete(0)).then(joining)
    .then(all { assert(cur.cause == 1 and cur.high == 4 and safe), done })
  run crash_two_dispatched_run = init_with(2, 2, 4).then(source).then(work).then(work).then(crash)
    .then(recover_with(false))
    .then(all { assert(cur.live.get(0).attempt == 4 and cur.live.get(1).attempt == 5 and safe), done })
    .then(dispatch(1)).then(complete(1)).then(dispatch(0)).then(complete(0)).then(joining)
    .then(all { assert(cur.cause == 1 and safe), done })
  run cancel_in_wave_run = init_with(3, 2, 5).then(source).then(work).then(cancel)
    .then(all { assert(cur.cause == 5 and safe), done })
  run deadline_in_wave_run = init_with(3, 2, 5).then(source).then(work).then(deadline)
    .then(all { assert(cur.cause == 4 and safe), done })
  run cancel_beats_recover_run = init_with(2, 2, 4).then(source).then(work).then(crash).then(recover_with(true))
    .then(all { assert(cur.cause == 5 and cur.high == 2 and safe), done })
}
