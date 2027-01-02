// Runtime choice admission (docs/migration/noko-graphql-runtime-catalog.md).
//
// Two custom instances, "a" (claude-code with "shared") and "b" (codex with
// "shared" and "only-b"), beside the three built-in groups. Member 0 is store
// backed and member 1 is generated. A pair is coded as two integers.
// Vendors: 1 anthropic, 2 openai, 3 instance/a, 4 instance/b, 0 absent.
// Models: 1 Claude default, 2 Codex default, 3 shared, 4 only-b, 0 absent.
// served: 0 nothing, 1 built-in Claude, 2 built-in Codex, 3 a, 4 b.
//
// The replay package applies every step to the production projection, patch,
// gate and owner fence and compares every observable.
module runtime_catalog {
  var op: str
  var inVendor: int
  var inModel: int
  var inTarget: int
  var inExpected: int
  var inPrincipal: bool
  var outcome: str
  var revision: int
  var activeMember: int
  var aPresent: bool
  var bPresent: bool
  var aOff: bool
  var bOff: bool
  var vendorZero: int
  var modelZero: int
  var vendorOne: int
  var modelOne: int
  var served: int
  var groupCount: int
  var choiceCount: int

  pure def offered(v: int, m: int, holder: int, ap: bool, ao: bool, bp: bool, bo: bool): int =
    if (v == 0 and m == 0) 1
    else if (v == 1 and m == 1) 1
    else if (v == 2 and m == 2) 2
    else if (v == 3 and holder == 0 and ap and not(ao) and (m == 1 or m == 3)) 3
    else if (v == 4 and holder == 0 and bp and not(bo) and (m == 2 or m == 3 or m == 4)) 4
    else 0

  pure def groupsOf(holder: int, ap: bool, ao: bool, bp: bool, bo: bool): int =
    3 + (if (holder == 0 and ap and not(ao)) 1 else 0) + (if (holder == 0 and bp and not(bo)) 1 else 0)

  pure def choicesOf(holder: int, ap: bool, ao: bool, bp: bool, bo: bool): int =
    3 + (if (holder == 0 and ap and not(ao)) 2 else 0) + (if (holder == 0 and bp and not(bo)) 3 else 0)

  action inputs(name: str, v: int, m: int, target: int, expected: int, principal: bool): bool = all {
    op' = name,
    inVendor' = v,
    inModel' = m,
    inTarget' = target,
    inExpected' = expected,
    inPrincipal' = principal,
  }

  // The observables of the post-step state.
  action observe(holder: int, ap: bool, ao: bool, bp: bool, bo: bool, v0: int, m0: int, v1: int, m1: int): bool = all {
    served' = offered(if (holder == 0) v0 else v1, if (holder == 0) m0 else m1, holder, ap, ao, bp, bo),
    groupCount' = groupsOf(holder, ap, ao, bp, bo),
    choiceCount' = choicesOf(holder, ap, ao, bp, bo),
  }

  action init: bool = all {
    inputs("init", 0, 0, 0, 0, false),
    outcome' = "init",
    revision' = 1,
    activeMember' = 0,
    aPresent' = false,
    bPresent' = false,
    aOff' = false,
    bOff' = false,
    vendorZero' = 0,
    modelZero' = 0,
    vendorOne' = 0,
    modelOne' = 0,
    observe(0, false, false, false, false, 0, 0, 0, 0),
  }

  // A provider write. It never rewrites a saved selection or the revision.
  action registry(name: str, target: int): bool =
    val ap = if (target == 3 and name == "add") true else if (target == 3 and name == "remove") false else aPresent
    val bp = if (target == 4 and name == "add") true else if (target == 4 and name == "remove") false else bPresent
    val ao = if (target == 3 and name == "disable") true else if (target == 3 and name != "disable") false else aOff
    val bo = if (target == 4 and name == "disable") true else if (target == 4 and name != "disable") false else bOff
    all {
      inputs(name, 0, 0, target, 0, false),
      outcome' = "applied",
      revision' = revision,
      activeMember' = activeMember,
      aPresent' = ap,
      bPresent' = bp,
      aOff' = ao,
      bOff' = bo,
      vendorZero' = vendorZero,
      modelZero' = modelZero,
      vendorOne' = vendorOne,
      modelOne' = modelOne,
      observe(activeMember, ap, ao, bp, bo, vendorZero, modelZero, vendorOne, modelOne),
    }

