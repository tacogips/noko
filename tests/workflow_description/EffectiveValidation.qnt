// Finite observation model. The inventory is intentionally independent of the
// requested overlay. Catalog writing and launch permissions are outside this API.
module EffectiveValidation {
  type Key = {file: bool, owner: int, id: int, sequence: int, revision: int}
  type Input = {
    original: Key, inventory: Key, rights: bool, current: bool,
    compiled: bool, allFields: bool, allBranches: bool,
    effectiveAccess: int, supportedAccess: Set[int], available: bool,
    strict: bool, hostAvailable: bool, required: Set[str], present: Set[str]
  }
  type Stored = {key: Key, launches: int}

  pure val HEAD: Key = {file: false, owner: 1, id: 1, sequence: 2, revision: 3}
  pure val CLEAN: Input = {
    original: HEAD, inventory: HEAD, rights: true, current: true,
    compiled: true, allFields: true, allBranches: true,
    effectiveAccess: 1, supportedAccess: Set(1), available: true,
    strict: true, hostAvailable: true, required: Set("A", "a"), present: Set("A", "a")
  }

  var stored: Stored
  var previous: Stored
  var last: Input
  var accepted: bool
  var operation: str

  pure def decide(i: Input): bool = and {
    i.rights, i.current, i.original == i.inventory, i.available,
    i.compiled, i.allFields, i.allBranches, i.effectiveAccess.in(i.supportedAccess),
    not(i.strict) or (i.hostAvailable and i.required.subseteq(i.present)),
  }

  action init = all {
    stored' = {key: HEAD, launches: 0},
    previous' = {key: HEAD, launches: 0},
    last' = CLEAN,
    accepted' = false,
    operation' = "init",
  }

  action observe(i: Input): bool = all {
    stored' = stored,
    previous' = stored,
    last' = i,
    accepted' = decide(i),
    operation' = "observe",
  }

  action step = {
    nondet guard = Set(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14).oneOf()
    val input =
      if (guard == 0) CLEAN
      else if (guard == 1) CLEAN.with("inventory", HEAD.with("file", true))
      else if (guard == 2) CLEAN.with("inventory", HEAD.with("revision", 2))
      else if (guard == 3) CLEAN.with("inventory", HEAD.with("sequence", 1))
      else if (guard == 4) CLEAN.with("inventory", HEAD.with("owner", 2))
      else if (guard == 5) CLEAN.with("inventory", HEAD.with("id", 2))
      else if (guard == 6) CLEAN.with("rights", false)
      else if (guard == 7) CLEAN.with("current", false)
      else if (guard == 8) CLEAN.with("compiled", false)
      else if (guard == 9) CLEAN.with("allFields", false)
      else if (guard == 10) CLEAN.with("allBranches", false)
      else if (guard == 11) CLEAN.with("effectiveAccess", 2)
      else if (guard == 12) CLEAN.with("present", Set("A"))
      else if (guard == 13) CLEAN.with("hostAvailable", false)
      else CLEAN.with("available", false)
    observe(input)
  }

  val safe = and {
    stored == previous,
    stored.launches == 0,
    operation == "observe" and accepted implies and {
      last.original == last.inventory, last.rights, last.current, last.available,
      last.compiled, last.allFields, last.allBranches, last.effectiveAccess.in(last.supportedAccess),
      last.strict implies and {last.hostAvailable, last.required.subseteq(last.present)},
    },
  }

  run changedAccessTest =
    init
      .then(observe(CLEAN.with("effectiveAccess", 2)))
      .expect(not(accepted))
      .then(observe(CLEAN))
      .expect(accepted and stored == previous)
      .then(observe(CLEAN.with("supportedAccess", Set(2))))
      .expect(not(accepted) and stored.launches == 0)

  run originAndHostTest = {
    val file = HEAD.with("file", true).with("sequence", 0).with("owner", 0)
    init
      .then(observe(CLEAN.with("original", file)))
      .expect(not(accepted))
      .then(observe(CLEAN.with("original", file).with("inventory", file)))
      .expect(accepted)
      .then(observe(CLEAN.with("present", Set("A"))))
      .expect(not(accepted))
      .then(observe(CLEAN.with("present", Set("A")).with("strict", false)))
      .expect(accepted and stored == previous)
  }
}
