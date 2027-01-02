// Finite model of the local worker pool. Owner 1 holds the pool, generations
// end at 2 and there are four slots. The decisions are stated independently of
// production. tests/worker_settings/replay decodes `inp` and compares every
// field of `s` and `out`. `on` and `width` are the production `enabled` and
// `count`, whose names Quint reserves or shadows.
module workers {
  type State = {
    on: bool,
    width: int,
    phase: str,
    generation: int,
    slots: List[str],
    queued: bool,
    claim: int,
    completed: bool,
    result: int,
    failure: str,
  }
  type Input = {
    op: str,
    owner: int,
    grant: bool,
    on: bool,
    width: int,
    generation: int,
    slot: int,
    result: int,
  }
  type Outcome = { code: str, spawn: bool, enqueue: bool, cancel: bool }
  type View = { owned: int, live: int, queued: int, busy: int, completed: int }
  type Decision = { after: State, outcome: Outcome }

  var s: State
  var prior: State
  var inp: Input
  var out: Outcome
  var view: View

  pure val ceiling = 2
  pure val slotIds = Set(0, 1, 2, 3)
  pure val calls = Set("read", "write", "start", "stop")
  pure val acks = Set("spawned", "spawnFailed", "ready", "readyTimeout", "claim", "complete", "exit", "joined")

  pure val fresh: State = {
    on: false, width: 1, phase: "stopped", generation: 0, slots: ["free", "free", "free", "free"],
    queued: false, claim: 0, completed: false, result: 0, failure: "none",
  }
  pure val quiet: Outcome = { code: "ok", spawn: false, enqueue: false, cancel: false }
  pure val noInput: Input = {
    op: "init", owner: 0, grant: false, on: false, width: 0, generation: 0, slot: 0, result: 0,
  }

  pure def total(width: int): int = (width * (width + 1)) / 2
  pure def owned(st: State): int = slotIds.filter(i => st.slots[i] != "free").size()
  pure def live(st: State): int = slotIds.filter(i => st.slots[i] == "ready").size()
  pure def allAre(st: State, want: str): bool = slotIds.filter(i => i < st.width).forall(i => st.slots[i] == want)
  pure def observe(st: State): View = {
    owned: owned(st),
    live: live(st),
    queued: if (st.queued) 1 else 0,
    busy: if (st.claim != 0) 1 else 0,
    completed: if (st.completed) 1 else 0,
  }

  pure def refuse(st: State, code: str): Decision = { after: st, outcome: quiet.with("code", code) }
  pure def accept(st: State): Decision = { after: st, outcome: quiet }

  pure def halted(st: State, why: str): State = {
    val marked = st.with("queued", false).with("phase", "stopping")
      .with("failure", if (why != "none") why else st.failure)
    if (allAre(marked, "free")) marked.with("claim", 0).with("phase", "stopped") else marked
  }

  pure def rollback(st: State, why: str): Decision =
    { after: halted(st, why), outcome: quiet.with("cancel", true) }

  pure def withSlot(st: State, slot: int, value: str): State = st.with("slots", st.slots.replaceAt(slot, value))

  pure def starting(st: State): Decision =
    if (st.phase == "starting") refuse(st, "pending")
    else if (st.phase == "running") accept(st)
    else if (st.phase == "stopping" or not(st.on)) refuse(st, "conflict")
    else if (st.generation >= ceiling) refuse(st, "unavailable")
    else {
      after: st.with("generation", st.generation + 1).with("phase", "starting").with("queued", false)
        .with("completed", false).with("claim", 0).with("result", 0).with("failure", "none"),
      outcome: quiet.with("code", "pending").with("spawn", true),
    }

  pure def stopping(st: State): Decision =
    if (st.phase == "stopped") accept(st)
    else if (st.phase == "stopping") refuse(st, "pending")
    else {
      val after = halted(st, "none")
      { after: after, outcome: quiet.with("cancel", true).with("code", if (after.phase == "stopped") "ok" else "pending") }
    }

