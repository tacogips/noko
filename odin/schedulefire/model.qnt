// Quint model of the state between the ticks of one schedule
// (docs/migration/noko-schedules.md). The schedule matches every second and the
// model time starts at 0. Processes, files, locks and the routine store are
// outside it. odin/schedulefire/replay runs every state through the public
// production procedures.
//
// initIgnoreActive is the control: its admission sees no active run and must
// violate `safe`.
module schedules {
  type Inp = { op: str, policy: str, cap: int, now: int, room: bool, busy: bool, launches: bool }
  type St = {
    lastChecked: int, current: int, queue: List[int], queued: int, skipped: int, hasNext: bool,
    hasCurrent: bool, blocked: bool, policy: str, cap: int, now: int, active: int, act: str,
    second: int, ignoreActive: bool
  }

  var inp: Inp
  var st: St
  var fired: List[int] // settled seconds in order
  var startedOver: int // the largest number of runs active when a run started

  pure val POLICIES = Set("skip", "queue", "cancelRunning", "concurrent")

  pure val noInp: Inp = { op: "init", policy: "skip", cap: 0, now: 0, room: false, busy: false, launches: false }

  pure def fresh(policy: str, cap: int, ignore: bool): St = {
    lastChecked: -1, current: 0, queue: List(), queued: 0, skipped: 0, hasNext: true,
    hasCurrent: false, blocked: false, policy: policy, cap: cap, now: 0, active: 0, act: "none",
    second: 0, ignoreActive: ignore
  }

  // The cap the production spec keeps: queue defaults to one and is at most 16.
  pure def capOf(policy: str, cap: int): int =
    if (policy == "queue") {
      if (cap == 0) 1 else if (cap > 16) 16 else cap
    } else cap

  pure def promote(s: St): St =
    if (not(s.hasCurrent) and s.queue.length() > 0 and s.active == 0)
      { ...s, current: s.queue[0], hasCurrent: true, blocked: false,
        queue: s.queue.slice(1, s.queue.length()), queued: s.queued - 1 }
    else s

  pure def decisionOf(s: St): str = {
    val busy = if (s.ignoreActive) 0 else s.active + (if (s.hasCurrent) 1 else 0)
    if (s.policy == "concurrent") {
      if (s.cap != 0 and busy >= s.cap) "skip" else "start"
    }
    else if (busy == 0) "start"
    else if (s.policy == "cancelRunning") "start"
    else if (s.policy == "queue" and s.queue.length() < capOf(s.policy, s.cap)) "enqueue"
    else "skip"
  }

  pure def admit(s: St, second: int): St = {
    val decision = decisionOf(s)
    if (decision == "start")
      { ...s, skipped: if (s.hasCurrent) s.skipped + 1 else s.skipped,
        current: second, hasCurrent: true, blocked: false }
    else if (decision == "enqueue")
      { ...s, queue: s.queue.append(second), queued: s.queued + 1 }
    else { ...s, skipped: s.skipped + 1 }
  }

  pure def due(s: St): St =
    if (s.now > s.lastChecked) admit({ ...s, lastChecked: s.now }, s.now) else s

  pure def answer(s: St, room: bool): St =
    if (not(s.hasCurrent)) { ...s, act: "none", second: 0 }
    else if (s.blocked) { ...s, act: if (room) "fire" else "none", second: s.current }
    else if (s.policy == "cancelRunning" and s.active > 0) { ...s, act: "cancel", second: s.current }
    else { ...s, act: "fire", second: s.current }

  pure def tickOf(s: St, room: bool): St = answer(due(promote(s)), room)

  action init = all {
    inp' = noInp, st' = fresh("skip", 0, false), fired' = List(), startedOver' = 0
  }

  action initIgnoreActive = all {
    inp' = noInp, st' = fresh("skip", 0, true), fired' = List(), startedOver' = 0
  }

  // A new schedule.
  action configure(policy: str, cap: int): bool = all {
    st.act != "fire",
    inp' = { ...noInp, op: "configure", policy: policy, cap: cap },
    st' = fresh(policy, cap, st.ignoreActive),
    fired' = List(),
    startedOver' = 0
  }

  action pass(dt: int, room: bool): bool = all {
    st.act != "fire",
    inp' = { ...noInp, op: "pass", now: st.now + dt, room: room },
    st' = tickOf({ ...st, now: st.now + dt }, room),
    fired' = fired,
    startedOver' = startedOver
  }

  // The host handed the current second over. dt is the time the hand-over took.
  action settleOk(launches: bool, dt: int): bool = {
    val t = st.now + dt
    val cleared = { ...st, now: t, hasCurrent: false, blocked: false, current: 0,
      active: st.active + (if (launches) 1 else 0), act: "none", second: 0 }
    all {
      st.act == "fire",
      not(launches) or st.active < 4,
      inp' = { ...noInp, op: "settleOk", now: t, launches: launches },
      st' =
        if (st.policy == "skip" and t > st.lastChecked)
          { ...cleared, lastChecked: t, skipped: cleared.skipped + 1 }
        else cleared,
      fired' = fired.append(st.second),
      startedOver' = if (launches and st.active > startedOver) st.active else startedOver
    }
  }

  action settleBusy(dt: int): bool = all {
    st.act == "fire",
    inp' = { ...noInp, op: "settleBusy", now: st.now + dt, busy: true },
    st' = { ...st, now: st.now + dt, blocked: true, act: "none", second: 0 },
    fired' = fired,
    startedOver' = startedOver
  }

