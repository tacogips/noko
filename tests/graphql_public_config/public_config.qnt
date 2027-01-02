// The write decision of one separately granted public field. The expected state
// is stated here independently of production. tests/graphql_public_config/replay
// decodes `inp` and compares every field of `s`. Scopes are 0 read, 1 operate
// and 2 admin.
module public_config {
  type State = { writes: int, accepted: bool }

  type Input = {
    op: str,
    held: int,
    need: int,
    granted: str,
    asked: str,
    writeGrant: bool,
    resource: bool,
    sized: bool,
    same: bool,
    live: bool,
  }

  var s: State
  var inp: Input

  pure val fresh: State = { writes: 0, accepted: false }
  pure val honest: Input = {
    op: "write", held: 2, need: 2,
    granted: "switchProfileConfiguration", asked: "switchProfileConfiguration",
    writeGrant: true, resource: true, sized: true, same: true, live: true,
  }

  pure def may(state: State, i: Input): bool =
    state.writes == 0 and i.granted == i.asked and i.held >= i.need and i.need >= 1
      and i.writeGrant and i.resource and i.sized and i.same and i.live

  action init: bool = all {
    s' = fresh,
    inp' = honest.with("op", "init"),
  }

  action attempt(i: Input): bool = all {
    inp' = i,
    s' = if (may(s, i)) { writes: s.writes + 1, accepted: true } else s.with("accepted", false),
  }

  // The next request starts from a fresh attempt.
  action freshRequest: bool = all {
    inp' = honest.with("op", "reset"),
    s' = fresh,
  }

  action randomAttempt: bool = {
    nondet held = 0.to(2).oneOf()
    nondet need = 1.to(2).oneOf()
    nondet asked = Set("switchProfileConfiguration", "removeProfileConfiguration").oneOf()
    nondet writeGrant = Set(true, false).oneOf()
    nondet live = Set(true, false).oneOf()
    attempt(honest.with("held", held).with("need", need).with("asked", asked)
      .with("writeGrant", writeGrant).with("live", live))
  }

  action step: bool = any { freshRequest, randomAttempt }

  val safe: bool = s.writes <= 1

  run exactWrite_run = init.then(attempt(honest))
  run crossedGrant_run = init.then(attempt(honest.with("asked", "removeProfileConfiguration")))
    .then(attempt(honest))
  run lowScope_run = init.then(attempt(honest.with("held", 1))).then(attempt(honest))
  run noWriteGrant_run = init.then(attempt(honest.with("writeGrant", false)))
  run noResource_run = init.then(attempt(honest.with("resource", false)))
  run unsized_run = init.then(attempt(honest.with("sized", false)))
  run changedField_run = init.then(attempt(honest.with("same", false)))
  run repeatedWrite_run = init.then(attempt(honest)).then(attempt(honest))
  run shutdown_run = init.then(attempt(honest.with("live", false)))
  run reset_run = init.then(attempt(honest)).then(freshRequest).then(attempt(honest))
}
