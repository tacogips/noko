// The composite admission of one public GraphQL attempt. The expected state is
// stated here independently of production. tests/graphql_dispatch/replay
// decodes `inp` and compares every field of `s`. Scopes are 0 read, 1 operate
// and 2 admin. A target stands for one field with its typed arguments.
module dispatch {
  type State = {
    phase: str,
    slots: int,
    used: int,
    writes: int,
    reads: int,
    effects: int,
    accepted: bool,
  }

  type Input = {
    op: str,
    scope: int,
    need: int,
    resource: bool,
    grant: bool,
    sized: bool,
    same: bool,
    live: bool,
    target: int,
    slot: int,
  }

  var s: State
  var inp: Input
  var bound: int

  pure val slotLimit = 16

  pure val fresh: State = {
    phase: "receiving", slots: 0, used: 0, writes: 0, reads: 0, effects: 0, accepted: false,
  }
  pure val noInput: Input = {
    op: "init", scope: 0, need: 0, resource: true, grant: true, sized: true, same: true,
    live: true, target: 0, slot: 0,
  }

  action init: bool = all {
    s' = fresh,
    inp' = noInput,
    bound' = 0,
  }

  pure def mayIssue(state: State, scope: int, need: int, resource: bool, live: bool): bool =
    state.phase == "dispatched" and resource and scope >= need and live and state.reads == 0
      and state.writes == 0 and state.slots == state.used and state.slots < slotLimit

  action enterEngine(live: bool): bool = all {
    inp' = noInput.with("op", "dispatch").with("live", live),
    s' = if (s.phase != "receiving") s.with("accepted", false)
      else if (live) s.with("phase", "dispatched").with("accepted", true)
      else s.with("phase", "refused").with("accepted", false),
    bound' = bound,
  }

  action issueSlot(scope: int, resource: bool, live: bool, target: int): bool = all {
    inp' = noInput.with("op", "issue").with("scope", scope).with("resource", resource)
      .with("live", live).with("target", target),
    s' = if (mayIssue(s, scope, 0, resource, live)) s.with("slots", s.slots + 1).with("accepted", true)
      else s.with("accepted", false),
    bound' = if (mayIssue(s, scope, 0, resource, live)) target else bound,
  }

  action consumeSlot(slot: int, live: bool, target: int): bool =
    val permitted = s.phase == "dispatched" and live and s.slots != s.used and slot == s.used and target == bound
    all {
      inp' = noInput.with("op", "consume").with("slot", slot).with("live", live).with("target", target),
      s' = if (permitted) s.with("used", s.used + 1).with("effects", s.effects + 1).with("accepted", true)
        else s.with("accepted", false),
      bound' = bound,
    }

  // One included field: its slot is issued and spent together.
  action readField(target: int): bool =
    val permitted = mayIssue(s, 0, 0, true, true)
    all {
      inp' = noInput.with("op", "field").with("target", target),
      s' = if (permitted)
          s.with("slots", s.slots + 1).with("used", s.used + 1).with("effects", s.effects + 1).with("accepted", true)
        else s.with("accepted", false),
      bound' = if (permitted) target else bound,
    }

  action writeOnce(scope: int, grant: bool, resource: bool, sized: bool, same: bool, live: bool): bool =
    val permitted = s.phase == "dispatched" and resource and scope >= 1 and grant and sized and same and live
      and s.reads == 0 and s.slots == 0 and s.writes == 0
    all {
      inp' = noInput.with("op", "write").with("scope", scope).with("grant", grant).with("resource", resource)
        .with("sized", sized).with("same", same).with("live", live),
      s' = if (permitted) s.with("writes", 1).with("effects", s.effects + 1).with("accepted", true)
        else s.with("accepted", false),
      bound' = bound,
    }

  action singleRead(resource: bool): bool =
    val permitted = s.phase == "dispatched" and resource and s.reads == 0 and s.slots == 0 and s.writes == 0
    all {
      inp' = noInput.with("op", "read").with("resource", resource),
      s' = if (permitted) s.with("reads", 1).with("effects", s.effects + 1).with("accepted", true)
        else s.with("accepted", false),
      bound' = bound,
    }

