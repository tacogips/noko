// -*- mode: Bluespec; -*-
// Number choice of odin/runhome `reserve`: two processes scan the run folders,
// pick one above the greatest and make it with a create that fails when the
// number exists. The models do not prove the Odin code; process races and built
// mutants bind the behavior to it.

module reserve_core {
  const SHARED: bool

  val PROCS = Set(0, 1)
  val NUMBERS = 1.to(4)

  var dirs: Set[int]
  var previous: Set[int]
  var owner: int -> int
  var recorded: Set[int]
  var by: int -> int
  var pc: int -> str
  var pick: int -> int

  pure def highest(s: Set[int]): int = s.fold(0, (a, b) => if (a > b) a else b)

  action init = all {
    dirs' = Set(),
    previous' = Set(),
    owner' = Map(),
    recorded' = Set(),
    by' = Map(),
    pc' = PROCS.mapBy(_ => "idle"),
    pick' = PROCS.mapBy(_ => 0),
  }

  action scan(p: int): bool = all {
    pc.get(p) == "idle",
    highest(dirs) < 4,
    pick' = pick.set(p, highest(dirs) + 1),
    pc' = pc.set(p, "scanned"),
    previous' = dirs,
    dirs' = dirs,
    owner' = owner,
    recorded' = recorded,
    by' = by,
  }

  action make(p: int): bool = all {
    pc.get(p) == "scanned",
    val n = pick.get(p)
    val free = not(dirs.contains(n))
    val won = free or SHARED
    all {
      previous' = dirs,
      dirs' = if (won) dirs.union(Set(n)) else dirs,
      owner' = if (won) owner.put(n, p) else owner,
      pc' = pc.set(p, if (won) "owns" else "idle"),
      pick' = pick,
      recorded' = recorded,
      by' = by,
    },
  }

  action record(p: int): bool = all {
    pc.get(p) == "owns",
    recorded' = recorded.union(Set(pick.get(p))),
    by' = by.put(pick.get(p), p),
    pc' = pc.set(p, "done"),
    previous' = dirs,
    dirs' = dirs,
    owner' = owner,
    pick' = pick,
  }

  action crash(p: int): bool = all {
    pc.get(p) != "crashed",
    pc' = pc.set(p, "crashed"),
    previous' = dirs,
    dirs' = dirs,
    owner' = owner,
    recorded' = recorded,
    by' = by,
    pick' = pick,
  }

  action step = any {
    nondet p = PROCS.oneOf()
    any { scan(p), make(p), record(p), crash(p) },
  }

  val inv = and {
    PROCS.forall(p => PROCS.forall(q => (p != q
      and (pc.get(p) == "owns" or pc.get(p) == "done")
      and (pc.get(q) == "owns" or pc.get(q) == "done")) implies pick.get(p) != pick.get(q))),
    recorded.subseteq(dirs),
    recorded.forall(n => by.get(n) == owner.get(n)),
    previous.subseteq(dirs),
  }
}

module reserve {
  import reserve_core(SHARED = false).* from "./reserve"
}

// Making an existing number succeeds here, so the invariant must fail.
module reserve_shared {
  import reserve_core(SHARED = true).* from "./reserve"
}