  action chooseModel(v: int, m: int, expected: int, principal: bool): bool =
    val result =
      if (not(principal)) "denied"
      else if (expected != revision) "conflict"
      else if (offered(v, m, activeMember, aPresent, aOff, bPresent, bOff) == 0) "invalid"
      else "admit"
    val v0 = if (result == "admit" and activeMember == 0) v else vendorZero
    val m0 = if (result == "admit" and activeMember == 0) m else modelZero
    val v1 = if (result == "admit" and activeMember == 1) v else vendorOne
    val m1 = if (result == "admit" and activeMember == 1) m else modelOne
    all {
      inputs("choose", v, m, 0, expected, principal),
      outcome' = result,
      revision' = if (result == "admit") revision + 1 else revision,
      activeMember' = activeMember,
      aPresent' = aPresent,
      bPresent' = bPresent,
      aOff' = aOff,
      bOff' = bOff,
      vendorZero' = v0,
      modelZero' = m0,
      vendorOne' = v1,
      modelOne' = m1,
      observe(activeMember, aPresent, aOff, bPresent, bOff, v0, m0, v1, m1),
    }

  // A switch validates the target member's selection in the target's scope.
  action switchMember(target: int, expected: int): bool =
    val targetVendor = if (target == 0) vendorZero else vendorOne
    val targetModel = if (target == 0) modelZero else modelOne
    val result =
      if (expected != revision) "conflict"
      else if (offered(targetVendor, targetModel, target, aPresent, aOff, bPresent, bOff) == 0) "unavailable"
      else "admit"
    val holder = if (result == "admit") target else activeMember
    all {
      inputs("switch", 0, 0, target, expected, true),
      outcome' = result,
      revision' = if (result == "admit") revision + 1 else revision,
      activeMember' = holder,
      aPresent' = aPresent,
      bPresent' = bPresent,
      aOff' = aOff,
      bOff' = bOff,
      vendorZero' = vendorZero,
      modelZero' = modelZero,
      vendorOne' = vendorOne,
      modelOne' = modelOne,
      observe(holder, aPresent, aOff, bPresent, bOff, vendorZero, modelZero, vendorOne, modelOne),
    }

  action step: bool = any {
    nondet name = Set("add", "remove", "disable", "enable").oneOf()
    nondet target = Set(3, 4).oneOf()
    registry(name, target),
    nondet v = Set(1, 2, 3, 4).oneOf()
    nondet m = Set(1, 2, 3, 4).oneOf()
    nondet late = Set(0, 0, 0, 1).oneOf()
    nondet principal = Set(true, true, true, false).oneOf()
    chooseModel(v, m, revision - late, principal),
    nondet dest = Set(0, 1).oneOf()
    nondet lag = Set(0, 0, 0, 1).oneOf()
    switchMember(dest, revision - lag),
  }

  // A served custom selection always has a present, enabled, store-backed owner.
  val safe = and {
    served == 3 implies (activeMember == 0 and aPresent and not(aOff)),
    served == 4 implies (activeMember == 0 and bPresent and not(bOff)),
    activeMember == 1 implies (groupCount == 3 and choiceCount == 3),
    revision >= 1,
  }

  run collision_run =
    init
      .then(registry("add", 3))
      .then(registry("add", 4))
      .then(chooseModel(3, 3, 1, true))
      .expect(served == 3)
      .then(chooseModel(4, 3, 2, true))
      .expect(served == 4)

  run sibling_run =
    init
      .then(registry("add", 3))
      .then(registry("add", 4))
      .then(chooseModel(3, 4, 1, true))
      .expect(and { outcome == "invalid", served == 1, revision == 1 })

  run removal_run =
    init
      .then(registry("add", 3))
      .then(chooseModel(3, 1, 1, true))
      .then(registry("remove", 3))
      .expect(served == 0)
      .then(registry("add", 3))
      .expect(served == 3)
      .then(registry("remove", 3))
      .then(chooseModel(1, 1, 2, true))
      .expect(served == 1)

  run disabled_run =
    init
      .then(registry("add", 4))
      .then(chooseModel(4, 4, 1, true))
      .then(registry("disable", 4))
      .expect(and { served == 0, groupCount == 3 })
      .then(chooseModel(4, 4, 2, true))
      .expect(outcome == "invalid")
      .then(registry("enable", 4))
      .expect(served == 4)

  run switch_run =
    init
      .then(registry("add", 3))
      .then(chooseModel(3, 3, 1, true))
      .then(switchMember(1, 2))
      .expect(and { activeMember == 1, groupCount == 3 })
      .then(chooseModel(3, 3, 3, true))
      .expect(outcome == "invalid")
      .then(registry("remove", 3))
      .then(switchMember(0, 3))
      .expect(and { outcome == "unavailable", activeMember == 1 })

  run fence_run =
    init
      .then(chooseModel(2, 2, 1, true))
      .then(chooseModel(1, 1, 1, true))
      .expect(outcome == "conflict")
      .then(switchMember(1, 1))
      .expect(outcome == "conflict")
      .then(chooseModel(1, 1, 2, false))
      .expect(and { outcome == "denied", served == 2 })
}
