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
    high:int, rev:int, cause:int, joinReady:bool, joins:int, first:List[int], owner:int, stopped:int,
    dep:int, retry:bool, graph:int, retried:Set[int], failed:Set[int], skipped:Set[int], cancelled:Set[int],
    failureTickets:Set[int], uncertain:Set[int], launches:List[int], deliveries:List[int]
  }
  type Input = { op:str, item:int, cancel:bool, items:int, conc:int, limit:int, dep:int, retry:bool, graph:int }
  pure val SRC = -1
  pure val JOIN = -2
  pure val tickets = Set(-2, -1, 0, 1, 2, 3)
  pure val nodes = Set(0, 1, 2, 3)
  // Input order is d,b,c,a. Edges are a→b→d, with c independent.
  pure def parents(s:State, i:int): Set[int] =
    if (s.dep == 4) Set()
    else if (s.graph == 1) Map(0 -> Set(1,2), 1 -> Set(3), 2 -> Set(3), 3 -> Set()).get(i)
    else Map(0 -> Set(1), 1 -> Set(3), 2 -> Set(), 3 -> Set()).get(i)
  pure def losses(s:State): Set[int] = s.failed.union(s.skipped)
  pure def branches(s:State): Set[int] = if (s.dep == 4) Set(0,1) else nodes
  pure def pending(s:State): Set[int] = branches(s).exclude(s.done).exclude(losses(s))
    .exclude(s.cancelled).exclude(s.live.keys())
  pure def reachesLoss(s:State, k:int, lost:Set[int]): bool =
    parents(s, k).exists(p => lost.contains(p) or parents(s, p).exists(g => lost.contains(g)))

  var cur: State
  var status: str
  var inp: Input

  pure def input(op:str, k:int): Input = {op:op, item:k, cancel:false, items:0, conc:0, limit:0, dep:0, retry:false, graph:0}

  action emit(s:State, st:str, i:Input): bool = all { cur' = s, status' = st, inp' = i }
  action note(st:str, op:str): bool = emit(cur, st, input(op, 0))
  // A committed record is one revision.
  pure def commit(s:State): State = { ...s, rev:s.rev+1 }
  // A terminal record closes every ticket.
  pure def stop(s:State, cause:int): State =
    commit({ ...s, cause:cause, live:Map(), joinReady:false, stopped:s.high,
      cancelled:if (s.dep > 0 and s.n > 0) s.cancelled.union(pending(s)).union(s.live.keys().intersect(nodes)) else s.cancelled,
      uncertain:if (s.dep > 0) s.live.keys().filter(k => s.live.get(k).phase == 2).map(k => s.live.get(k).serial) else Set()
    })
  pure def without(m:int -> Ticket, k:int): int -> Ticket = m.keys().exclude(Set(k)).mapBy(i => m.get(i))
  pure def issue(s:State, k:int): State = commit({ ...s, used:s.used+1, high:s.high+1,
    live:s.live.put(k, {phase:1, attempt:s.high+1, serial:s.used+1}) })

  // The literal source is reserved and dispatched: three revisions.
  action init_mode(items:int, conc:int, limit:int, dep:int, retry:bool, graph:int): bool = all {
    cur' = { items:items, conc:conc, limit:limit, n:-1, used:1, next:0, done:Set(),
      live:Map(-1 -> {phase:2, attempt:1, serial:1}), high:1, rev:3, cause:0, joinReady:false, joins:0,
      first:List(), owner:1, stopped:0, dep:dep, retry:retry, graph:graph, retried:Set(),
      failed:Set(), skipped:Set(), cancelled:Set(), failureTickets:Set(), uncertain:Set(), launches:List(), deliveries:List() },
    status' = "Created",
    inp' = {op:"init", item:0, cancel:false, items:items, conc:conc, limit:limit, dep:dep, retry:retry, graph:graph}
  }
  action init_with(items:int, conc:int, limit:int): bool = init_mode(items, conc, limit, 0, false, 0)
  // In mixed mode the seed has closed and the real Batch is dispatched.
  action mixed_init(limit:int): bool = all {
    cur' = { items:2, conc:2, limit:limit, n:-1, used:2, next:0, done:Set(),
      live:Map(-1 -> {phase:2, attempt:2, serial:2}), high:2, rev:6, cause:0,
      joinReady:false, joins:0, first:List(), owner:1, stopped:0, dep:4, retry:true, graph:0,
      retried:Set(), failed:Set(), skipped:Set(), cancelled:Set(), failureTickets:Set(), uncertain:Set(), launches:List(), deliveries:List() },
    status' = "Created",
    inp' = {op:"init", item:0, cancel:false, items:2, conc:2, limit:limit, dep:4, retry:true, graph:0}
  }
  action init = any {
    { nondet limit = oneOf(5.to(6)) mixed_init(limit) },
    {
      nondet conc = oneOf(1.to(2))
      nondet limit = oneOf(5.to(8))
      nondet policy = oneOf(1.to(3))
      nondet retry = oneOf(Set(false,true))
      nondet graph = oneOf(0.to(1))
      init_mode(4, conc, limit, policy, retry, graph)
    },
    {
    nondet items = oneOf((-1).to(4))
    nondet conc = oneOf(1.to(2))
    nondet limit = oneOf(2.to(7))
    init_with(items, conc, limit)
    }
  }

  action dispatch(k:int): bool = all {
    cur.owner == 1, cur.cause == 0, cur.live.keys().contains(k), cur.live.get(k).phase == 1,
    emit(commit({ ...cur, live:cur.live.set(k, {...cur.live.get(k), phase:2}),
      launches:if (cur.dep == 4 and k >= 0) cur.launches.append(k) else cur.launches }),
      "Prepared", input("dispatch", k))
  }
  action source = all {
    cur.owner == 1, cur.cause == 0, cur.live.keys().contains(SRC), cur.live.get(SRC).phase == 2,
    emit(if (cur.items < 0) stop(cur, 2)
      else if (cur.dep > 0 and cur.limit < cur.used + cur.items + 1) stop({...cur, n:0, live:Map()}, 3)
      else commit({ ...cur, n:cur.items, live:without(cur.live, SRC),
        joinReady:cur.items == 0, joins:if (cur.items == 0) 1 else 0 }), "Prepared", input("source", SRC))
  }
  pure def dependency_ready(s:State): Set[int] =
    pending(s).filter(i => parents(s, i).forall(p => s.done.contains(p)))
  action reserve_dependency = {
    val ready = dependency_ready(cur)
    if (ready.size() == 0 or cur.live.keys().size() >= cur.conc) note("Idle", "reserve")
    else {
      nondet i = oneOf(ready.filter(k => ready.forall(j => k <= j)))
      emit({ ...issue(cur, i), first:cur.first.append(i), next:cur.next+1 }, "Prepared", input("reserve", 0))
    }
  }
  action reserve = all {
    cur.owner == 1, cur.cause == 0,
    if (cur.dep > 0 and cur.n > 0 and not(cur.joinReady) and cur.joins == 0) reserve_dependency
    else if (cur.dep == 0 and cur.n > 0 and cur.done.size() < cur.n) {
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
  pure def close_dependency(s:State): State =
    if (pending(s).size() > 0 or s.live.keys().size() > 0) commit(s)
    else if ((s.dep == 2 or s.dep == 4) and losses(s).size() > 0) stop(s, 2)
    else commit({...s, joinReady:true, joins:1})
  action complete(k:int): bool = all {
    k >= 0, cur.owner == 1, cur.cause == 0, cur.live.keys().contains(k), cur.live.get(k).phase == 2,
    val closed = cur.done.union(Set(k))
    val last = closed.size() == cur.n
    emit(if (cur.dep > 0) close_dependency({...cur, done:closed, live:without(cur.live, k),
      deliveries:if (cur.dep == 4) cur.deliveries.append(k) else cur.deliveries})
      else commit({ ...cur, done:closed, live:without(cur.live, k), joinReady:last,
      joins:cur.joins + (if (last) 1 else 0) }), "Prepared", input("complete", k))
  }
  action broken(k:int): bool = all {
    k != SRC, cur.owner == 1, cur.cause == 0, cur.live.keys().contains(k), cur.live.get(k).phase == 2,
    val definite = {...cur, live:without(cur.live, k), failureTickets:cur.failureTickets.union(Set(cur.live.get(k).serial))}
    val retry = cur.retry and (cur.dep != 4 or k == 0) and not(cur.retried.contains(k)) and cur.used + pending(cur).size() + 2 <= cur.limit
    val finalFailure = {...definite, failed:cur.failed.union(Set(k)),
      skipped:cur.skipped.union(pending(cur).filter(i => reachesLoss(cur, i, Set(k))))}
    if (cur.dep == 0 or k == JOIN) emit(stop({...cur, live:without(cur.live, k)}, 2), "Prepared", input("fail", k))
    else if (retry) emit(commit({...definite, retried:cur.retried.union(Set(k))}), "Prepared", input("fail", k))
    else if (cur.dep == 1) emit(stop(finalFailure, 2), "Prepared", input("fail", k))
    else emit(close_dependency(finalFailure), "Prepared", input("fail", k))
  }
  action finish = all {
    cur.owner == 1, cur.cause == 0, cur.live.keys().contains(JOIN), cur.live.get(JOIN).phase == 2,
    emit(stop({...cur, live:without(cur.live, JOIN)}, 1), "Prepared", input("finish", JOIN))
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
    val msg = {op:"recover", item:0, cancel:sampled, items:0, conc:0, limit:0, dep:0, retry:false, graph:0}
    val ks = cur.live.keys()
    if (cur.cause != 0) emit(up, "Frozen", msg)
    // Stops are decided before anything is repeated.
    else if (sampled) emit(stop(up, 5), "Prepared", msg)
    else if (ks.exists(k => (k < 0 or cur.dep > 0) and cur.live.get(k).phase == 2)) emit(stop(up, 7), "Prepared", msg)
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

  action stale = all {
    cur.dep > 0, cur.owner == 1, cur.cause == 0, cur.failureTickets.size() > 0,
    nondet serial = oneOf(cur.failureTickets)
    emit(cur, "Stale", input("stale", serial))
  }
  action orphan = all {
    cur.dep > 0, cur.owner == 1, cur.cause == 0, note("Stale", "orphan")
  }
  action swapped = all {
    cur.dep == 4, cur.owner == 1, cur.cause == 0,
    nondet i = oneOf(cur.live.keys().intersect(Set(0,1)))
    emit(cur, "Stale", input("swapped", i))
  }
  action duplicate(i:int): bool = all {
    cur.dep == 4, cur.owner == 1, cur.cause == 0, cur.done.contains(i),
    emit(cur, "Stale", input("duplicate", i))
  }
  action mixed_grant = all {
    cur.dep == 4,
    nondet supplied = oneOf(0.to(4))
    emit(cur, if (supplied == 3) "Granted" else "Refused", input("grant", supplied))
  }
  action mixed_foreign = all {
    cur.dep == 4, cur.owner == 1, cur.cause == 0,
    nondet i = oneOf(cur.live.keys().filter(k => k >= 0 and cur.live.get(k).phase == 2))
    emit(cur, "Invalid", input("foreign", i))
  }
  action mixed_lost = all {
    cur.dep == 4, cur.owner == 1, cur.cause == 0,
    nondet i = oneOf(cur.live.keys().filter(k => k >= 0 and cur.live.get(k).phase == 2))
    emit(stop(cur, 7), "Prepared", input("lost", i))
  }
  val dispatchedWorkers = cur.live.keys().filter(k => k >= 0 and cur.live.get(k).phase == 2)
  val unlaunched = cur.live.keys().filter(k => cur.live.get(k).phase == 1)

  // Sample from actual dependency work as well as failure cuts. In particular
  // the seed should reach closed failures before absorbing stops dominate it.
  action dependency_step =
    if (cur.owner == 0) recover
    else if (cur.cause != 0) any { cancel, deadline, crash }
    else if (cur.n == -1) source
    else any {
      all {
        cur.joinReady or (cur.joins == 0 and cur.live.keys().size() < cur.conc and
          dependency_ready(cur).size() > 0),
        reserve
      },
      { nondet k = oneOf(unlaunched) dispatch(k) },
      { nondet k = oneOf(dispatchedWorkers) complete(k) },
      { nondet k = oneOf(dispatchedWorkers) broken(k) },
      all { cur.joins == 1, finish },
      all { cur.next >= 2, crash },
      all { cur.next >= 2, cancel },
      all { cur.next >= 2, deadline },
      stale, swapped, mixed_grant, mixed_foreign, mixed_lost,
      { nondet i = oneOf(cur.done) duplicate(i) },
      all { cur.failureTickets.size() > 0, orphan }
    }

  action step = if (cur.dep > 0) dependency_step else any {
    source, reserve,
    { nondet k = oneOf(tickets) dispatch(k) },
    { nondet k = oneOf(tickets) complete(k) },
    { nondet k = oneOf(tickets) broken(k) },
    finish, cancel, deadline, crash, recover
  }

  val issuedOnce = cur.dep > 0 or (cur.first.length() == cur.next and cur.first.indices().forall(i => cur.first[i] == i))
  val slots = cur.live.keys().size() <= cur.conc
  // used is next + 1 until the join is issued.
  val budget = (cur.dep == 0 and cur.next > 0 and cur.used == cur.next + 1) implies cur.used + (cur.n - cur.next) + 1 <= cur.limit
  val joinAfterAll = (cur.dep == 0 and cur.joins == 1) implies cur.done == 0.to(cur.n - 1)
  val dependencySafe = (cur.dep > 0 and cur.n == 4) implies (
    cur.done.union(cur.live.keys().intersect(nodes)).forall(i => parents(cur, i).forall(p => cur.done.contains(p)))
    and (cur.cause != 0 or cur.joins > 0 or cur.used + pending(cur).size() + 1 <= cur.limit)
    and (cur.joins == 0 or (pending(cur).size() == 0 and (losses(cur).size() == 0 or cur.dep == 3)))
  )
  val joinOnce = cur.joins <= 1
  val noWorkerOnBadItems = cur.items < 0 implies (cur.next == 0 and cur.used == 1)
  val stopsAreFinal = cur.cause != 0 implies (cur.live.keys().size() == 0 and cur.high == cur.stopped)
  val mixedSafe = cur.dep == 4 implies (
    cur.first.indices().filter(i => cur.first[i] == 0).size() <= 2
    and cur.first.indices().filter(i => cur.first[i] == 1).size() <= 1
    and cur.retried.subseteq(Set(0)) and cur.done.subseteq(Set(0,1))
    and cur.deliveries.length() == cur.done.size()
    and ((cur.n > 0 and cur.cause == 0 and cur.joins == 0) implies
      (cur.used + pending(cur).size() + 1 <= cur.limit))
    and (cur.joins == 1 implies (cur.done == Set(0,1) and losses(cur).size() == 0))
  )
  val safe = mixedSafe and issuedOnce and slots and budget and joinAfterAll and joinOnce and noWorkerOnBadItems and stopsAreFinal and dependencySafe

  action done = all { cur' = cur, status' = status, inp' = inp }
  action work = reserve.then(dispatch(cur.next - 1))
  action joining = reserve.then(dispatch(JOIN)).then(finish)

  run mixed_restart_run = mixed_init(6).then(source).then(work).then(work)
    .then(complete(1)).then(duplicate(1)).then(broken(0)).then(crash).then(recover_with(false))
    .then(reserve).then(dispatch(0)).then(stale).then(complete(0)).then(joining)
    .expect(cur.cause == 1 and cur.used == 6 and cur.done == Set(0,1) and cur.retried == Set(0))
  run mixed_unresolved_run = mixed_init(6).then(source).then(work).then(work)
    .then(swapped).then(crash).then(recover_with(false))
    .expect(cur.cause == 7 and cur.used == 4 and cur.uncertain == Set(3,4))
  run mixed_budget_run = mixed_init(5).then(source).then(work).then(work)
    .then(complete(1)).then(broken(0))
    .expect(cur.cause == 2 and cur.used == 4 and cur.retried == Set())

  run dependency_first_ready_run = init_mode(4, 2, 6, 2, false, 1).then(source).then(reserve)
    .then(all { assert(cur.first == List(3) and safe), done })
  run dependency_retry_run = init_mode(4, 2, 7, 2, true, 0).then(source)
    .then(reserve).then(dispatch(2)).then(reserve).then(dispatch(3))
    .then(complete(3)).then(complete(2)).then(reserve).then(dispatch(1)).then(broken(1))
    .then(crash).then(recover_with(false)).then(reserve).then(dispatch(1)).then(stale).then(orphan).then(complete(1))
    .then(reserve).then(dispatch(0)).then(complete(0)).then(joining)
    .then(all { assert(cur.cause == 1 and cur.first == List(2,3,1,1,0) and safe), done })
  run dependency_partial_run = init_mode(4, 1, 6, 3, true, 0).then(source)
    .then(reserve).then(dispatch(2)).then(complete(2)).then(reserve).then(dispatch(3)).then(broken(3))
    .then(all { assert(cur.skipped == Set(0,1) and cur.joinReady and safe), done })
    .then(joining)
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
