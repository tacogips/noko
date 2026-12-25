// One child run per ticket of a calling step, under crashes of the owner and a
// cancel (docs/migration/noko-workflow-calls.md section 15.8). The invariants
// are written over the state. replay/ compares the decisions with production.
//
// tries: the four tries of the ticket: 0 absent, 1 reserved without a journal,
//        2 published
// up: the owner of the root run lives
// step: 0 dispatched, 1 creating, 2 child open, 3 closed
// at: the try the last decision named
// action: the last decision, 0 none, 1 create, 2 reopen, 3 refuse
// child: 0 none, 1 running, 2 succeeded, 3 failed, 4 uncertain
// effect: the one external effect of the child, 0 none, 1 open, 2 done
// outcome: of the calling step, 0 none, 1 success, 2 failed, 3 cancelled,
//          4 ambiguous
module calls {
  type State = {
    tries: List[int], up: bool, step: int, at: int, action: int, child: int, effect: int,
    starts: int, repeatable: bool, stopped: bool, outcome: int
  }
  type Input = { op: str, value: int, repeatable: bool }

  var cur: State
  var inp: Input

  pure def input(op: str, value: int): Input = { op: op, value: value, repeatable: false }

  action emit(s: State, i: Input): bool = all { cur' = s, inp' = i }

  action init_with(repeatable: bool): bool = all {
    cur' = { tries: [0, 0, 0, 0], up: true, step: 0, at: 0, action: 0, child: 0, effect: 0,
      starts: 0, repeatable: repeatable, stopped: false, outcome: 0 },
    inp' = { op: "init", value: 0, repeatable: repeatable }
  }
  action init = {
    nondet repeatable = oneOf(Set(false, true))
    init_with(repeatable)
  }

  // The first try that is not a bare reservation decides.
  action look = all {
    cur.up, cur.step == 0,
    val candidates = 0.to(3).filter(i => cur.tries.nth(i) != 1)
    val first = candidates.fold(4, (a, i) => if (i < a) i else a)
    if (first == 4)
      emit({ ...cur, action: 3, at: 0, step: 3, outcome: 2 }, input("look", 0))
    else if (cur.tries.nth(first) == 0)
      emit({ ...cur, action: 1, at: first, step: 1 }, input("look", 0))
    else {
      // Reopen: an open effect is launched again only if it is repeatable.
      val cut = cur.child == 1 and cur.effect == 1
      emit({ ...cur, action: 2, at: first, step: 2,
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
  action settle = all {
    cur.up, cur.step == 2, cur.child >= 2,
    emit({ ...cur, step: 3,
      outcome: if (cur.child == 4) 4 else if (cur.child == 2) 1 else if (cur.stopped) 3 else 2 },
      input("settle", 0))
  }
  action cancel = all {
    cur.up, cur.step < 3, not(cur.stopped),
    emit({ ...cur, stopped: true }, input("cancel", 0))
  }
  // The owner and every worker die. The stored cells and the child stay.
  action crash = all {
    cur.up, cur.step < 3,
    emit({ ...cur, up: false, step: 0, action: 0, stopped: false }, input("crash", 0))
  }
  action recover = all {
    not(cur.up),
    emit({ ...cur, up: true }, input("recover", 0))
  }

  action step = any {
    look, reserve, publish, launch, effect_end,
    { nondet result = oneOf(2.to(4)) child_end(result) },
    settle, cancel, crash, recover
  }

  val onePublished = 0.to(3).filter(i => cur.tries.nth(i) == 2).size() <= 1
  val oneStart = not(cur.repeatable) implies cur.starts <= 1
  val successIsProven = cur.outcome == 1 implies cur.child == 2
  val uncertainStaysOpen = cur.child == 4 implies (cur.outcome != 1 and cur.outcome != 2)
  val closedIsQuiet = (cur.step == 3 and cur.up) implies cur.child != 1
  val safe = onePublished and oneStart and successIsProven and uncertainStaysOpen and closedIsQuiet

  action done = all { cur' = cur, inp' = inp }
  action create = look.then(reserve).then(publish)
  action succeed = launch.then(effect_end).then(child_end(2)).then(settle)
  action lose = look.then(reserve).then(crash).then(recover)

  run plain_run = init_with(false).then(create).then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.starts == 1 and cur.at == 0 and safe), done })
  run debris_run = init_with(false).then(lose).then(lose).then(lose).then(create).then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.at == 3 and cur.starts == 1 and safe), done })
  run refused_run = init_with(false).then(lose).then(lose).then(lose).then(lose).then(look)
    .then(all { assert(cur.action == 3 and cur.starts == 0 and safe), done })
  run reopen_run = init_with(false).then(create).then(crash).then(recover).then(look)
    .then(all { assert(cur.action == 2 and cur.at == 0 and cur.child == 1 and safe), done })
    .then(succeed)
    .then(all { assert(cur.outcome == 1 and cur.starts == 1 and safe), done })
  run repeat_run = init_with(true).then(create).then(launch).then(crash).then(recover).then(look)
    .then(effect_end).then(child_end(2)).then(settle)
    .then(all { assert(cur.outcome == 1 and cur.starts == 2 and safe), done })
  run uncertain_run = init_with(false).then(create).then(launch).then(crash).then(recover).then(look).then(settle)
    .then(all { assert(cur.outcome == 4 and cur.starts == 1 and safe), done })
  run cancel_run = init_with(false).then(create).then(launch).then(cancel).then(child_end(3)).then(settle)
    .then(all { assert(cur.outcome == 3 and safe), done })
}
