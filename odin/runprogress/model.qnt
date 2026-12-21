module model {
  // Bounded model of one monitored run for the R3-F1 replacement seam. It
  // composes the runstate head, the recovery engine and the runprogress
  // decisions behind one agent ticket, so each action stands for the public
  // calls the live coordinator makes together. Time is in ticks of 1000 ms.
  // Stall is 2 ticks, the deadline is 8 ticks, the replacement allowance is
  // one and the root limit `lim` is 2 or 3. The provider is one shot, so no
  // session is bound and no nudge channel exists. Every stall takes the rerun
  // branch, and `nudges` stays zero.
  //
  // `s` is the observable state and `inp` the operation with its inputs, so
  // the external Odin replay can drive production from the trace alone and
  // derive each observation from its own state. The seed step of the plan
  // runs before the first row (revision 4, three journal records, attempt 1).
  // Refused requests keep the state and only change `stat`.
  type State = {
    now: int, gen: int, lim: int, clk: int, eclk: int,
    rs_rev: int, en_rev: int, jr: int, rcpt: int,
    att: int, akey: int, act: str, lp: int,
    ph: str, elp: int, seq: int, cause: str, next: str, plan: str, stopr: str, term: str,
    used: int, repl: int, launches: int, att_n: int, late: int, nudges: int, root: int,
    fenced: int, conf: bool, stat: str, eff: str, deny: str, reopens: int
  }
  type Inp = { op: str, lim: int, c: int, safe: int }
  var s: State
  var inp: Inp

  pure val DEAD = 8
  pure val STALL = 2
  pure val CAP = 1

  pure def mk(o: str): Inp = { op: o, lim: 0, c: 0, safe: 0 }

  pure def fin(x: State, st: str, ef: str): State = { ...x, stat: st, eff: ef }
  pure def rs_commit(x: State): State = { ...x, rs_rev: x.rs_rev + 1, jr: x.jr + 1, clk: x.now }
  pure def en_commit(x: State): State = { ...x, en_rev: x.en_rev + 1, eclk: x.now }
  pure def sealed(x: State): State = { ...en_commit(x), rcpt: x.rcpt + 1 }
  pure def is_live(x: State): bool = x.ph == "claimed" or x.ph == "started"

  // A committed engine decision rides on one runstate Progress record. Equal
  // time cannot extend the progress clock, so no record is written then.
  pure def ride(x: State): State =
    if (x.term == "none" and x.act == "dispatched" and x.now > x.lp) { ...rs_commit(x), lp: x.now }
    else x

  pure def freeze_rs(x: State, t: str): State =
    { ...rs_commit(x), term: t, act: "none", akey: 0, lp: 0 }

  // Cancellation and the deadline latch the engine once. A live attempt is
  // fenced and the stop is proposed. A stopping attempt keeps its own reason.
  pure def latch_eng(x: State, c: str, sr: str): State =
    if (x.cause != "none") fin(x, "idle", "none")
    else { ...sealed(x), cause: c, next: "none",
           ph: if (is_live(x)) "stopping" else x.ph,
           stopr: if (is_live(x)) sr else x.stopr,
           stat: "latched", eff: if (is_live(x)) "stop" else "none" }

  // The production predicate precedence, derived here from model state only.
  pure def deny_of(x: State, c: int): str =
    if (c == 1) "cancelled"
    else if (x.now >= DEAD) "expired"
    else if (x.cause != "none") "latched"
    else if (not(x.conf)) "not_confirmed"
    else if (x.next != "rerun") "not_eligible"
    else if (x.att_n >= 1 + CAP) "attempt_bound"
    else if (x.used >= CAP) "allowance"
    else if (x.root >= x.lim) "root_limit"
    else "none"

  action init_with(l: int): bool = all {
    s' = { now: 0, gen: 1, lim: l, clk: 0, eclk: 0, rs_rev: 4, en_rev: 0, jr: 3, rcpt: 0,
           att: 1, akey: 0, act: "none", lp: 0, ph: "none", elp: 0, seq: 0, cause: "none",
           next: "none", plan: "none", stopr: "none", term: "none", used: 0, repl: 0,
           launches: 0, att_n: 0, late: 0, nudges: 0, root: 1, fenced: 0, conf: false,
           stat: "ok", eff: "none", deny: "none", reopens: 0 },
    inp' = { op: "init", lim: l, c: 0, safe: 0 }
  }

  action init = {
    nondet l = oneOf(Set(2, 3))
    init_with(l)
  }

  action adv: bool = all {
    s.now < DEAD,
    s' = fin({ ...s, now: s.now + 1 }, "ok", "none"),
    inp' = mk("adv")
  }

  // A new owner takes the run. Nothing durable changes, only the generation
  // that live evidence must carry.
  action transfer: bool = all {
    s.gen < 3,
    s' = fin({ ...s, gen: s.gen + 1 }, "transferred", "none"),
    inp' = mk("transfer")
  }

  // Activation. Reserve the agent ticket and start the engine at its key.
  action reserve: bool = all {
    s.act == "none", s.term == "none", s.att == 1, s.now < DEAD,
    s' = fin({ ...rs_commit(s), att: 2, akey: 2, act: "reserved", lp: 0, en_rev: 1, eclk: s.now,
               root: s.root + 1 }, "ok", "none"),
    inp' = mk("reserve")
  }

  // Claim in the engine, then dispatch in runstate. The first claim is free.
  // A successor claim charges one allowance unit.
  action claim: bool = all {
    s.act == "reserved", s.ph == "none", s.cause == "none", s.term == "none", s.now < DEAD,
    s.att_n == 0 or s.next == "rerun",
    s' = fin({ ...rs_commit(sealed(s)), att_n: s.att_n + 1,
               used: if (s.att_n > 0) s.used + 1 else s.used,
               ph: "claimed", next: "none", plan: "none", stopr: "none", conf: false,
               elp: 0, seq: 0, act: "dispatched", lp: s.now }, "ok", "launch"),
    inp' = mk("claim")
  }

  action start: bool = all {
    s.ph == "claimed", s.cause == "none", s.term == "none", s.now < DEAD,
    s' = fin(ride({ ...sealed(s), ph: "started", launches: s.launches + 1, elp: s.now, seq: 1 }),
             "ok", "none"),
    inp' = mk("start")
  }

  // Heartbeats are liveness only. No progress clock, no runstate record.
  action beat: bool = all {
    s.ph == "started", s.cause == "none", s.term == "none", s.now < DEAD,
    s' = fin({ ...en_commit(s), seq: s.seq + 1 }, "ok", "none"),
    inp' = mk("beat")
  }

  // Output moves both progress clocks. Equal time moves only the engine.
  action out: bool = all {
    s.ph == "started", s.cause == "none", s.term == "none", s.now < DEAD,
    s' = fin(ride({ ...en_commit(s), seq: s.seq + 1, elp: s.now }), "ok", "none"),
    inp' = mk("out")
  }

  // Snapshots, warnings and usage never become progress.
  action snap: bool = all {
    s.ph == "started", s.now < DEAD,
    s' = fin(s, "ignored", "none"),
    inp' = mk("snap")
  }

  // Wrong generation, wrong key, repeated sequence and inactive slots are
  // refused before any sequence number is used.
  action ev_stale_gen: bool = all {
    s.ph == "started", s.gen >= 2,
    s' = fin(s, "stale_gen", "none"),
    inp' = mk("ev_stale_gen")
  }

  action ev_stale_key: bool = all {
    s.ph == "started", s.repl >= 1,
    s' = fin(s, "stale_key", "none"),
    inp' = mk("ev_stale_key")
  }

  action ev_dup_seq: bool = all {
    s.ph == "started",
    s' = fin(s, "bad_seq", "none"),
    inp' = mk("ev_dup_seq")
  }

  action ev_inactive: bool = all {
    s.ph == "claimed" or s.ph == "stopping",
    s' = fin(s, "inactive", "none"),
    inp' = mk("ev_inactive")
  }

  // A tick queued before an append carries the old engine revision and loses.
  action stale_tick: bool = all {
    s.en_rev >= 2,
    s' = fin(s, "stale_rev", "none"),
    inp' = mk("stale_tick")
  }

  // Runstate defers the stall when the run is monitored.
  action poll: bool = all {
    s.act == "dispatched", s.now < DEAD,
    s' = fin(s, "idle", "none"),
    inp' = mk("poll")
  }

  // One shot provider. A stalled attempt is fenced, and rerun is planned only
  // while allowance is left.
  action tick: bool = all {
    s.ph == "started", s.cause == "none", s.term == "none", s.now < DEAD,
    any {
      all { s.now - s.elp >= STALL,
            s' = fin(ride({ ...sealed(s), ph: "stopping", stopr: "stall",
                            plan: if (s.used >= CAP) "none" else "rerun" }), "ok", "stop") },
      all { s.now - s.elp < STALL, s' = fin(s, "idle", "none") }
    },
    inp' = mk("tick")
  }

  // Teardown evidence for the stopped attempt. Unverified teardown ends
  // recovery as uncertain and keeps the attempt stopping.
  action confirm(sf: int): bool = all {
    s.ph == "stopping", s.now < DEAD or s.cause != "none",
    any {
      all { sf == 1,
            s' = fin(ride({ ...sealed(s), ph: "none", conf: true, fenced: s.fenced + 1,
                            cause: if (s.cause == "none" and s.stopr == "stall" and s.plan == "none") "stalled" else s.cause,
                            next: if (s.cause == "none" and s.stopr == "stall" and s.plan != "none") s.plan else s.next }),
                     "ok", "none") },
      all { sf == 0,
            s' = fin(ride({ ...sealed(s), cause: if (s.cause == "none") "uncertain" else s.cause,
                            next: if (s.cause == "none") "none" else s.next }), "denied", "none") }
    },
    inp' = { op: "confirm", lim: 0, c: 0, safe: sf }
  }

  // A repeated confirmation names a stop that is already closed.
  action dup_confirm: bool = all {
    s.fenced >= 1, s.now < DEAD or s.cause != "none",
    s' = fin(s, "stale_key", "none"),
    inp' = mk("dup_confirm")
  }

  // A result from a fenced attempt is counted and never published.
  action late: bool = all {
    s.ph == "stopping" or s.fenced >= 1, s.now < DEAD,
    s' = fin({ ...sealed(s), late: s.late + 1 }, "late", "none"),
    inp' = mk("late")
  }

  // The replacement decision. Allowed only from the facts, then one
  // Replace_Reserve record keeps the ticket and raises the attempt. A blocked
  // decision changes nothing but the recorded reason.
  action try_replace(c: int): bool = all {
    s.act == "dispatched", s.term == "none",
    any {
      all { deny_of(s, c) == "none",
            s' = fin({ ...rs_commit(s), repl: s.repl + 1, att: s.att + 1, akey: s.att + 1,
                       act: "reserved", lp: 0, root: s.root + 1, deny: "none" },
                     "replaced", "none") },
      all { deny_of(s, c) != "none",
            s' = fin({ ...s, deny: deny_of(s, c) }, "blocked", "none") }
    },
    inp' = { op: "try_replace", lim: 0, c: c, safe: 0 }
  }

  action complete_ok: bool = all {
    s.ph == "started", s.cause == "none", s.term == "none", s.now < DEAD,
    s' = fin({ ...freeze_rs(sealed(s), "succeeded"), ph: "none", cause: "succeeded", seq: s.seq + 1 },
             "ok", "none"),
    inp' = mk("complete_ok")
  }

  // Cancellation wins over a simultaneous deadline.
  action cancel: bool = all {
    s.act != "none",
    s' = { ...freeze_rs(latch_eng(s, "cancelled", "cancelled"), "cancelled"), stat: "cancelled" },
    inp' = mk("cancel")
  }

  action expire: bool = all {
    s.act != "none", s.now >= DEAD,
    s' = { ...freeze_rs(latch_eng(s, "timeout", "deadline"), "timeout"), stat: "timeout" },
    inp' = mk("expire")
  }

  // Close and reopen from the journal and the engine image. Nothing changes.
  action reopen: bool = all {
    s.reopens < 10,
    s' = fin({ ...s, reopens: s.reopens + 1 }, "reopened", "none"),
    inp' = mk("reopen")
  }

  action step = {
    nondet c = oneOf(Set(0, 1))
    nondet sf = oneOf(Set(0, 1))
    any {
      adv, adv, adv, reserve, claim, claim, start, start, beat, out, snap, tick, tick, tick,
      confirm(sf), confirm(1), confirm(1), dup_confirm, try_replace(c), try_replace(0), try_replace(0),
      late, complete_ok, cancel, expire, transfer, ev_stale_gen, ev_stale_key, ev_dup_seq,
      ev_inactive, stale_tick, poll, reopen
    }
  }

  def safe = and {
    s.used <= CAP,
    s.repl <= CAP,
    s.repl >= s.used,
    s.repl <= s.used + 1,
    s.root <= s.lim,
    s.att_n == 0 or s.att_n == s.used + 1,
    s.launches <= s.att_n,
    s.fenced <= s.att_n,
    s.jr == s.rs_rev - 1,
    s.nudges == 0,
    s.att == 1 or s.att == 2 + s.repl,
    s.term != "none" implies s.act == "none",
    s.act == "none" or s.akey == s.att,
    s.next != "none" implies (s.cause == "none" and s.ph == "none"),
    s.cause == "succeeded" implies s.ph == "none"
  }

  // Valid replacement after one stall, with late and stale traffic, stale
  // owners, a reopen, one duplicate stop confirmation and a final success.
  run valid_replace_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(poll).then(tick)
    .then(try_replace(0)).then(late).then(ev_inactive).then(confirm(1)).then(dup_confirm)
    .then(transfer).then(try_replace(0))
    .expect(s.stat == "replaced" and s.act == "reserved" and s.att == 3 and s.repl == 1 and s.launches == 1 and safe)
    .then(late).then(claim).then(start)
    .then(ev_stale_gen).then(ev_stale_key).then(ev_dup_seq).then(dup_confirm)
    .then(adv).then(out).then(reopen).then(stale_tick).then(complete_ok)
    .expect(s.term == "succeeded" and s.launches == 2 and s.repl == 1 and s.used == 1 and s.root == 3
            and s.act == "none" and s.late == 2 and s.nudges == 0 and safe)

  // Root limit two leaves no room for a second launch. One launch in total.
  run root_limit_run = init_with(2).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(1)).then(try_replace(0))
    .expect(s.stat == "blocked" and s.deny == "root_limit" and s.repl == 0 and s.launches == 1
            and s.act == "dispatched" and safe)

  // Stall again at cap one. The second stop ends recovery as stalled.
  run cap_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(1)).then(try_replace(0)).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(try_replace(0))
    .expect(s.deny == "not_confirmed" and s.stat == "blocked" and s.repl == 1)
    .then(confirm(1)).then(try_replace(0))
    .expect(s.cause == "stalled" and s.next == "none" and s.deny == "latched" and s.launches == 2
            and s.repl == 1 and s.used == 1 and safe)

  // A replacement attempted before the stop is confirmed is refused.
  run unstopped_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(try_replace(0))
    .expect(s.stat == "blocked" and s.deny == "not_confirmed" and s.ph == "stopping" and s.repl == 0 and safe)

  // Cancel after a confirmed stop blocks the replacement and ends the run.
  run cancel_blocks_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(1)).then(try_replace(1)).then(cancel)
    .expect(s.deny == "cancelled" and s.term == "cancelled" and s.cause == "cancelled" and s.launches == 1
            and s.repl == 0 and s.act == "none" and safe)

  // Cancel between the replacement and its claim. No second launch, and the
  // reopened head keeps it so.
  run cancel_between_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(1)).then(try_replace(0)).then(cancel).then(reopen)
    .expect(s.term == "cancelled" and s.launches == 1 and s.repl == 1 and s.act == "none"
            and s.cause == "cancelled" and safe)

  // Deadline while the attempt runs.
  run deadline_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(adv).then(adv).then(adv).then(adv).then(adv).then(adv).then(expire)
    .expect(s.term == "timeout" and s.cause == "timeout" and s.ph == "stopping" and s.stopr == "deadline"
            and s.now == 8 and s.launches == 1 and safe)

  // Deadline equality blocks a replacement after a confirmed stop.
  run deadline_equal_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(1))
    .then(adv).then(adv).then(adv).then(adv).then(adv).then(adv).then(try_replace(0))
    .expect(s.deny == "expired" and s.repl == 0 and s.now == 8)
    .then(expire)
    .expect(s.term == "timeout" and s.cause == "timeout" and s.launches == 1 and safe)

  // The stop is never acknowledged before the deadline.
  run missed_ack_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick)
    .then(adv).then(adv).then(adv).then(adv).then(adv).then(adv).then(try_replace(0))
    .expect(s.deny == "expired" and s.ph == "stopping" and s.conf == false)
    .then(expire).then(confirm(1))
    .expect(s.cause == "timeout" and s.term == "timeout" and s.next == "none" and s.ph == "none"
            and s.conf == true and s.launches == 1 and s.repl == 0 and safe)

  // Unverified teardown ends recovery as uncertain with no replacement.
  run unsafe_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(0)).then(try_replace(0))
    .expect(s.cause == "uncertain" and s.deny == "latched" and s.ph == "stopping" and s.repl == 0
            and s.launches == 1 and safe)

  // Heartbeats never reset the progress clock.
  run heartbeat_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(beat).then(adv).then(beat).then(tick)
    .expect(s.ph == "stopping" and s.elp == 0 and s.seq == 3 and s.eff == "stop" and safe)

  // Output before the threshold moves the stall window.
  run output_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(out).then(adv).then(tick)
    .expect(s.stat == "idle" and s.ph == "started" and s.elp == 1)
    .then(adv).then(tick)
    .expect(s.ph == "stopping" and s.elp == 1 and safe)

  // Stale and inactive traffic and a stale queued tick after a transfer.
  run stale_run = init_with(3).then(reserve).then(claim).then(ev_inactive).then(start)
    .then(snap).then(ev_dup_seq).then(adv).then(transfer).then(ev_stale_gen).then(stale_tick)
    .then(adv).then(tick)
    .expect(s.ph == "stopping" and s.gen == 2 and s.stat == "ok" and safe)

  // Reopen in each phase of a replacement run.
  run reopen_run = init_with(3).then(reserve).then(reopen).then(claim).then(reopen).then(start)
    .then(reopen).then(adv).then(adv).then(tick).then(reopen).then(confirm(1)).then(reopen)
    .then(try_replace(0)).then(reopen).then(claim).then(reopen).then(start).then(reopen)
    .then(complete_ok).then(reopen)
    .expect(s.term == "succeeded" and s.launches == 2 and s.repl == 1 and s.reopens == 9 and safe)

  // The stop confirmation names a closed attempt and cannot authorize a
  // second launch after the successor has started.
  run dup_launch_run = init_with(3).then(reserve).then(claim).then(start)
    .then(adv).then(adv).then(tick).then(confirm(1)).then(try_replace(0)).then(claim).then(start)
    .then(dup_confirm)
    .expect(s.stat == "stale_key" and s.next == "none" and s.launches == 2 and s.repl == 1 and safe)

  // Negative controls the model itself refuses.
  run double_claim_run = init_with(3).then(reserve).then(claim).then(claim).fail()
  run replace_before_dispatch_run = init_with(3).then(reserve).then(try_replace(0)).fail()
  run tick_after_cause_run = init_with(3).then(reserve).then(claim).then(start).then(complete_ok).then(tick).fail()
}
