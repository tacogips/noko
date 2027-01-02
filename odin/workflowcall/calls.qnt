// One child run per ticket of a calling step, under crashes of the owner and a
// cancel (docs/migration/noko-workflow-calls.md section 15.8). The invariants
// are written over the state. replay/ compares the decisions with production.
//
// tries: the four tries of the ticket: 0 absent, 1 reserved without a journal,
//        2 published, 3 damaged reservation without a journal, 4 damaged
//        reservation beside a journal
// acked: false once the publication of the child's end was not acknowledged
// up: the owner of the root run lives
// step: 0 dispatched, 1 creating, 2 child open, 3 closed
// at: the try the last decision named
// decided: the last decision, 0 none, 1 create, 2 reopen, 3 refuse,
//         4 uncertain
// child: 0 none, 1 running, 2 succeeded, 3 failed, 4 uncertain
// effect: the one external effect of the child, 0 none, 1 open, 2 done
// outcome: of the calling step, 0 none, 1 success, 2 failed, 3 cancelled,
//          4 ambiguous
module calls {
  type State = {
    tries: List[int], up: bool, step: int, at: int, decided: int, child: int, effect: int,
    starts: int, repeatable: bool, stopped: bool, outcome: int, acked: bool
  }
  type Input = { op: str, value: int, repeatable: bool }

  var cur: State
  var inp: Input

  pure def input(op: str, value: int): Input = { op: op, value: value, repeatable: false }

  action emit(s: State, i: Input): bool = all { cur' = s, inp' = i }

