module model {
  // Independent statement of the RC5 transition relation. `s` is the state,
  // `inp` the complete input and `res` the result, so the Odin replay drives
  // production from the decoded inputs alone. Times are milliseconds.
  type State = {
    phase: str, effect: str, stop: str, limit: int, spent: int, ticket: int,
    gen: int, epoch: int, budget: int, startWall: int, startMono: int, expiry: int,
    lastWall: int, lastMono: int, debit: int, backoff: int, maxRa: int, due: int,
    seen: str, seenApplied: int, seenRetry: str, seenRetryMs: int, seenMono: int,
    conflicted: bool, applied: int, joined: bool, accepted: bool
  }
  type Inp = {
    op: str, wall: int, mono: int, epoch: int, ok: bool, canc: bool, gen: int, ord: int,
    lim: int, budget: int, parent: int, maxb: int, backoff: int, maxra: int,
    kind: str, applied: int, retry: str, ra: int, clean: bool, hist: bool, cc: bool
  }
  type Out = { x: State, r: str }

  var s: State
  var inp: Inp
  var res: str

  pure val PARTS = 2
  pure val WALL0 = 10000
  pure val MONO0 = 500

  pure val EMPTY: State = {
    phase: "empty", effect: "not_dispatched", stop: "none", limit: 0, spent: 0, ticket: 0,
    gen: 0, epoch: 0, budget: 0, startWall: 0, startMono: 0, expiry: 0,
    lastWall: 0, lastMono: 0, debit: 0, backoff: 0, maxRa: 0, due: 0,
    seen: "none", seenApplied: 0, seenRetry: "absent", seenRetryMs: 0, seenMono: 0,
    conflicted: false, applied: 0, joined: false, accepted: false
  }
  pure val NONE: Inp = {
    op: "init", wall: 0, mono: 0, epoch: 0, ok: false, canc: false, gen: 0, ord: 0,
    lim: 0, budget: 0, parent: 0, maxb: 0, backoff: 0, maxra: 0,
    kind: "none", applied: 0, retry: "absent", ra: 0, clean: false, hist: false, cc: false
  }

  pure def imax(a: int, b: int): int = if (a > b) a else b
  pure def imin(a: int, b: int): int = if (a < b) a else b

  pure def remaining(x: State): int =
    if (x.debit >= x.budget or x.lastWall >= x.expiry) 0
    else imin(x.budget - x.debit, x.expiry - x.lastWall)

  pure def residual(x: State): int =
    if (x.phase != "queued" or x.due <= x.lastMono) 0 else x.due - x.lastMono

  pure def latch(x: State, cause: str): State =
    if (x.stop != "none") x
    else { ...x, stop: cause, ticket: 0, phase: if (x.phase == "queued") "closed" else x.phase }

  pure def advance(x: State, e: Inp): State =
    val debit = imax(x.debit, imax(e.mono - x.startMono, e.wall - x.startWall))
    val y = { ...x, lastMono: e.mono, lastWall: e.wall, debit: debit }
    if (debit >= x.budget or e.wall >= x.expiry) latch(y, "expired")
    else if (residual(y) > 0 and residual(y) >= remaining(y)) latch(y, "delay_does_not_fit")
    else y

  pure def live(x: State, e: Inp): State =
    if (x.stop != "none" or x.phase == "closed") x
    else if (e.canc) latch(x, "cancelled")
    else if (not(e.ok)) latch(x, "clock_lost")
    else if (e.epoch != x.epoch) latch(x, "epoch_changed")
    else if (e.mono < x.lastMono or e.wall < x.lastWall) latch(x, "clock_regressed")
    else advance(x, e)

  pure def admit(x: State, e: Inp): Out =
    if (x.phase != "empty") { x: x, r: "stale" }
    else if (e.canc or not(e.ok) or e.gen == 0 or e.lim == 0 or e.lim > 8 or e.budget == 0 or
             e.parent == 0 or e.maxb == 0 or e.backoff > e.maxb or e.maxra > e.maxb)
      { x: x, r: "invalid" }
    else
      val b = imin(e.budget, imin(e.parent, e.maxb))
      { x: { ...EMPTY, phase: "queued", limit: e.lim, ticket: 1, gen: e.gen, epoch: e.epoch,
             budget: b, startWall: e.wall, startMono: e.mono, expiry: e.wall + b,
             lastWall: e.wall, lastMono: e.mono, backoff: e.backoff, maxRa: e.maxra,
             due: e.mono, joined: true },
        r: "ok" }