  pure def decide(st: State, e: Input): Decision = {
    val inside = e.slot < st.width
    val held = if (inside) st.slots[e.slot] else "none"
    if (calls.contains(e.op) and (e.owner != 1 or (e.op != "read" and not(e.grant)))) refuse(st, "forbidden")
    else if (acks.contains(e.op) and (e.owner != 1 or e.generation != st.generation or st.phase == "stopped"))
      refuse(st, "stale")
    else if (e.op == "read") accept(st)
    else if (e.op == "write") {
      if (e.width < 1 or e.width > 4) refuse(st, "invalid")
      else if (st.phase != "stopped" or owned(st) != 0) refuse(st, "conflict")
      else accept(st.with("on", e.on).with("width", e.width))
    }
    else if (e.op == "start") starting(st)
    else if (e.op == "stop" or e.op == "shutdown") stopping(st)
    else if (e.op == "spawned") {
      if (st.phase != "starting" or held != "free" or owned(st) >= st.width) refuse(st, "stale")
      else accept(withSlot(st, e.slot, "spawned"))
    }
    else if (e.op == "spawnFailed") {
      if (st.phase != "starting") refuse(st, "stale") else rollback(st, "spawn_failed")
    }
    else if (e.op == "ready") {
      if (st.phase != "starting" or held != "spawned") refuse(st, "stale")
      else {
        val marked = withSlot(st, e.slot, "ready")
        if (allAre(marked, "ready"))
          { after: marked.with("phase", "running").with("queued", true), outcome: quiet.with("enqueue", true) }
        else accept(marked)
      }
    }
    else if (e.op == "readyTimeout") {
      if (st.phase != "starting") refuse(st, "stale") else rollback(st, "ready_timeout")
    }
    else if (e.op == "claim") {
      if (st.phase != "running" or held != "ready" or not(st.queued)) refuse(st, "stale")
      else accept(st.with("queued", false).with("claim", e.slot + 1))
    }
    else if (e.op == "complete") {
      if (held != "ready" or st.claim != e.slot + 1) refuse(st, "stale")
      else if (e.result != total(st.width)) refuse(st, "invalid")
      else accept(st.with("claim", 0).with("completed", true).with("result", e.result))
    }
    else if (e.op == "exit") {
      if (held != "spawned" and held != "ready") refuse(st, "stale")
      else {
        val retired = if (st.claim == e.slot + 1) st.with("claim", 0) else st
        val gone = withSlot(retired, e.slot, "exited")
        if (gone.phase != "stopping") rollback(gone, "unexpected_exit") else accept(gone)
      }
    }
    else if (e.op == "joined") {
      if (held != "exited") refuse(st, "stale")
      else {
        val freed = withSlot(st, e.slot, "free")
        if (freed.phase == "stopping" and allAre(freed, "free")) accept(freed.with("phase", "stopped"))
        else accept(freed)
      }
    }
    else refuse(st, "stale")
  }

  action init: bool = all {
    s' = fresh,
    prior' = fresh,
    inp' = noInput,
    out' = quiet,
    view' = observe(fresh),
  }

  action send(e: Input): bool = {
    val decision = decide(s, e)
    all {
      s' = decision.after,
      prior' = s,
      inp' = e,
      out' = decision.outcome,
      view' = observe(decision.after),
    }
  }

  // Calls by the owner holding the write grant.
  action invoke(op: str): bool = send(noInput.with("op", op).with("owner", 1).with("grant", true))
  action configure(on: bool, width: int): bool =
    send(noInput.with("op", "write").with("owner", 1).with("grant", true).with("on", on).with("width", width))
  action ungranted(op: str): bool = send(noInput.with("op", op).with("owner", 1))
  action foreign(op: str): bool = send(noInput.with("op", op).with("owner", 2).with("grant", true))
  // Acknowledgements for the current generation.
  action ack(op: str, slot: int): bool =
    send(noInput.with("op", op).with("owner", 1).with("generation", s.generation).with("slot", slot))
  action lateAck(op: str, slot: int): bool =
    send(noInput.with("op", op).with("owner", 1).with("generation", s.generation - 1).with("slot", slot))
  action publish(slot: int, value: int): bool =
    send(noInput.with("op", "complete").with("owner", 1).with("generation", s.generation).with("slot", slot)
      .with("result", value))
  action finish(slot: int): bool = publish(slot, total(s.width))

  action step = {
    nondet op = calls.union(acks).union(Set("shutdown")).oneOf()
    nondet owner = Set(1, 1, 2).oneOf()
    nondet grant = Set(true, false).oneOf()
    nondet on = Set(true, false).oneOf()
    nondet width = Set(0, 1, 2, 3, 4, 5).oneOf()
    nondet slot = Set(0, 1, 2, 3, 4).oneOf()
    nondet behind = Set(0, 1).oneOf()
    nondet right = Set(true, false).oneOf()
    any {
      send({
        op: op, owner: owner, grant: grant, on: on, width: width,
        generation: s.generation - behind, slot: slot, result: if (right) total(s.width) else 0,
      }),
      configure(true, 1),
      configure(true, 2),
      invoke("start"),
      invoke("stop"),
      ack("spawned", slot),
      ack("ready", slot),
      ack("claim", slot),
      finish(slot),
      ack("exit", slot),
      ack("joined", slot),
    }
  }

  val bounded = and {
    0 <= view.busy,
    view.busy <= view.live,
    view.live <= view.owned,
    view.owned <= s.width,
    s.width <= 4,
    view.queued + view.busy + view.completed <= 1,
    s.generation <= ceiling,
  }
  val runningReady = s.phase == "running" implies view.live == s.width
  val stoppedOwnsNothing = s.phase == "stopped" implies view.owned == 0
  val refusalPreserves = (out.code != "ok" and out.code != "pending") implies s == prior
  val safe = bounded and runningReady and stoppedOwnsNothing and refusalPreserves

