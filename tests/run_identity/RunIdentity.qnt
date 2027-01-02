// Run identity fence with two IDs. hs and js are the durable root names.
// faulty marks IDs whose lookup currently fails. Payload state never
// decides eligibility.
module run_identity {
  pure val IDS = Set(1, 2)

  var hs: Set[int]
  var js: Set[int]
  var damaged: Set[int]
  var pruned: Set[int]
  var faulty: Set[int]
  var authority: bool
  var result: str
  var inp: { op: str, id: int }
  var ever: Set[int]
  var reused: bool

  def free(i: int): bool =
    and { authority, not(faulty.contains(i)), not(hs.contains(i)), not(js.contains(i)) }

  action init = all {
    hs' = Set(),
    js' = Set(),
    damaged' = Set(),
    pruned' = Set(),
    faulty' = Set(),
    authority' = true,
    result' = "init",
    inp' = { op: "init", id: 0 },
    ever' = Set(),
    reused' = false,
  }

  // The only writer of the next state outside init. It assigns every
  // variable, so ever and reused carry over in every action.
  action commit(opName: str, target: int, nextHs: Set[int], nextJs: Set[int],
      nextDamaged: Set[int], nextPruned: Set[int], nextFaulty: Set[int],
      nextAuthority: bool, outcome: str): bool = all {
    hs' = nextHs,
    js' = nextJs,
    damaged' = nextDamaged,
    pruned' = nextPruned,
    faulty' = nextFaulty,
    authority' = nextAuthority,
    result' = outcome,
    inp' = { op: opName, id: target },
    ever' = ever.union(nextHs).union(nextJs),
    reused' = or { reused, and { outcome == "created", ever.contains(target) } },
  }

  // A step that changes root names only.
  action names(opName: str, target: int, nextHs: Set[int], nextJs: Set[int],
      outcome: str): bool =
    commit(opName, target, nextHs, nextJs, damaged, pruned, faulty, authority, outcome)

  action create(i: int): bool =
    names("create", i,
      if (free(i)) hs.union(Set(i)) else hs,
      if (free(i)) js.union(Set(i)) else js,
      if (free(i)) "created" else "refused")

  // Process loss right after the first mkdir was synced.
  action cutHost(i: int): bool =
    names("cut_host", i,
      if (free(i)) hs.union(Set(i)) else hs,
      js,
      if (free(i)) "interrupted" else "refused")

  // Process loss after the second mkdir, before any journal.
  action cutRun(i: int): bool =
    names("cut_run", i,
      if (free(i)) hs.union(Set(i)) else hs,
      if (free(i)) js.union(Set(i)) else js,
      if (free(i)) "interrupted" else "refused")

  // A store-only reservation leaves J without H.
  action seedRun(i: int): bool =
    names("seed_run", i, hs, js.union(Set(i)), "ok")

  // Damage may lose one name of a pair. Losing both is outside retention.
  action loseHost(i: int): bool = all {
    js.contains(i),
    names("lose_host", i, hs.exclude(Set(i)), js, "ok"),
  }

  action loseRun(i: int): bool = all {
    hs.contains(i),
    names("lose_run", i, hs, js.exclude(Set(i)), "ok"),
  }

  action prune(i: int): bool =
    commit("prune", i, hs, js, damaged, pruned.union(Set(i)), faulty, authority, "ok")

  action damage(i: int): bool =
    commit("damage", i, hs, js, damaged.union(Set(i)), pruned, faulty, authority, "ok")

  action fault(i: int): bool =
    commit("fault", i, hs, js, damaged, pruned, faulty.union(Set(i)), authority, "ok")

  action breakOwner =
    commit("break_owner", 0, hs, js, damaged, pruned, faulty, false, "ok")

  // A new process verifies authority again and lookups are fresh.
  action restart =
    commit("restart", 0, hs, js, damaged, pruned, Set(), true, "ok")

  action step = {
    nondet i = IDS.oneOf()
    any {
      create(i), cutHost(i), cutRun(i), seedRun(i), loseHost(i), loseRun(i),
      prune(i), damage(i), fault(i), breakOwner, restart,
    }
  }

  val inv = and {
    not(reused),
    ever.subseteq(hs.union(js)),
  }

  run singletonHostTest =
    init.then(cutHost(1)).then(restart).then(create(1)).expect(result == "refused")

  run singletonRunTest =
    init.then(seedRun(1)).then(create(1)).expect(result == "refused")

  run uncertaintyTest =
    init.then(fault(1)).then(create(1)).expect(result == "refused")
      .then(restart).then(create(1)).expect(result == "created")

  run brokenOwnerTest =
    init.then(breakOwner).then(create(1)).expect(result == "refused")

  run crashTest =
    init.then(cutRun(1)).then(restart).then(create(1)).expect(result == "refused")

  run pruneTest =
    init.then(create(1)).then(prune(1)).then(create(1)).expect(result == "refused")

  run retryTest =
    init.then(create(1)).then(create(1)).expect(result == "refused")
      .then(loseHost(1)).then(create(1)).expect(result == "refused")

  run neighbourTest =
    init.then(create(1)).then(damage(1)).then(create(2)).expect(result == "created")
}
