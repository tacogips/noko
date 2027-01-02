// Quint model of the administrative configuration mutations
// (docs/migration/noko-graphql-admin-configuration.md).
//
// State holds the revision, one unrelated setting owned by ordinary CLI writes
// and the observable part of the extension record. One reservation admits one
// attempt. `mutate` records its inputs. inValue 1 and 2 are two valid payloads,
// 3 omits the optional member under test and 0 is an invalid value. inBase
// false means another writer published between staging and the locked reread.
// inFault "before" fails before rename and "after" fails after it.
//
// odin/configadmin/replay applies each step to the production decision and
// compares every observable. `safe` is written from the design text. This model
// does not certify transport or disk durability.
module configadmin {
  var op: str
  var inKind: str
  var inPrincipal: bool
  var inCovered: bool
  var inProfile: bool
  var inExpected: int
  var inValue: int
  var inBase: bool
  var inFault: str
  var accepted: bool
  var outcome: str
  var armed: bool
  var revision: int
  var unrelated: int
  var assist: int
  var vendor: int
  var port: int
  var httpEnabled: bool
  var dirOne: bool
  var dirTwo: bool
  var storage: int
  var vars: int
  var bindOne: bool
  var bindTwo: bool
  var schedule: int

  pure val CAPACITY = 2147483647

  pure def gateOf(principal: bool, covered: bool, profile: bool, expected: int, stored: int, base: bool, valid: bool): str =
    if (not(principal) or not(covered)) "denied"
    else if (not(profile)) "conflict"
    else if (expected <= 0 or expected != stored) "conflict"
    else if (stored >= CAPACITY) "exhausted"
    else if (not(base)) "conflict"
    else if (not(valid)) "invalid"
    else "admit"

  pure def validValue(kind: str, value: int): bool =
    value == 1 or value == 2 or (value == 3 and kind != "directory" and kind != "event")

  action inputs(name: str, kind: str, principal: bool, covered: bool, profile: bool,
                expected: int, value: int, base: bool, fault: str): bool = all {
    op' = name,
    inKind' = kind,
    inPrincipal' = principal,
    inCovered' = covered,
    inProfile' = profile,
    inExpected' = expected,
    inValue' = value,
    inBase' = base,
    inFault' = fault,
  }

  action keepRecord: bool = all {
    assist' = assist,
    vendor' = vendor,
    port' = port,
    httpEnabled' = httpEnabled,
    dirOne' = dirOne,
    dirTwo' = dirTwo,
    storage' = storage,
    vars' = vars,
    bindOne' = bindOne,
    bindTwo' = bindTwo,
    schedule' = schedule,
  }

  action init: bool = all {
    inputs("init", "none", false, false, false, 0, 0, false, "none"),
    accepted' = true,
    outcome' = "init",
    armed' = false,
    revision' = 1,
    unrelated' = 0,
    assist' = 0,
    vendor' = 0,
    port' = 0,
    httpEnabled' = false,
    dirOne' = false,
    dirTwo' = false,
    storage' = 0,
    vars' = 0,
    bindOne' = false,
    bindTwo' = false,
    schedule' = 0,
  }

  // A fresh authenticated one-attempt reservation.
  action arm: bool = all {
    inputs("arm", "none", false, false, false, 0, 0, false, "none"),
    accepted' = true,
    outcome' = "arm",
    armed' = true,
    revision' = revision,
    unrelated' = unrelated,
    keepRecord,
  }

  // An ordinary local `config set` by another process.
  action compete: bool = all {
    inputs("compete", "none", false, false, false, 0, 0, false, "none"),
    accepted' = revision < CAPACITY,
    outcome' = "compete",
    armed' = armed,
    revision' = if (revision < CAPACITY) revision + 1 else revision,
    unrelated' = if (revision < CAPACITY) unrelated + 1 else unrelated,
    keepRecord,
  }

  // Jump to the last representable revision.
  action exhaust: bool = all {
    inputs("exhaust", "none", false, false, false, 0, 0, false, "none"),
    accepted' = true,
    outcome' = "exhaust",
    armed' = armed,
    revision' = CAPACITY,
    unrelated' = unrelated,
    keepRecord,
  }

  action mutate(kind: str, principal: bool, covered: bool, profile: bool,
                expected: int, value: int, base: bool, fault: str): bool = {
    val fenced = kind == "http" or profile
    val gated =
      if (not(armed)) "spent"
      else gateOf(principal, covered, fenced, expected, revision, base, validValue(kind, value))
    val published = gated == "admit" and fault != "before"
    val result =
      if (gated != "admit") gated
      else if (fault == "before") "io"
      else if (fault == "after") "uncertain"
      else "admit"
    val patched = value == 1 or value == 2
    all {
      inputs("mutate", kind, principal, covered, profile, expected, value, base, fault),
      accepted' = published,
      outcome' = result,
      armed' = false,
      revision' = if (published) revision + 1 else revision,
      unrelated' = unrelated,
      assist' = if (published and kind == "assistant" and patched) value else assist,
      vendor' = if (published and kind == "assistant" and value == 3) 1 else vendor,
      port' = if (published and kind == "http" and patched) value else port,
      httpEnabled' = if (published and kind == "http" and value == 3) true else httpEnabled,
      dirOne' = (dirOne or (published and kind == "directory" and value == 1)),
      dirTwo' = (dirTwo or (published and kind == "directory" and value == 2)),
      storage' = if (published and kind == "storage") (if (value == 3) 0 else value) else storage,
      vars' = if (published and kind == "instance" and patched) value else vars,
      bindOne' = (bindOne or (published and kind == "event" and value == 1)),
      bindTwo' = (bindTwo or (published and kind == "event" and value == 2)),
      schedule' = if (published and kind == "event") value else schedule,
    }
  }

