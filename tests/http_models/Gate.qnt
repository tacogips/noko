// The launch gate of odin/publicturns against the one trust slot of the
// provider transport (docs/migration/noko-http-models.md). Two turns interleave.
// obs records the last gate decision, so the witnesses replay through the
// production gate_try and gate_release. Its strings match the Odin replay.
module Gate {
  // All five stay false. The check turns each on in a private copy and requires
  // the invariant safe to fail.
  pure val NO_GATE = false
  pure val RELEASE_UNCHECKED = false
  pure val KEEP_ON_LEAVE = false
  pure val EARLY_LEAVE = false
  pure val TRY_AFTER_STOP = false

  type Obs = { kind: str, id: str, out: str, holder: str }

  pure val NONE: Obs = { kind: "none", id: "0", out: "false", holder: "0" }
  pure val TURNS = Set(1, 2)

  var holder: int // 0 free, else the turn that holds the gate
  var slot: int // 0 free, 1 or 2 used by that turn, 3 kept by the supervisor
  var phase: int -> str
  var posts: int -> int
  var stopped: int -> bool
  var obs: Obs

  pure def idName(n: int): str = if (n == 1) "1" else if (n == 2) "2" else "0"
  pure def flag(b: bool): str = if (b) "true" else "false"

  action init = all {
    holder' = 0,
    slot' = 0,
    phase' = TURNS.mapBy(i => "idle"),
    posts' = TURNS.mapBy(i => 0),
    stopped' = TURNS.mapBy(i => false),
    obs' = NONE,
  }

  action ask(i: int): bool = all {
    phase.get(i) == "idle",
    phase' = phase.set(i, "waiting"),
    obs' = NONE, holder' = holder, slot' = slot, posts' = posts, stopped' = stopped,
  }

  // gate_try: takes the gate only when it is free. A failed try changes nothing.
  // gate_wait checks its stop sources first, so a stopped waiter never tries.
  action tryGate(i: int): bool = {
    val won = holder == 0 or NO_GATE
    val next = if (won) i else holder
    all {
      phase.get(i) == "waiting",
      or { not(stopped.get(i)), TRY_AFTER_STOP },
      holder' = next,
      phase' = if (won) phase.set(i, "held") else phase,
      obs' = { kind: "try", id: idName(i), out: flag(won), holder: idName(next) },
      slot' = slot, posts' = posts, stopped' = stopped,
    }
  }

  action reserve(i: int): bool = all {
    phase.get(i) == "held",
    slot == 0,
    slot' = i,
    phase' = phase.set(i, "reserved"),
    obs' = NONE, holder' = holder, posts' = posts, stopped' = stopped,
  }

  // open, reserve or validation failed. A failed launch may miss its drain.
  action refuseWith(i: int, next: int): bool = all {
    phase.get(i) == "held",
    phase' = phase.set(i, "leaving"),
    slot' = next,
    obs' = NONE, holder' = holder, posts' = posts, stopped' = stopped,
  }
  action refuse(i: int): bool = refuseWith(i, slot)
  action refuseMiss(i: int): bool = all { slot == 0, refuseWith(i, 3) }

  // A successful dial proves the slot free, then turn_dial gives the gate back.
  action dialOk(i: int): bool = {
    val won = holder == i
    val next = if (won) 0 else holder
    all {
      phase.get(i) == "reserved",
      slot' = 0,
      holder' = next,
      phase' = phase.set(i, "dialed"),
      obs' = { kind: "release", id: idName(i), out: flag(won), holder: idName(next) },
      posts' = posts, stopped' = stopped,
    }
  }

  // The worst case of the early returns: the slot and the gate stay.
  action dialFail(i: int): bool = all {
    phase.get(i) == "reserved",
    phase' = phase.set(i, "failed"),
    holder' = if (EARLY_LEAVE) 0 else holder,
    obs' = NONE, slot' = slot, posts' = posts, stopped' = stopped,
  }

  // release and supervise: the slot becomes free, or stays with the supervisor.
  action dropWith(i: int, next: int): bool = all {
    or { phase.get(i) == "reserved", phase.get(i) == "failed" },
    phase' = phase.set(i, "leaving"),
    slot' = next,
    obs' = NONE, holder' = holder, posts' = posts, stopped' = stopped,
  }
  action drop(i: int): bool = dropWith(i, if (slot == i) 0 else slot)
  action dropMiss(i: int): bool = all { slot == i, dropWith(i, 3) }

  // The deferred turn_leave of perform_ops.
  action leave(i: int): bool = {
    val won = holder == i
    val next = if (won and not(KEEP_ON_LEAVE)) 0 else holder
    all {
      phase.get(i) == "leaving",
      holder' = next,
      phase' = phase.set(i, "done"),
      obs' = if (KEEP_ON_LEAVE) NONE else { kind: "release", id: idName(i), out: flag(won), holder: idName(next) },
      slot' = slot, posts' = posts, stopped' = stopped,
    }
  }

