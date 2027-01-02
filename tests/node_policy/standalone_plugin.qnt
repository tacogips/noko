// Invocation-local admission around the existing nonrepeatable plugin worker.
// Each operation records its inputs. No recovery recreates a spent permission.
module standalone_plugin {
  type State = {
    spent: bool, claims: int, dispatch: bool, starts: int,
    settled: bool, ambiguous: bool, published: bool
  }
  type Input = { op: str, authorized: bool, fresh: bool, confirmed: bool }
  var s: State
  var inp: Input

  pure def input(op: str): Input = {op: op, authorized: false, fresh: false, confirmed: false}
  action init = all {
    s' = {spent: false, claims: 0, dispatch: false, starts: 0,
          settled: false, ambiguous: false, published: false},
    inp' = input("init")
  }

  // authorized includes exactly Plugin, unchanged bytes and root, the live
  // owner, both absences, closed plan shape and a live signal scope.
  action claim(authorized: bool, fresh: bool): bool = {
    val permit = not(s.spent) and authorized and fresh
    all {
      s' = if (s.spent) s else {
        ...s, spent: true, claims: if (permit) 1 else 0, dispatch: permit
      },
      inp' = {...input("claim"), authorized: authorized, fresh: fresh}
    }
  }

  // The sole edge reaches a nonrepeatable step. A fresh worker resolution
  // includes trust, uniqueness, pin, binding seal and the guard verification.
  action start(authorized: bool, fresh: bool): bool = all {
    s.dispatch,
    s' = {...s, dispatch: false, starts: if (authorized and fresh) 1 else 0},
    inp' = {...input("start"), authorized: authorized, fresh: fresh}
  }

  action lose = all {
    s.starts == 1, not(s.settled),
    s' = {...s, settled: true, ambiguous: true},
    inp' = input("lose")
  }

  action settle(confirmed: bool, fresh: bool): bool = all {
    s.starts == 1, not(s.settled),
    s' = {...s, settled: true, published: confirmed and fresh},
    inp' = {...input("settle"), confirmed: confirmed, fresh: fresh}
  }

  action step = {
    nondet one = Set(false, true).oneOf()
    nondet two = Set(false, true).oneOf()
    any { claim(one, two), start(one, two), lose, settle(one, two) }
  }

  action hold = all { s' = s, inp' = inp }

  val invariant = and {
    s.claims <= 1,
    s.starts <= s.claims,
    s.claims == 1 implies s.spent,
    s.dispatch implies s.starts == 0,
    s.ambiguous implies not(s.published),
    s.published implies (s.starts == 1 and s.settled),
  }

  run success_run = init.then(claim(true, true)).then(start(true, true))
    .then(settle(true, true)).then(all { assert(s.published and invariant), hold })

  run first_refusal_run = init.then(claim(true, false)).then(claim(true, true))
    .then(all { assert(s.spent and s.claims == 0 and invariant), hold })

  run worker_drift_run = init.then(claim(true, true)).then(start(true, false))
    .then(all { assert(s.claims == 1 and s.starts == 0 and not(s.dispatch) and invariant), hold })

  run lost_start_run = init.then(claim(true, true)).then(start(true, true)).then(lose)
    .then(claim(true, true))
    .then(all { assert(s.starts == 1 and s.ambiguous and not(s.published) and invariant), hold })
}