  pure def negative(c: State): State =
    if (c.applied != 0) { ...c, effect: "unknown" }
    else
      val n = { ...c, effect: "not_applied" }
      val delay = if (n.seenRetry == "value") imax(n.backoff, n.seenRetryMs) else n.backoff
      val due = n.seenMono + delay
      val wait = if (due > n.lastMono) due - n.lastMono else 0
      if (n.stop != "none") n
      else if (n.seen == "permanent") latch(n, "rejected")
      else if (n.spent >= n.limit) latch(n, "attempts_exhausted")
      else if (n.seenRetry == "malformed" or (n.seenRetry == "value" and n.seenRetryMs > n.maxRa))
        latch(n, "bad_retry_after")
      else if (wait >= remaining(n)) latch(n, "delay_does_not_fit")
      else { ...n, phase: "queued", ticket: n.spent + 1, due: due }

  pure def settle(x: State): State =
    val c = { ...x, joined: true, phase: "closed" }
    if (c.conflicted) { ...c, effect: "unknown" }
    else if (c.seen == "success")
      if (c.applied == PARTS and c.seenApplied == PARTS)
        { ...c, effect: "applied", accepted: c.stop == "none" }
      else { ...c, effect: "unknown" }
    else if (c.seen == "transient" or c.seen == "permanent") negative(c)
    else { ...c, effect: "unknown" }

  pure def reopen(x: State, e: Inp): Out =
    if (e.gen <= x.gen) { x: x, r: "stale" }
    else
      val g = { ...x, gen: e.gen }
      if (g.phase == "dispatched")
        { x: { ...live(g, e), phase: "closed", effect: "unknown", joined: false }, r: "ok" }
      else if (g.phase == "queued")
        if (e.canc) { x: latch(g, "cancelled"), r: "ok" }
        else if (not(e.hist)) { x: latch(g, "clock_lost"), r: "ok" }
        else if (not(e.cc)) { x: latch(g, "cancel_source_lost"), r: "ok" }
        else { x: live(g, e), r: "ok" }
      else { x: g, r: "ok" }

  pure def check(x: State, e: Inp): Out =
    if (x.phase == "closed") { x: x, r: "ignored" }
    else
      val y = live(x, e)
      { x: y, r: if (y.stop == "none") "ok" else "stopped" }

  pure def dispatch(x: State, e: Inp): Out =
    if (x.phase != "queued" or e.ord != x.ticket or e.ord != x.spent + 1 or x.spent >= x.limit)
      { x: x, r: "stale" }
    else
      val y = live(x, e)
      if (y.stop != "none") { x: y, r: "stopped" }
      else if (y.lastMono < y.due) { x: y, r: "waiting" }
      else
        { x: { ...y, spent: y.spent + 1, ticket: 0, phase: "dispatched", effect: "pending",
               joined: false, seen: "none", seenApplied: 0, seenRetry: "absent", seenRetryMs: 0,
               seenMono: 0, conflicted: false },
          r: "ok" }

  pure def observe(x: State, e: Inp): Out =
    if (x.phase != "dispatched" or e.ord != x.spent or e.kind == "none") { x: x, r: "stale" }
    else
      val y = { ...x, applied: imax(x.applied, e.applied) }
      val ms = if (e.retry == "value") e.ra else 0
      if (x.seen == "none")
        { x: live({ ...y, seen: e.kind, seenApplied: e.applied, seenRetry: e.retry,
                    seenRetryMs: ms, seenMono: e.mono }, e), r: "ok" }
      else if (x.seen != e.kind or x.seenApplied != e.applied or x.seenRetry != e.retry or
               x.seenRetryMs != ms)
        { x: live({ ...y, conflicted: true }, e), r: "ok" }
      else { x: x, r: "ignored" }