  // Another writer held the receipt log: the host does not call settle, so the
  // occurrence stays current and waits for no slot.
  action settleLocked(dt: int): bool = all {
    st.act == "fire",
    inp' = { ...noInp, op: "settleLocked", now: st.now + dt },
    st' = { ...st, now: st.now + dt, act: "none", second: 0 },
    fired' = fired,
    startedOver' = startedOver
  }

  action runEnds = all {
    st.act != "fire",
    st.active > 0,
    inp' = { ...noInp, op: "runEnds", now: st.now },
    st' = { ...st, active: st.active - 1, act: "none", second: 0 },
    fired' = fired,
    startedOver' = startedOver
  }

  action step = {
    nondet policy = POLICIES.oneOf()
    nondet cap = Set(0, 1, 2).oneOf()
    nondet dt = Set(-2, 0, 1, 3).oneOf()
    nondet took = Set(0, 2).oneOf()
    nondet room = Set(true, false).oneOf()
    nondet launches = Set(true, false).oneOf()
    any {
      configure(policy, cap),
      pass(dt, room),
      pass(1, true),
      settleOk(launches, took),
      settleBusy(took),
      settleLocked(took),
      runEnds
    }
  }

  val firedIncreases = fired.indices().forall(i => i == 0 or fired[i - 1] < fired[i])
  val overlapHeld =
    if (st.policy == "concurrent") st.cap == 0 or startedOver < st.cap
    else startedOver == 0
  val queueBounded =
    st.queued == st.queue.length() and
    st.queued <= (if (st.policy == "queue") capOf(st.policy, st.cap) else 0)
  val queueIncreases = st.queue.indices().forall(i => i == 0 or st.queue[i - 1] < st.queue[i])
  val decided =
    st.queue.indices().forall(i => st.queue[i] <= st.lastChecked) and
    (not(st.hasCurrent) or st.current <= st.lastChecked)

  val safe = and { firedIncreases, overlapHeld, queueBounded, queueIncreases, decided }

  run skip_run =
    init.then(configure("skip", 0)).then(pass(0, true)).then(settleOk(true, 0)).then(pass(1, true))
      .expect(and { st.act == "none", st.skipped == 1, st.active == 1, fired == List(0) })

  run skip_settle_run =
    init.then(configure("skip", 0)).then(pass(0, true)).then(settleOk(false, 2)).then(pass(0, true))
      .expect(and { st.act == "none", st.skipped == 1 })
      .then(pass(1, true))
      .expect(and { st.act == "fire", st.second == 3 })

  run queue_run =
    init.then(configure("queue", 2)).then(pass(0, true)).then(settleOk(true, 0)).then(pass(1, true))
      .then(pass(1, true)).then(runEnds).then(pass(1, true))
      .expect(and { st.act == "fire", st.second == 1, st.queue == List(2, 3), st.skipped == 0 })
      .then(settleOk(true, 0))
      .expect(fired == List(0, 1))

  run queue_full_run =
    init.then(configure("queue", 1)).then(pass(0, true)).then(settleOk(true, 0)).then(pass(1, true))
      .then(pass(1, true))
      .expect(and { st.queue == List(1), st.skipped == 1 })

  run cancel_run =
    init.then(configure("cancelRunning", 0)).then(pass(0, true)).then(settleOk(true, 0)).then(pass(1, true))
      .expect(and { st.act == "cancel", st.second == 1 })
      .then(pass(0, true))
      .expect(st.act == "cancel")
      .then(runEnds).then(pass(0, true))
      .expect(and { st.act == "fire", st.second == 1 })
      .then(settleOk(true, 0))
      .expect(and { fired == List(0, 1), startedOver == 0 })

  run concurrent_cap_run =
    init.then(configure("concurrent", 2)).then(pass(0, true)).then(settleOk(true, 0)).then(pass(1, true))
      .then(settleOk(true, 0)).then(pass(1, true))
      .expect(and { st.act == "none", st.skipped == 1, st.active == 2, startedOver == 1 })

  run busy_run =
    init.then(configure("concurrent", 0)).then(pass(0, true)).then(settleBusy(0)).then(pass(0, false))
      .expect(st.act == "none")
      .then(pass(0, true))
      .expect(and { st.act == "fire", st.second == 0 })
      .then(settleBusy(0)).then(pass(1, false))
      .expect(and { st.act == "fire", st.second == 1, st.skipped == 1 })

  // A retry after a held log needs no free slot, unlike busy_run.
  run lock_run =
    init.then(configure("skip", 0)).then(pass(0, true)).then(settleLocked(0))
      .expect(and { st.hasCurrent, not(st.blocked), st.skipped == 0, fired == List() })
      .then(pass(1, false))
      .expect(and { st.act == "fire", st.second == 0, not(st.blocked), st.skipped == 1 })
      .then(settleOk(false, 0))
      .expect(and { fired == List(0), st.skipped == 1 })

  run collapse_run =
    init.then(configure("skip", 0)).then(pass(0, true)).then(settleOk(false, 0)).then(pass(3, true))
      .expect(and { st.act == "fire", st.second == 3, st.skipped == 0 })

  run clock_back_run =
    init.then(configure("skip", 0)).then(pass(0, true)).then(settleOk(false, 0)).then(pass(-2, true))
      .expect(st.act == "none")
      .then(pass(0, true))
      .expect(st.act == "none")
      .then(pass(3, true))
      .expect(and { st.act == "fire", st.second == 1 })
}