  run capacity_run =
    init
      .then(configure(true, 4))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("spawned", 1))
      .then(ack("spawned", 2))
      .then(ack("spawned", 3))
      .expect(view.owned == 4 and view.live == 0)
      .then(ack("spawned", 4))
      .expect(out.code == "stale")
      .then(ack("ready", 0))
      .expect(s.phase == "starting")
      .then(ack("ready", 1))
      .then(ack("ready", 2))
      .then(ack("ready", 3))
      .expect(s.phase == "running" and view.live == 4 and view.queued == 1)
      .then(ack("claim", 2))
      .then(finish(2))
      .expect(s.result == 10 and view.completed == 1)
      .then(invoke("stop"))
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .then(ack("exit", 1))
      .then(ack("joined", 1))
      .then(ack("exit", 2))
      .then(ack("joined", 2))
      .then(ack("exit", 3))
      .then(ack("joined", 3))
      .expect(s.phase == "stopped" and view.owned == 0 and s.result == 10)

  run denial_run =
    init
      .then(ungranted("write"))
      .expect(out.code == "forbidden")
      .then(invoke("start"))
      .expect(out.code == "conflict")
      .then(configure(true, 2))
      .then(ungranted("start"))
      .expect(out.code == "forbidden" and s.phase == "stopped")
      .then(foreign("start"))
      .expect(out.code == "forbidden")
      .then(foreign("read"))
      .expect(out.code == "forbidden")
      .then(ungranted("read"))
      .expect(out.code == "ok")
      .then(configure(true, 5))
      .expect(out.code == "invalid" and s.width == 2)

  run duplicate_run =
    init
      .then(configure(true, 1))
      .then(invoke("start"))
      .then(invoke("start"))
      .expect(out.code == "pending" and not(out.spawn))
      .then(ack("spawned", 0))
      .then(ack("ready", 0))
      .then(ack("ready", 0))
      .expect(out.code == "stale")
      .then(invoke("start"))
      .expect(out.code == "ok" and s.generation == 1 and view.queued == 1)
      .then(ack("claim", 0))
      .then(ack("claim", 0))
      .expect(out.code == "stale")
      .then(publish(0, 7))
      .expect(out.code == "invalid" and view.busy == 1)
      .then(finish(0))
      .then(finish(0))
      .expect(out.code == "stale" and s.result == 1)
      .then(invoke("stop"))
      .then(invoke("stop"))
      .expect(out.code == "pending")
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .then(ack("joined", 0))
      .expect(out.code == "stale")
      .then(invoke("stop"))
      .expect(out.code == "ok")

  run busyEdit_run =
    init
      .then(configure(true, 1))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("ready", 0))
      .then(ack("claim", 0))
      .then(configure(true, 3))
      .expect(out.code == "conflict" and s.width == 1 and view.busy == 1)
      .then(finish(0))
      .then(configure(false, 1))
      .expect(out.code == "conflict" and s.on)

  run interrupted_run =
    init
      .then(configure(true, 2))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("spawned", 1))
      .then(ack("ready", 0))
      .then(invoke("stop"))
      .expect(s.phase == "stopping" and out.cancel)
      .then(ack("ready", 1))
      .expect(out.code == "stale")
      .then(invoke("start"))
      .expect(out.code == "conflict")
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .expect(s.phase == "stopping")
      .then(ack("exit", 1))
      .then(ack("joined", 1))
      .expect(s.phase == "stopped" and s.failure == "none")

  run partial_run =
    init
      .then(configure(true, 3))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("spawnFailed", 0))
      .expect(s.phase == "stopping" and s.failure == "spawn_failed")
      .then(ack("spawned", 1))
      .expect(out.code == "stale")
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .expect(s.phase == "stopped" and s.failure == "spawn_failed")
      .then(invoke("start"))
      .expect(s.generation == 2 and s.failure == "none")
      .then(ack("spawnFailed", 0))
      .expect(s.phase == "stopped")

  run timeout_run =
    init
      .then(configure(true, 2))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("spawned", 1))
      .then(ack("ready", 0))
      .then(ack("readyTimeout", 0))
      .expect(s.phase == "stopping" and s.failure == "ready_timeout")
      .then(ack("ready", 1))
      .expect(out.code == "stale" and view.live == 1)

  run crash_run =
    init
      .then(configure(true, 2))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("spawned", 1))
      .then(ack("ready", 0))
      .then(ack("ready", 1))
      .then(ack("claim", 0))
      .then(ack("exit", 0))
      .expect(s.phase == "stopping" and view.busy == 0 and view.live == 1 and s.failure == "unexpected_exit")
      .then(finish(0))
      .expect(out.code == "stale" and view.completed == 0)

  run drain_run =
    init
      .then(configure(true, 1))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(ack("ready", 0))
      .then(ack("claim", 0))
      .then(invoke("stop"))
      .expect(view.busy == 1)
      .then(finish(0))
      .expect(out.code == "ok" and s.result == 1)
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .expect(s.phase == "stopped")

  run restart_run =
    init
      .then(configure(true, 1))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(invoke("stop"))
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .then(invoke("start"))
      .then(ack("spawned", 0))
      .then(lateAck("ready", 0))
      .expect(out.code == "stale" and view.live == 0 and s.generation == 2)
      .then(invoke("stop"))
      .then(ack("exit", 0))
      .then(ack("joined", 0))
      .then(invoke("start"))
      .expect(out.code == "unavailable" and s.phase == "stopped")
}
