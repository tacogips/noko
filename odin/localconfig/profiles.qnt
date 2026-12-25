module profiles {
  // Bounded model of the profile catalog decision. `s` holds the revision, the
  // active profile, the sorted members and the last status. `inp` carries each
  // step's operation and inputs so the replay runner can drive the production
  // decision from the trace alone. Profile 1 is "default", n > 1 is "pNNN"
  // (so number order is byte order) and 0 is an invalid name. `dgen` is the
  // store generation of "default", the one member whose generation changes: 0
  // as first admitted, 1 once it was created again, and 0 while it is absent.
  type S = { rev: int, active: int, members: List[int], dgen: int, status: str }
  type Inp = { op: str, ex: int, ea: int, name: int, gen: int, rev: int, count: int }
  var s: S
  var inp: Inp

  pure val MAX_REV = 2147483647
  pure val CAP = 256

  pure def mk(o: str): Inp = { op: o, ex: 0, ea: 0, name: 0, gen: 0, rev: 0, count: 0 }
  pure def has(m: List[int], n: int): bool = m.indices().exists(i => m[i] == n)
  pure def without(m: List[int], n: int): List[int] = m.select(x => x != n)
  pure def inserted(m: List[int], n: int): List[int] =
    m.select(x => x < n).append(n).concat(m.select(x => x > n))

  action init: bool = all {
    s' = { rev: 0, active: 1, members: [1], dgen: 0, status: "ok" },
    inp' = mk("start")
  }

  pure def accept(c: S, active: int, members: List[int]): S =
    { ...c, rev: c.rev + 1, active: active, members: members, status: "ok" }

  // The store generation of member n as the replay runner builds it: a created
  // store takes its name's number.
  pure def genOf(c: S, n: int): int = if (n == 1) c.dgen else n

  // Ranges, then exhaustion, then both fences together, then the rule.
  pure def decide(c: S, op: str, ex: int, ea: int, n: int): S =
    if (n < 1 or ea < 1 or ex < 0 or ex > MAX_REV) { ...c, status: "invalid_operation" }
    else if (c.rev >= MAX_REV) { ...c, status: "exhausted" }
    else if (ex != c.rev or ea != c.active) { ...c, status: "conflict" }
    else if (op == "create") {
      if (has(c.members, n) or length(c.members) >= CAP) { ...c, status: "invalid_operation" }
      else { ...accept(c, c.active, inserted(c.members, n)), dgen: if (n == 1) 1 else c.dgen }
    } else if (op == "switch") {
      if (not(has(c.members, n))) { ...c, status: "invalid_operation" }
      else accept(c, n, c.members)
    } else {
      if (not(has(c.members, n)) or n == c.active) { ...c, status: "invalid_operation" }
      else { ...accept(c, c.active, without(c.members, n)), dgen: if (n == 1) 0 else c.dgen }
    }

  // The guard of a write offered for an observed selection. It changes nothing.
  action observedWrite(ex: int, ea: int, gen: int): bool = all {
    s' = { ...s, status: if (ex == s.rev and ea == s.active and gen == genOf(s, s.active)) "ok" else "stale" },
    inp' = { ...mk("write"), ex: ex, ea: ea, gen: gen }
  }

  action createProfile(ex: int, ea: int, n: int): bool = all {
    s' = decide(s, "create", ex, ea, n),
    inp' = { ...mk("create"), ex: ex, ea: ea, name: n }
  }

  action switchProfile(ex: int, ea: int, n: int): bool = all {
    s' = decide(s, "switch", ex, ea, n),
    inp' = { ...mk("switch"), ex: ex, ea: ea, name: n }
  }

  action removeProfile(ex: int, ea: int, n: int): bool = all {
    s' = decide(s, "remove", ex, ea, n),
    inp' = { ...mk("remove"), ex: ex, ea: ea, name: n }
  }

  // Start from a stored catalog of `count` members with profile 1 active.
  action seedCatalog(rev: int, count: int): bool = all {
    count >= 1, count <= CAP, rev >= 0, rev <= MAX_REV,
    s' = { rev: rev, active: 1, members: range(1, count + 1), dgen: 0, status: "ok" },
    inp' = { ...mk("seed"), rev: rev, count: count }
  }

  action step = {
    nondet ex = oneOf(Set(0, 1, 2, 3, 4))
    nondet ea = oneOf(Set(1, 2, 3))
    nondet n = oneOf(Set(0, 1, 2, 3))
    any {
      createProfile(ex, ea, n), switchProfile(ex, ea, n), removeProfile(ex, ea, n),
      observedWrite(ex, ea, n)
    }
  }

  val activeMember = has(s.members, s.active)
  val countBounded = length(s.members) >= 1 and length(s.members) <= CAP
  val revisionBounded = s.rev >= 0 and s.rev <= MAX_REV
  val sortedUnique = s.members.indices().forall(i => i == 0 or s.members[i - 1] < s.members[i])
  val absentDefaultGeneration = has(s.members, 1) or s.dgen == 0
  val safe = and { activeMember, countBounded, revisionBounded, sortedUnique, absentDefaultGeneration }

  run rulesTest = init.then(createProfile(0, 1, 2)).then(createProfile(1, 1, 2))
    .then(switchProfile(1, 1, 3)).then(removeProfile(1, 1, 3)).then(removeProfile(1, 1, 1))
    .then(switchProfile(1, 1, 1)).then(switchProfile(2, 1, 2)).then(switchProfile(3, 2, 1))
    .then(removeProfile(4, 1, 2)).then(createProfile(5, 1, 0))
    .expect(s.rev == 5 and s.members == [1] and s.status == "invalid_operation" and safe)

  run staleRevisionTest = init.then(createProfile(0, 1, 2)).then(switchProfile(0, 1, 2))
    .expect(s.rev == 1 and s.active == 1 and s.status == "conflict")

  run staleProfileTest = init.then(createProfile(0, 1, 2)).then(switchProfile(1, 2, 2))
    .expect(s.rev == 1 and s.active == 1 and s.status == "conflict")

  run sameNameTest = init.then(switchProfile(0, 1, 1))
    .expect(s.rev == 1 and s.active == 1 and s.status == "ok")

  run activeRemovalTest = init.then(createProfile(0, 1, 2)).then(removeProfile(1, 1, 1))
    .expect(s.members == [1, 2] and s.status == "invalid_operation" and safe)

  run competingWritesTest = init.then(createProfile(0, 1, 2)).then(createProfile(1, 1, 3))
    .then(switchProfile(2, 1, 2)).then(switchProfile(2, 1, 3))
    .expect(s.rev == 3 and s.active == 2 and s.status == "conflict")

  // Current selection, then a switch, a removal with recreation and a wrong generation.
  run staleSelectionTest = init.then(createProfile(0, 1, 2)).then(observedWrite(1, 1, 0))
    .then(switchProfile(1, 1, 2)).then(observedWrite(1, 1, 0)).then(observedWrite(2, 1, 2))
    .then(observedWrite(2, 2, 0)).then(observedWrite(2, 2, 2))
    .expect(s.rev == 2 and s.active == 2 and s.status == "ok" and safe)
    // "default" removed and created again is another store.
    .then(removeProfile(2, 2, 1)).then(createProfile(3, 2, 1)).then(switchProfile(4, 2, 1))
    .then(observedWrite(5, 1, 0))
    .expect(s.rev == 5 and s.active == 1 and s.members == [1, 2] and s.status == "stale" and safe)
    .then(observedWrite(5, 1, 1))
    .expect(s.rev == 5 and s.active == 1 and s.members == [1, 2] and s.status == "ok" and safe)

  run capacityTest = init.then(seedCatalog(7, 255)).then(createProfile(7, 1, 256))
    .then(createProfile(8, 1, 257))
    .expect(s.rev == 8 and length(s.members) == 256 and s.status == "invalid_operation" and safe)

  run exhaustionTest = init.then(seedCatalog(MAX_REV - 1, 2)).then(switchProfile(MAX_REV - 1, 1, 2))
    .then(switchProfile(MAX_REV, 2, 1))
    .expect(s.rev == MAX_REV and s.active == 2 and s.status == "exhausted" and safe)
}