  action stepMutate: bool = {
    nondet kind = Set("assistant", "http", "directory", "storage", "instance", "event").oneOf()
    nondet principal = Set(true, true, true, false).oneOf()
    nondet covered = Set(true, false).oneOf()
    nondet profile = Set(true, false).oneOf()
    nondet expected = Set(revision - 1, revision, revision + 1).oneOf()
    nondet value = Set(0, 1, 2, 3).oneOf()
    nondet base = Set(true, false).oneOf()
    nondet fault = Set("none", "before", "after").oneOf()
    mutate(kind, principal, covered, profile, expected, value, base, fault)
  }

  // Mostly eligible attempts, so random runs reach published states.
  action stepEligible: bool = {
    nondet kind = Set("assistant", "http", "directory", "storage", "instance", "event").oneOf()
    nondet value = Set(1, 2, 3).oneOf()
    mutate(kind, true, true, true, revision, value, true, "none")
  }

  action step: bool = any {
    arm,
    arm,
    stepEligible,
    stepMutate,
    compete,
    exhaust,
  }

  val safe = and {
    revision >= 1 and revision <= CAPACITY,
    (op == "mutate" and accepted) implies and {
      inPrincipal,
      inCovered,
      inKind == "http" or inProfile,
      inBase,
      inExpected == revision - 1,
      inValue != 0,
      inFault != "before",
    },
    op == "mutate" implies not(armed),
    (op == "mutate" and not(accepted)) implies (outcome != "admit" and outcome != "uncertain"),
  }

  // ---------------------------------------------------------------------
  // Named traces
  // ---------------------------------------------------------------------

  run six_effects_run = init
    .then(arm).then(mutate("assistant", true, true, true, 1, 2, true, "none"))
    .then(arm).then(mutate("http", true, true, false, 2, 1, true, "none"))
    .then(arm).then(mutate("directory", true, true, true, 3, 2, true, "none"))
    .then(arm).then(mutate("storage", true, true, true, 4, 1, true, "none"))
    .then(arm).then(mutate("instance", true, true, true, 5, 2, true, "none"))
    .then(arm).then(mutate("event", true, true, true, 6, 1, true, "none"))
    .expect(revision == 7 and assist == 2 and port == 1 and dirTwo and storage == 1 and vars == 2 and bindOne and safe)

  run revision_fence_run = init
    .then(compete)
    .then(arm).then(mutate("assistant", true, true, true, 1, 1, true, "none"))
    .expect(outcome == "conflict" and revision == 2 and assist == 0 and unrelated == 1 and safe)

  run profile_fence_run = init
    .then(arm).then(mutate("directory", true, true, false, 1, 1, true, "none"))
    .expect(outcome == "conflict" and not(dirOne) and revision == 1 and safe)

  run binding_run = init
    .then(arm).then(mutate("event", false, true, true, 1, 1, true, "none"))
    .expect(outcome == "denied" and revision == 1)
    .then(arm).then(mutate("storage", true, false, true, 1, 1, true, "none"))
    .expect(outcome == "denied" and storage == 0 and safe)

  run presence_run = init
    .then(arm).then(mutate("http", true, true, true, 1, 2, true, "none"))
    .then(arm).then(mutate("http", true, true, true, 2, 3, true, "none"))
    .expect(port == 2 and httpEnabled)
    .then(arm).then(mutate("assistant", true, true, true, 3, 1, true, "none"))
    .then(arm).then(mutate("assistant", true, true, true, 4, 3, true, "none"))
    .expect(assist == 1 and vendor == 1 and revision == 5 and safe)

  run preservation_run = init
    .then(compete)
    .then(arm).then(mutate("instance", true, true, true, 2, 1, true, "none"))
    .then(arm).then(mutate("event", true, true, true, 3, 1, true, "none"))
    .then(arm).then(mutate("event", true, true, true, 4, 2, true, "none"))
    .expect(vars == 1 and bindOne and bindTwo and schedule == 2 and unrelated == 1 and safe)

  run duplicate_directory_run = init
    .then(arm).then(mutate("directory", true, true, true, 1, 1, true, "none"))
    .then(arm).then(mutate("directory", true, true, true, 2, 1, true, "none"))
    .expect(dirOne and not(dirTwo) and revision == 3 and safe)

  run competing_writer_run = init
    .then(arm).then(mutate("storage", true, true, true, 1, 1, false, "none"))
    .expect(outcome == "conflict" and storage == 0 and revision == 1 and safe)

  run invalid_run = init
    .then(arm).then(mutate("http", true, true, true, 1, 0, true, "none"))
    .expect(outcome == "invalid" and revision == 1)
    .then(mutate("http", true, true, true, 1, 1, true, "none"))
    .expect(outcome == "spent" and revision == 1 and safe)

  run fault_run = init
    .then(arm).then(mutate("assistant", true, true, true, 1, 1, true, "before"))
    .expect(outcome == "io" and revision == 1 and assist == 0)
    .then(arm).then(mutate("assistant", true, true, true, 1, 1, true, "after"))
    .expect(outcome == "uncertain" and revision == 2 and assist == 1 and safe)

  run exhausted_run = init
    .then(exhaust)
    .then(arm).then(mutate("http", true, true, true, CAPACITY, 1, true, "none"))
    .expect(outcome == "exhausted" and revision == CAPACITY and port == 0 and safe)
}
