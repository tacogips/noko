module model {
  // Decision kernel of odin/recovery for RC3/R3, one invocation with a scaled
  // policy: stall 2 ticks, grace 1 tick, one nudge, one replacement, final
  // byte limit 10, deadline 8 ticks. `s` is the observable state, `inp` the
  // operation and inputs so the production replay runner can drive the real
  // prepare() from the trace alone. Only committed decisions are transitions;
  // refused, idle and duplicate requests have no transition. Time moves only
  // through `adv`.
  type State = {
    now: int, phase: str, cause: str, next: str, used: int, attempts: int,
    launches: int, local_n: int, prov_n: int, nudges: int, nst: str,
    lp: int, nclaim: int, ndel: int, late: int, pend: int, zero: int, unrep: int,
    stopr: str, plan: str, last_res: str, last_bytes: int, last_in: int,
    cur_usage: str, st_launched: bool
  }
  type Inp = { op: str, bytes: int, rev: int, sess: int }
  var s: State
  var inp: Inp

  pure val LIMIT = 10
  pure val STALL = 2
  pure val GRACE = 1
  pure val NCAP = 1
  pure val RCAP = 1
  pure val DEADLINE = 8
  pure val MAXA = 5

  pure def mk(o: str): Inp = { op: o, bytes: 0, rev: 0, sess: 1 }

  // Past the deadline the production arbitration latches on any request, so
  // no other transition exists for an open invocation then.
  pure def timely(x: State): bool = x.cause != "none" or x.now < DEADLINE

  pure def latch_eff(x: State, c: str): State =
    { ...x, cause: c, next: "none",
      phase: if (x.phase == "claimed" or x.phase == "started") "stopping" else x.phase,
      stopr: if (x.phase == "claimed" or x.phase == "started") "latch" else x.stopr }

  // Mutant (cap check removed): charges a replacement beyond the allowance.
  pure def launch_eff(x: State, bytes: int, rev: int, charge: bool): State =
    if (bytes > LIMIT)
      { ...x, attempts: x.attempts + 1, local_n: x.local_n + 1, next: "explicit",
        nudges: 0, nst: "none", last_res: "local", last_bytes: bytes, last_in: rev }
    else if (charge and x.used >= RCAP)
      { ...x, cause: if (x.next == "explicit") "exhausted" else "stalled", next: "none" }
    else
      { ...x, attempts: x.attempts + 1, phase: "claimed",
        used: if (charge) x.used + 1 else x.used, next: "none", nudges: 0, nst: "none",
        last_res: "pending", last_bytes: bytes, last_in: rev, st_launched: false }

  pure def escalate(x: State, sess: int, definite: bool): State =
    { ...x, phase: "stopping", stopr: "stall",
      plan: if (x.used >= RCAP) "none"
            else if (sess != 1 or definite) "rerun" else "handover" }

  action init = all {
    s' = { now: 0, phase: "none", cause: "none", next: "none", used: 0, attempts: 0,
           launches: 0, local_n: 0, prov_n: 0, nudges: 0, nst: "none", lp: 0, nclaim: 0,
           ndel: 0, late: 0, pend: 0, zero: 0, unrep: 0, stopr: "none", plan: "none",
           last_res: "none", last_bytes: 0, last_in: 0, cur_usage: "none", st_launched: false },
    inp' = mk("init")
  }

  action adv: bool = all {
    s.now < DEADLINE,
    s' = { ...s, now: s.now + 1 },
    inp' = mk("adv")
  }

  action claim(bytes: int, rev: int): bool = all {
    s.cause == "none", s.phase == "none", s.now < DEADLINE, s.attempts < MAXA,
    s.attempts == 0 or s.next == "rerun" or s.next == "handover",
    s' = launch_eff(s, bytes, rev, s.attempts > 0),
    inp' = { op: "claim", bytes: bytes, rev: rev, sess: 1 }
  }

  action retry(bytes: int, rev: int): bool = all {
    s.cause == "none", s.phase == "none", s.now < DEADLINE, s.attempts < MAXA,
    s.next == "explicit",
    (s.last_res == "local" or s.last_res == "provider") implies (rev != s.last_in and bytes < s.last_bytes),
    s' = launch_eff(s, bytes, rev, true),
    inp' = { op: "retry", bytes: bytes, rev: rev, sess: 1 }
  }

  action start: bool = all {
    s.cause == "none", s.phase == "claimed", s.now < DEADLINE,
    s' = { ...s, phase: "started", launches: s.launches + 1, lp: s.now, pend: s.pend + 1,
           cur_usage: "pending", nst: "none", st_launched: true },
    inp' = mk("start")
  }

  // Start observed after a fence was claimed: accounting only.
  action start_late: bool = all {
    timely(s), s.phase == "stopping", not(s.st_launched), s.attempts > 0,
    s' = { ...s, launches: s.launches + 1, pend: s.pend + 1, cur_usage: "pending", st_launched: true },
    inp' = mk("start_late")
  }

  // Heartbeats change nothing observable: no progress, no allowance.
  action beat: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    s' = s,
    inp' = mk("beat")
  }

  action work: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    s' = { ...s, lp: s.now,
           nst: if (s.nst == "claimed" or s.nst == "delivered" or s.nst == "failed") "answered" else s.nst },
    inp' = mk("work")
  }

  action tick(sess: int): bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    any {
      all { s.nst == "claimed", s.now - s.nclaim >= GRACE, s' = latch_eff(s, "uncertain") },
      all { s.nst == "delivered", s.now - s.ndel >= GRACE, s' = escalate(s, sess, false) },
      all { s.nst == "failed", s' = escalate(s, sess, true) },
      all {
        s.nst != "claimed", s.nst != "delivered", s.nst != "failed", s.now - s.lp >= STALL,
        any {
          all { s.nudges < NCAP, sess == 1,
                s' = { ...s, nudges: s.nudges + 1, nst: "claimed", nclaim: s.now } },
          all { not(s.nudges < NCAP and sess == 1), s' = escalate(s, sess, false) }
        }
      }
    },
    inp' = { op: "tick", bytes: 0, rev: 0, sess: sess }
  }

  action delivered: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE, s.nst == "claimed",
    s' = { ...s, nst: "delivered", ndel: s.now },
    inp' = mk("delivered")
  }

  action failed_n: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE, s.nst == "claimed",
    s' = { ...s, nst: "failed" },
    inp' = mk("failed_n")
  }

  // An unknown write blocks every further effect and fences the attempt.
  action unknown_n: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE, s.nst == "claimed",
    s' = latch_eff(s, "uncertain"),
    inp' = mk("unknown_n")
  }

  action expire: bool = all {
    s.cause == "none", s.now >= DEADLINE,
    s' = latch_eff(s, "timeout"),
    inp' = mk("expire")
  }

  // Cancellation wins over a simultaneous deadline.
  action cancel: bool = all {
    s.cause == "none",
    s' = latch_eff(s, "cancelled"),
    inp' = mk("cancel")
  }

  action complete_ok: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    s' = { ...s, phase: "none", cause: "succeeded", next: "none", last_res: "ok" },
    inp' = mk("complete_ok")
  }

  action complete_fail: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    s' = { ...s, phase: "none", next: "explicit", last_res: "failed" },
    inp' = mk("complete_fail")
  }

  // Explicit provider refusal after one observed launch.
  action complete_refused: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    s' = { ...s, phase: "none", next: "explicit", last_res: "provider", prov_n: s.prov_n + 1 },
    inp' = mk("complete_refused")
  }

  action complete_abort: bool = all {
    s.cause == "none", s.phase == "started", s.now < DEADLINE,
    s' = { ...s, phase: "none", cause: "cancelled", next: "none", last_res: "other" },
    inp' = mk("complete_abort")
  }

  // A result after the fence was claimed or confirmed never succeeds.
  action late: bool = all {
    timely(s), s.attempts > 0,
    s.phase == "stopping" or (s.phase == "none" and (s.last_res == "stalled" or s.last_res == "fenced")),
    s' = { ...s, late: s.late + 1 },
    inp' = mk("late")
  }

  action fence_ok: bool = all {
    timely(s), s.phase == "stopping",
    s' = { ...s, phase: "none", plan: "none",
           last_res: if (s.stopr == "stall") "stalled" else "fenced",
           cause: if (s.cause == "none" and s.stopr == "stall" and s.plan == "none") "stalled" else s.cause,
           next: if (s.cause == "none" and s.stopr == "stall" and s.plan != "none") s.plan else s.next },
    inp' = mk("fence_ok")
  }

  // Exited, joined and retired but external effects unknown.
  action fence_bad: bool = all {
    timely(s), s.phase == "stopping",
    s' = { ...s, cause: if (s.cause == "none") "uncertain" else s.cause, next: "none" },
    inp' = mk("fence_bad")
  }

  action usage_zero: bool = all {
    timely(s), s.cur_usage == "pending",
    s' = { ...s, cur_usage: "reported", pend: s.pend - 1, zero: s.zero + 1 },
    inp' = mk("usage_zero")
  }

  action usage_none: bool = all {
    timely(s), s.cur_usage == "pending",
    s' = { ...s, cur_usage: "unreported", pend: s.pend - 1, unrep: s.unrep + 1 },
    inp' = mk("usage_none")
  }

  action step = {
    nondet bytes = oneOf(Set(5, 9, 10, 11))
    nondet rev = oneOf(Set(1, 2, 3))
    nondet sess = oneOf(Set(0, 1))
    any {
      // Progress-making operations are repeated so that bounded random
      // traces reach nudge delivery and the arbitration operations.
      adv, adv, adv, adv, claim(bytes, rev), claim(bytes, rev), retry(bytes, rev),
      start, start, start_late, beat, work,
      tick(sess), tick(sess), tick(sess), tick(sess), delivered, delivered, delivered,
      failed_n, unknown_n, expire, cancel,
      complete_ok, complete_fail, complete_refused, complete_abort, late,
      fence_ok, fence_bad, usage_zero, usage_none
    }
  }

  def safe = and {
    s.used <= RCAP,
    s.nudges <= NCAP,
    s.launches <= s.attempts,
    s.launches <= 1 + s.used,
    s.pend + s.zero + s.unrep == s.launches,
    s.pend >= 0,
    s.local_n + s.launches <= s.attempts,
    s.prov_n <= s.launches,
    s.cause != "none" implies s.next == "none",
    s.next != "none" implies s.phase == "none",
    s.cause == "succeeded" implies s.phase == "none"
  }

  // The first launch plus one smaller explicit retry total two launches after
  // a provider refusal; a local overflow adds none.
  run rc3_local_run = init.then(claim(11, 1)).then(retry(9, 2)).then(start).then(usage_zero)
    .expect(s.launches == 1 and s.local_n == 1 and s.used == 1 and s.zero == 1 and s.pend == 0 and safe)
  run rc3_provider_run = init.then(claim(10, 1)).then(start).then(complete_refused)
    .then(retry(9, 2)).then(start).then(usage_none)
    .expect(s.launches == 2 and s.prov_n == 1 and s.unrep == 1 and s.pend == 1 and safe)
  run rc3_exhaust_run = init.then(claim(10, 1)).then(start).then(complete_refused)
    .then(retry(9, 2)).then(start).then(complete_refused).then(retry(8, 3))
    .expect(s.cause == "exhausted" and s.next == "none" and s.used == 1 and s.launches == 2 and safe)
  run heartbeat_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(beat).then(tick(1))
    .then(beat).expect(s.nudges == 1 and s.nst == "claimed" and s.used == 0 and safe)
  run handover_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(tick(1))
    .then(delivered).then(adv).then(tick(1)).then(late).then(fence_ok).then(claim(5, 2))
    .then(start).then(adv).then(adv).then(tick(1)).then(delivered).then(adv).then(tick(1))
    .then(fence_ok)
    .expect(s.cause == "stalled" and s.used == 1 and s.launches == 2 and s.late == 1 and safe)
  run progress_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(tick(1))
    .then(delivered).then(work).then(adv).then(adv).then(tick(1))
    .expect(s.phase == "stopping" and s.plan == "handover" and s.nudges == 1 and s.used == 0 and safe)
  run progress_idle_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(tick(1))
    .then(delivered).then(work).then(adv).then(tick(1)).fail()
  run uncertain_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(tick(1))
    .then(unknown_n).then(late).then(fence_bad).then(usage_none)
    .expect(s.cause == "uncertain" and s.next == "none" and s.late == 1 and s.unrep == 1 and safe)
  run teardown_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(tick(0))
    .then(fence_bad)
    .expect(s.cause == "uncertain" and s.used == 0 and s.next == "none" and safe)
  run teardown_frozen_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(tick(0))
    .then(fence_bad).then(fence_ok).then(claim(5, 2)).fail()
  run cancel_run = init.then(claim(5, 1)).then(start).then(cancel).then(late).then(fence_ok)
    .expect(s.cause == "cancelled" and s.phase == "none" and safe)
  run deadline_run = init.then(claim(5, 1)).then(start).then(adv).then(adv).then(adv).then(adv)
    .then(adv).then(adv).then(adv).then(adv).then(expire)
    .expect(s.cause == "timeout" and s.phase == "stopping" and s.now == 8 and safe)
  run tick_after_cause_run = init.then(claim(5, 1)).then(start).then(complete_ok).then(tick(1)).fail()
}