  action post(i: int): bool = all {
    phase.get(i) == "dialed",
    posts.get(i) == 0,
    posts' = posts.set(i, 1),
    obs' = NONE, holder' = holder, slot' = slot, phase' = phase, stopped' = stopped,
  }

  action finish(i: int): bool = all {
    phase.get(i) == "dialed",
    phase' = phase.set(i, "done"),
    obs' = NONE, holder' = holder, slot' = slot, posts' = posts, stopped' = stopped,
  }

  // A stopped waiting turn leaves without ever holding the gate. The decision is
  // observed, with the holder it left unchanged.
  action abandon(i: int): bool = all {
    phase.get(i) == "waiting",
    stopped.get(i),
    phase' = phase.set(i, "done"),
    obs' = { kind: "stopped", id: idName(i), out: "false", holder: idName(holder) },
    holder' = holder, slot' = slot, posts' = posts, stopped' = stopped,
  }

  action stop(i: int): bool = all {
    stopped' = stopped.set(i, true),
    obs' = NONE, holder' = holder, slot' = slot, posts' = posts, phase' = phase,
  }

  action reap = all {
    slot == 3,
    slot' = 0,
    obs' = NONE, holder' = holder, posts' = posts, phase' = phase, stopped' = stopped,
  }

  // A second release by a turn that no longer holds the gate.
  action lateRelease(i: int): bool = {
    val won = holder == i or RELEASE_UNCHECKED
    val next = if (won) 0 else holder
    all {
      or { phase.get(i) == "dialed", phase.get(i) == "done" },
      holder' = next,
      obs' = { kind: "release", id: idName(i), out: flag(won), holder: idName(next) },
      slot' = slot, posts' = posts, phase' = phase, stopped' = stopped,
    }
  }

  action step = {
    nondet i = oneOf(TURNS)
    any {
      ask(i), tryGate(i), reserve(i), refuse(i), refuseMiss(i), dialOk(i), dialFail(i),
      drop(i), dropMiss(i),
      leave(i), post(i), finish(i), abandon(i), stop(i), reap, lateRelease(i),
    }
  }

  val safe = and {
    (slot == 1 or slot == 2) implies holder == slot,
    TURNS.forall(i => (holder == i) iff Set("held", "reserved", "failed", "leaving").contains(phase.get(i))),
    TURNS.forall(i => posts.get(i) <= 1),
    // No claim by a turn that was already stopped. A stop after a claim is legal.
    TURNS.forall(i => not(and {
      obs.kind == "try", obs.id == idName(i), obs.out == "true", stopped.get(i),
    })),
    TURNS.forall(i => posts.get(i) == 1 implies Set("dialed", "done").contains(phase.get(i))),
  }

  // Turn 2 waits while turn 1 dials, then dials while turn 1 still reads.
  run both_run = init.then(ask(1)).then(tryGate(1)).then(ask(2)).then(tryGate(2))
    .then(reserve(1)).then(dialOk(1)).then(tryGate(2)).then(reserve(2)).then(dialOk(2))
    .then(post(1)).then(post(2)).then(finish(1)).then(finish(2))

  run stop_wait_run = init.then(ask(1)).then(tryGate(1)).then(ask(2)).then(tryGate(2))
    .then(stop(2)).then(abandon(2)).then(reserve(1)).then(dialOk(1)).then(post(1))

  // A stop seen while the gate is free: the turn still never claims it.
  run stop_free_run = init.then(ask(1)).then(stop(1)).then(abandon(1))

  run dial_fail_run = init.then(ask(1)).then(tryGate(1)).then(ask(2))
    .then(reserve(1)).then(dialFail(1)).then(tryGate(2)).then(drop(1)).then(tryGate(2))
    .then(leave(1)).then(tryGate(2)).then(reserve(2)).then(dialOk(2))

  // The drain is missed: turn 2 takes the gate and is refused until a reap.
  run retained_run = init.then(ask(1)).then(tryGate(1)).then(ask(2))
    .then(reserve(1)).then(dialFail(1)).then(dropMiss(1)).then(leave(1)).then(tryGate(2))
    .then(refuse(2)).then(leave(2)).then(reap)

  // A request refused before the dial misses its drop: turn 2 waits until turn 1
  // supervised and left, then is refused while the slot is still retained.
  run unreserve_miss_run = init.then(ask(1)).then(tryGate(1)).then(ask(2))
    .then(reserve(1)).then(dropMiss(1)).then(tryGate(2)).then(leave(1)).then(tryGate(2))
    .then(refuse(2)).then(leave(2)).then(reap)

  run late_release_run = init.then(ask(1)).then(tryGate(1)).then(reserve(1)).then(dialOk(1))
    .then(ask(2)).then(tryGate(2)).then(lateRelease(1)).then(reserve(2)).then(dialOk(2))
}