  action init_with(repeatable: bool): bool = all {
    cur' = { tries: [0, 0, 0, 0], up: true, step: 0, at: 0, decided: 0, child: 0, effect: 0,
      starts: 0, repeatable: repeatable, stopped: false, outcome: 0, acked: true },
    inp' = { op: "init", value: 0, repeatable: repeatable }
  }
  action init = {
    nondet repeatable = oneOf(Set(false, true))
    init_with(repeatable)
  }

  // The first try that is not a bare reservation decides.
  action look = all {
    cur.up, cur.step == 0,
    val candidates = 0.to(3).filter(i => cur.tries.nth(i) != 3 and cur.tries.nth(i) != 1)
    val first = candidates.fold(4, (a, i) => if (i < a) i else a)
    if (first == 4)
      emit({ ...cur, decided: 3, at: 0, step: 3, outcome: 2 }, input("look", 0))
    else if (cur.tries.nth(first) == 0 and 0.to(3).exists(j => j > first and cur.tries.nth(j) != 0))
      // Evidence behind an absent try: an earlier reservation was lost.
      emit({ ...cur, decided: 4, at: first, step: 3, outcome: 4 }, input("look", 0))
    else if (cur.tries.nth(first) == 0)
      emit({ ...cur, decided: 1, at: first, step: 1 }, input("look", 0))
    else if (cur.tries.nth(first) == 4)
      emit({ ...cur, decided: 4, at: first, step: 3, outcome: 4 }, input("look", 0))
    else {
      // Reopen: an open effect is launched again only if it is repeatable.
      val cut = cur.child == 1 and cur.effect == 1
      emit({ ...cur, decided: 2, at: first, step: 2,
        starts: cur.starts + (if (cut and cur.repeatable) 1 else 0),
        child: if (cut and not(cur.repeatable)) 4 else cur.child,
        effect: if (cut and not(cur.repeatable)) 2 else cur.effect }, input("look", 0))
    }
  }
  action reserve = all {
    cur.up, cur.step == 1, cur.tries.nth(cur.at) == 0,
    emit({ ...cur, tries: cur.tries.replaceAt(cur.at, 1) }, input("reserve", 0))
  }
  action publish = all {
    cur.up, cur.step == 1, cur.tries.nth(cur.at) == 1,
    emit({ ...cur, tries: cur.tries.replaceAt(cur.at, 2), child: 1, step: 2 }, input("publish", 0))
  }
  action launch = all {
    cur.up, cur.step == 2, cur.child == 1, cur.effect == 0, not(cur.stopped),
    emit({ ...cur, effect: 1, starts: cur.starts + 1 }, input("launch", 0))
  }
  action effect_end = all {
    cur.up, cur.step == 2, cur.child == 1, cur.effect == 1,
    emit({ ...cur, effect: 2 }, input("effect_end", 0))
  }
  // A child succeeds only after its effect ended. A cancel ends an open one.
  action child_end(result: int): bool = all {
    cur.up, cur.step == 2, cur.child == 1,
    cur.effect != 1 or cur.stopped,
    result != 2 or cur.effect == 2,
    emit({ ...cur, child: result, effect: if (cur.effect == 1) 2 else cur.effect }, input("child_end", result))
  }
  // The child ended and the publication of that end failed.
  action unacked = all {
    cur.up, cur.step == 2, cur.child >= 2, cur.acked,
    emit({ ...cur, acked: false }, input("unacked", 0))
  }
  // A reservation is broken while no owner lives.
  action damage(i: int): bool = all {
    not(cur.up), cur.tries.nth(i) == 1 or cur.tries.nth(i) == 2,
    emit({ ...cur, tries: cur.tries.replaceAt(i, cur.tries.nth(i) + 2) }, input("damage", i))
  }
  // A bare reservation disappears while no owner lives. What was published
  // after it, and its effect, stay.
  action forget(i: int): bool = all {
    not(cur.up), cur.tries.nth(i) == 1,
    emit({ ...cur, tries: cur.tries.replaceAt(i, 0) }, input("forget", i))
  }
  action settle = all {
    cur.up, cur.step == 2, cur.child >= 2,
    emit({ ...cur, step: 3,
      outcome: if (not(cur.acked) or cur.child == 4) 4 else if (cur.child == 2) 1 else if (cur.stopped) 3 else 2 },
      input("settle", 0))
  }
  action cancel = all {
    cur.up, cur.step < 3, not(cur.stopped),
    emit({ ...cur, stopped: true }, input("cancel", 0))
  }
  // The owner and every worker die. The stored cells and the child stay.
  action crash = all {
    cur.up, cur.step < 3,
    emit({ ...cur, up: false, step: 0, decided: 0, stopped: false, acked: true }, input("crash", 0))
  }
  action recover = all {
    not(cur.up),
    emit({ ...cur, up: true }, input("recover", 0))
  }

  action step = any {
    look, reserve, publish, launch, effect_end,
    { nondet result = oneOf(2.to(4)) child_end(result) },
    settle, cancel, crash, recover, unacked,
    { nondet i = oneOf(0.to(3)) damage(i) },
    { nondet i = oneOf(0.to(3)) forget(i) }
  }

  val onePublished = 0.to(3).filter(i => cur.tries.nth(i) == 2 or cur.tries.nth(i) == 4).size() <= 1
  val nothingAfterConflict = 0.to(3).forall(i => cur.tries.nth(i) == 4 implies
    0.to(3).forall(j => j <= i or cur.tries.nth(j) == 0))
  val successIsAcked = cur.outcome == 1 implies cur.acked
  val oneStart = not(cur.repeatable) implies cur.starts <= 1
  val successIsProven = cur.outcome == 1 implies cur.child == 2
  val uncertainStaysOpen = cur.child == 4 implies (cur.outcome != 1 and cur.outcome != 2)
  // A conflicting reservation closes the call over a child nobody drives.
  val closedIsQuiet = (cur.step == 3 and cur.up) implies (cur.child != 1 or cur.decided == 4)
  val safe = onePublished and nothingAfterConflict and successIsAcked and oneStart and successIsProven and
    uncertainStaysOpen and closedIsQuiet

  action done = all { cur' = cur, inp' = inp }
  action create = look.then(reserve).then(publish)
  action succeed = launch.then(effect_end).then(child_end(2)).then(settle)
  action lose = look.then(reserve).then(crash).then(recover)

  run plain_run = init_with(false).then(create).then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.starts == 1 and cur.at == 0 and safe), done })
  run debris_run = init_with(false).then(lose).then(lose).then(lose).then(create).then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.at == 3 and cur.starts == 1 and safe), done })
  run refused_run = init_with(false).then(lose).then(lose).then(lose).then(lose).then(look)
    .then(all { assert(cur.decided == 3 and cur.starts == 0 and safe), done })
  run reopen_run = init_with(false).then(create).then(crash).then(recover).then(look)
    .then(all { assert(cur.decided == 2 and cur.at == 0 and cur.child == 1 and safe), done })
    .then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.starts == 1 and safe), done })
  run repeat_run = init_with(true).then(create).then(launch).then(crash).then(recover).then(look)
    .then(effect_end).then(child_end(2)).then(settle)
    .then(all { assert(cur.outcome == 1 and cur.starts == 2 and safe), done })
  run uncertain_run = init_with(false).then(create).then(launch).then(crash).then(recover).then(look).then(settle)
    .then(all { assert(cur.outcome == 4 and cur.starts == 1 and safe), done })
  run damaged_run = init_with(false).then(create).then(launch).then(effect_end).then(child_end(2)).then(crash)
    .then(damage(0)).then(recover).then(look)
    .then(all { assert(cur.decided == 4 and cur.outcome == 4 and cur.starts == 1 and safe), done })
  run damaged_debris_run = init_with(false).then(look).then(reserve).then(crash).then(damage(0)).then(recover)
    .then(create).then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.at == 1 and cur.starts == 1 and safe), done })
  // Two crashes: the first leaves a bare reservation, the second a published
  // child in the next try. Then the first reservation is lost.
  run gap_run = init_with(false).then(lose).then(create).then(launch).then(effect_end).then(crash)
    .then(forget(0)).then(recover).then(look)
    .then(all { assert(cur.decided == 4 and cur.outcome == 4 and cur.starts == 1 and cur.at == 0 and safe), done })
  run unacked_run = init_with(false).then(create).then(launch).then(effect_end).then(child_end(2)).then(unacked)
    .then(settle)
    .then(all { assert(cur.outcome == 4 and cur.starts == 1 and safe), done })
  run cancel_run = init_with(false).then(create).then(launch).then(cancel).then(child_end(3)).then(settle)
    .then(all { assert(cur.outcome == 3 and safe), done })
}