  action step: bool = any {
    nondet live = Set(true, false).oneOf()
    enterEngine(live),
    nondet scope = Set(0, 1, 2).oneOf()
    nondet resource = Set(true, false).oneOf()
    nondet live = Set(true, false).oneOf()
    nondet target = Set(1, 2).oneOf()
    issueSlot(scope, resource, live, target),
    nondet slot = Set(0, 1, 2).oneOf()
    nondet live = Set(true, false).oneOf()
    nondet target = Set(1, 2).oneOf()
    consumeSlot(slot, live, target),
    nondet target = Set(1, 2).oneOf()
    readField(target),
    nondet scope = Set(0, 1, 2).oneOf()
    nondet grant = Set(true, false).oneOf()
    nondet resource = Set(true, false).oneOf()
    nondet sized = Set(true, false).oneOf()
    nondet same = Set(true, false).oneOf()
    nondet live = Set(true, false).oneOf()
    writeOnce(scope, grant, resource, sized, same, live),
    nondet resource = Set(true, false).oneOf()
    singleRead(resource),
  }

  val safe: bool = all {
    s.writes <= 1,
    s.used <= s.slots,
    s.slots <= s.used + 1,
    s.slots <= slotLimit,
    s.writes == 0 or (s.slots == 0 and s.reads == 0),
    s.slots == 0 or s.reads == 0,
    s.effects == s.used + s.writes + s.reads,
    s.phase == "dispatched" or s.effects == 0,
  }

  run mixedReads_run = init.then(enterEngine(true))
    .then(issueSlot(0, true, true, 1)).then(consumeSlot(0, true, 1))
    .then(issueSlot(0, true, true, 2)).then(consumeSlot(1, true, 2))
    .then(consumeSlot(1, true, 2)).then(writeOnce(1, true, true, true, true, true)).then(singleRead(true))
    .expect(s.used == 2 and s.writes == 0 and s.reads == 0)

  // A skipped field issues nothing, so two IDs spend exactly two slots.
  run skippedField_run = init.then(enterEngine(true)).then(readField(1)).then(readField(2))
    .expect(s.slots == 2 and s.effects == 2)

  run wrongPrincipal_run = init.then(enterEngine(true)).then(issueSlot(2, false, true, 1))
    .then(consumeSlot(0, true, 1))
    .expect(s.effects == 0)

  run swappedVariables_run = init.then(enterEngine(true)).then(issueSlot(0, true, true, 1))
    .then(consumeSlot(0, true, 2))
    .expect(s.used == 0 and not(s.accepted))

  run staleGeneration_run = init.then(enterEngine(false)).then(enterEngine(true)).then(readField(1))
    .then(writeOnce(2, true, true, true, true, true))
    .expect(s.phase == "refused" and s.effects == 0)

  run shutdown_run = init.then(enterEngine(true)).then(issueSlot(0, true, true, 1))
    .then(consumeSlot(0, false, 1)).then(writeOnce(1, true, true, true, true, false))
    .expect(s.effects == 0)

  run badSizing_run = init.then(enterEngine(true)).then(writeOnce(1, true, true, false, true, true))
    .then(writeOnce(1, true, true, true, false, true)).then(writeOnce(0, true, true, true, true, true))
    .expect(s.writes == 0)

  run noGrant_run = init.then(enterEngine(true)).then(writeOnce(1, false, true, true, true, true))
    .expect(s.writes == 0)

  run repeatedWrite_run = init.then(enterEngine(true)).then(writeOnce(1, true, true, true, true, true))
    .then(writeOnce(2, true, true, true, true, true)).then(readField(1)).then(singleRead(true))
    .expect(s.writes == 1 and s.effects == 1)

  run slotBound_run = init.then(enterEngine(true)).then(slotLimit.reps(_ => readField(1))).then(readField(1))
    .expect(s.used == slotLimit and not(s.accepted))
}