  pure def join(x: State, e: Inp): Out =
    if (x.phase != "dispatched" or e.ord != x.spent) { x: x, r: "stale" }
    else
      val y = live(x, e)
      if (not(e.clean)) { x: { ...y, phase: "closed", effect: "unknown", joined: false }, r: "ok" }
      else { x: settle(y), r: "ok" }

  pure def transition(x: State, e: Inp): Out =
    if (e.op == "admit") admit(x, e)
    else if (x.phase == "empty") { x: x, r: "invalid" }
    else if (e.op == "reopen") reopen(x, e)
    else if (e.gen != x.gen) { x: x, r: "stale" }
    else if (e.op == "check") check(x, e)
    else if (e.op == "dispatch") dispatch(x, e)
    else if (e.op == "observe") observe(x, e)
    else join(x, e)

  // ---- inputs ----------------------------------------------------------------

  pure def ev(o: str, t: int, g: int): Inp =
    { ...NONE, op: o, wall: WALL0 + t, mono: MONO0 + t, epoch: 1, ok: true, gen: g }
  pure def adm(lim: int, budget: int, backoff: int): Inp =
    { ...ev("admit", 0, 1), lim: lim, budget: budget, parent: budget, maxb: 100000,
      backoff: backoff, maxra: 10000 }
  pure def chk(t: int, g: int): Inp = ev("check", t, g)
  pure def dsp(t: int, g: int, o: int): Inp = { ...ev("dispatch", t, g), ord: o }
  pure def obs(t: int, o: int, k: str, a: int): Inp =
    { ...ev("observe", t, 1), ord: o, kind: k, applied: a }
  pure def thr(t: int, a: int, ms: int): Inp =
    { ...obs(t, 1, "transient", a), retry: "value", ra: ms }
  pure def jn(t: int, o: int): Inp = { ...ev("join", t, 1), ord: o, clean: true }
  pure def rop(t: int, hist: bool, cc: bool): Inp = { ...ev("reopen", t, 2), hist: hist, cc: cc }

  action init: bool = all { s' = EMPTY, inp' = NONE, res' = "ok" }

  action fire(e: Inp): bool =
    val out = transition(s, e)
    all { s' = out.x, inp' = e, res' = out.r }

  // ---- random exploration ----------------------------------------------------

  action step: bool =
    nondet op = oneOf(Set("admit", "check", "dispatch", "observe", "join", "reopen"))
    nondet d = oneOf(Set(0, 1, 500, 1000, 2999, 3000))
    nondet jump = oneOf(Set(0 - 1000, 0, 0, 5000))
    nondet rare = oneOf(1.to(12))
    nondet lim = oneOf(Set(1, 2, 3))
    nondet budget = oneOf(Set(2999, 3000, 3001, 9000))
    nondet backoff = oneOf(Set(0, 500, 3000))
    nondet kind = oneOf(Set("success", "transient", "permanent", "disconnected", "unreadable", "ambiguous"))
    nondet applied = oneOf(Set(0, 0, 1, 2))
    nondet retry = oneOf(Set("absent", "value", "malformed"))
    nondet ra = oneOf(Set(500, 3000, 10001))
    val first = s.phase == "empty"
    val o = if (first) "admit" else op
    val wall = if (first) WALL0 else s.lastWall + d + jump
    val mono = if (first) MONO0 else s.lastMono + d
    val gen = if (first) 1 else if (o == "reopen") s.gen + 1 else if (rare == 2) s.gen - 1 else s.gen
    val e = { ...NONE, op: o, wall: wall, mono: mono, epoch: if (rare == 3) 2 else 1,
              ok: rare != 4, canc: rare == 5, gen: gen,
              ord: if (o == "dispatch") s.ticket else s.spent,
              lim: lim, budget: budget, parent: budget, maxb: 100000, backoff: backoff, maxra: 10000,
              kind: kind, applied: applied, retry: retry, ra: ra,
              clean: rare != 6, hist: rare != 7, cc: rare != 8 }
    fire(e)

  val safe = and {
    s.spent <= s.limit,
    s.accepted implies (s.effect == "applied" and s.stop == "none" and s.joined),
    s.effect == "unknown" implies s.phase == "closed",
    s.phase == "queued" implies (s.ticket == s.spent + 1 and s.spent < s.limit)
  }

  // ---- directed witnesses ----------------------------------------------------

  run throttle_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire(dsp(2999, 1, 2)))
    .then(fire(dsp(3000, 1, 2))).then(fire(obs(3000, 2, "success", 2))).then(fire(jn(3000, 2)))
  run longer_backoff_run = init.then(fire(adm(2, 9000, 3000))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 500))).then(fire(jn(0, 1))).then(fire(dsp(3000, 1, 2)))
  run equal_run = init.then(fire(adm(2, 3000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire(dsp(3000, 1, 2)))
  run below_run = init.then(fire(adm(2, 2999, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1)))
  run above_run = init.then(fire(adm(2, 3001, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire(dsp(3000, 1, 2)))
  run single_run = init.then(fire(adm(1, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1)))
  run reopen_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire(rop(1000, true, true)))
    .then(fire(dsp(3000, 1, 2))).then(fire(dsp(3000, 2, 2)))
  run cold_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire(rop(1000, false, true)))
  run deaf_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire(rop(1000, true, false)))
  run queue_expiry_run = init.then(fire(adm(2, 3000, 500))).then(fire(chk(3000, 1)))
  run jump_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1)))
    .then(fire({ ...chk(1, 1), wall: WALL0 + 7000 }))
  run regress_run = init.then(fire(adm(2, 9000, 500))).then(fire({ ...chk(1, 1), wall: WALL0 - 5 }))
  run mono_regress_run = init.then(fire(adm(2, 9000, 500))).then(fire({ ...chk(1, 1), mono: MONO0 - 5 }))
  run frozen_run = init.then(fire(adm(2, 3000, 500))).then(fire({ ...chk(3000, 1), wall: WALL0 }))
  run epoch_run = init.then(fire(adm(2, 9000, 500))).then(fire({ ...chk(1, 1), epoch: 2 }))
  run lost_run = init.then(fire(adm(2, 9000, 500))).then(fire({ ...chk(1, 1), ok: false }))
  run cancel_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 3000))).then(fire(jn(0, 1))).then(fire({ ...chk(1000, 1), canc: true }))
    .then(fire(rop(1001, true, true))).then(fire(dsp(3000, 2, 2)))
  run partial_run = init.then(fire(adm(2, 9000, 500))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 1, 500))).then(fire(jn(0, 1))).then(fire(dsp(500, 1, 2)))
  run disconnect_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(obs(0, 1, "disconnected", 1))).then(fire(jn(0, 1)))
  run unreadable_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(obs(0, 1, "unreadable", 1))).then(fire(jn(0, 1)))
  run fenced_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(rop(1, true, true))).then(fire(dsp(2, 2, 2)))
  run late_run = init.then(fire(adm(2, 1000, 0))).then(fire(dsp(0, 1, 1))).then(fire(chk(1000, 1)))
    .then(fire(obs(1001, 1, "success", 2))).then(fire(obs(1001, 1, "success", 2)))
    .then(fire(jn(1002, 1))).then(fire(obs(1003, 1, "success", 2)))
  run accepted_duplicate_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(obs(0, 1, "success", 2))).then(fire(jn(0, 1))).then(fire(obs(1, 1, "success", 2)))
    .then(fire(jn(1, 1)))
  run cleanup_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(obs(0, 1, "success", 2))).then(fire({ ...jn(0, 1), clean: false }))
  run conflict_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(obs(0, 1, "success", 2))).then(fire(obs(0, 1, "disconnected", 2))).then(fire(jn(0, 1)))
  run oversized_delay_run = init.then(fire(adm(2, 90000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(thr(0, 0, 10001))).then(fire(jn(0, 1)))
  run malformed_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire({ ...obs(0, 1, "transient", 0), retry: "malformed" })).then(fire(jn(0, 1)))
  run permanent_run = init.then(fire(adm(2, 9000, 0))).then(fire(dsp(0, 1, 1)))
    .then(fire(obs(0, 1, "permanent", 0))).then(fire(jn(0, 1)))
}
