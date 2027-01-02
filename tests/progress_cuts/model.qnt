module model {
  // One monitored attempt across owner loss. Time is in ticks and the deadline
  // is four ticks. `now` is wall advance and `el` is monotonic elapsed. The
  // effective reading is the larger one. Journal revision `rev` starts at one.
  // `chain` is the last accepted evidence revision, `rcpt` the host receipt.
  // `inp` carries the operation so the Odin replay drives production from it.
  type State = {
    now: int, el: int, last: int, lost: bool, cancel: bool, rev: int, phase: str, staged: str,
    chain: int, rcpt: int, acked: bool, right: str, launches: int, repl: int, term: str, stat: str, deny: str
  }
  type Inp = { op: str, a: int, b: int }
  var s: State
  var inp: Inp

  pure val DL = 4

  pure def mk(o: str): Inp = { op: o, a: 0, b: 0 }
  pure def later(x: State): int = if (x.now > x.el) x.now else x.el

  pure def priority(x: State, recovering: bool): str =
    if (x.cancel) "cancelled"
    else if (x.lost or later(x) < x.last or later(x) >= DL) "timeout"
    else if (recovering and x.phase == "dispatched") "ambiguous"
    else "proceed"

  // A failed check is one durable stop record with its own evidence entry.
  pure def latch(x: State, p: str): State =
    { ...x, term: p, rev: x.rev + 1, chain: x.rev + 1, right: "none", staged: "none", stat: "latched" }

  action init = all {
    s' = { now: 0, el: 0, last: 0, lost: false, cancel: false, rev: 1, phase: "none", staged: "none",
           chain: 1, rcpt: 0, acked: false, right: "none", launches: 0, repl: 0, term: "none",
           stat: "ok", deny: "none" },
    inp' = mk("init")
  }

  action adv(dw: int, de: int): bool = all {
    s.now + dw <= 8, s.el + de <= 8,
    s' = { ...s, now: s.now + dw, el: s.el + de, stat: "ok" },
    inp' = { op: "adv", a: dw, b: de }
  }

  action rewind: bool = all { s' = { ...s, now: 0, el: 0, stat: "ok" }, inp' = mk("rewind") }
  action lose: bool = all { s' = { ...s, lost: true, stat: "ok" }, inp' = mk("lose") }
  action cancel: bool = all { s' = { ...s, cancel: true, stat: "ok" }, inp' = mk("cancel") }

  action reserve: bool = all {
    s.term == "none", s.phase == "none",
    s' = if (priority(s, false) != "proceed") latch(s, priority(s, false))
         else { ...s, rev: s.rev + 1, chain: s.rev + 1, phase: "reserved", last: later(s), stat: "ok" },
    inp' = mk("reserve")
  }

  // Publish the entry for the next record, before the append.
  action stage: bool = all {
    s.term == "none", s.phase == "reserved", s.staged == "none",
    s' = { ...s, staged: "good", stat: "ok" },
    inp' = mk("stage")
  }

  // Unselected debris under the next revision, from a different record.
  action orphan: bool = all {
    s.term == "none", s.phase == "reserved", s.staged == "none",
    s' = { ...s, staged: "foreign", stat: "ok" },
    inp' = mk("orphan")
  }

  action select_orphan: bool = all {
    s.staged == "foreign",
    s' = { ...s, staged: "none", stat: "rejected" },
    inp' = mk("select_orphan")
  }

  // ack 0 is an unknown acknowledgement of a written record.
  action commit_claim(ack: int): bool = all {
    s.term == "none", s.phase == "reserved", s.staged == "good",
    s' = if (priority(s, false) != "proceed") latch(s, priority(s, false))
         else { ...s, rev: s.rev + 1, phase: "dispatched", last: later(s), acked: ack == 1, stat: "ok" },
    inp' = { op: "append", a: ack, b: 0 }
  }

  action accept: bool = all {
    s.phase == "dispatched", s.staged == "good", s.chain + 1 == s.rev,
    s' = { ...s, chain: s.rev, staged: "none", stat: "ok" },
    inp' = mk("accept")
  }

  action receipt: bool = all {
    s.rcpt < s.rev,
    s' = { ...s, rcpt: s.rev, stat: "ok" },
    inp' = mk("receipt")
  }

  // The complete enablement of `issue`.
  pure def can_issue(x: State): bool = and {
    x.term == "none", x.phase == "dispatched", x.right == "none", x.acked,
    x.chain == x.rev, x.rcpt == x.rev, priority(x, false) == "proceed",
  }

  action issue: bool = all {
    can_issue(s),
    s' ={ ...s, right: "fresh", stat: "ok" },
    inp' = mk("issue")
  }

  action consume: bool = all {
    s.right != "none",
    s' = if (s.right == "fresh" and priority(s, false) == "proceed" and s.term == "none")
           { ...s, right: "spent", launches: s.launches + 1, stat: "ok" }
         else { ...s, stat: "refused" },
    inp' = mk("consume")
  }

  // A new owner: no right, no staged debris and a fresh reading of the clock.
  // Recovery samples at once and latches anything but Proceed.
  pure def fresh_owner(x: State): State =
    { ...x, right: "none", staged: "none", acked: false, lost: false, chain: x.rev, stat: "reopened" }

  pure def recovered(y: State): State =
    if (y.term == "none" and priority(y, true) != "proceed") latch(y, priority(y, true)) else y

  action reopen: bool = all {
    s' = recovered(fresh_owner(s)),
    inp' = mk("reopen")
  }

  pure def deny_of(x: State, conf: int, effects: int): str =
    if (x.cancel) "cancelled"
    else if (x.lost or later(x) >= DL) "expired"
    else if (x.term != "none") "latched"
    else if (conf == 0) "not_confirmed"
    else if (effects == 0) "unsafe_effects"
    else if (x.repl >= 1) "attempt_bound"
    else "none"

  action replace(conf: int, safe: int): bool = all {
    s.phase == "dispatched", s.chain == s.rev,
    s' = if (deny_of(s, conf, safe) == "none")
           { ...s, rev: s.rev + 1, chain: s.rev + 1, phase: "reserved", repl: s.repl + 1, right: "none",
             staged: "none", acked: false, deny: "none", stat: "replaced" }
         else { ...s, deny: deny_of(s, conf, safe), stat: "blocked" },
    inp' = { op: "replace", a: conf, b: safe }
  }

  action step = {
    nondet dw = oneOf(Set(0, 1, 4))
    nondet de = oneOf(Set(0, 1, 4))
    nondet ack = oneOf(Set(0, 1, 1, 1))
    nondet c = oneOf(Set(0, 1))
    nondet f = oneOf(Set(0, 1))
    any {
      adv(dw, de), rewind, lose, cancel, reserve, reserve, stage, stage, orphan, select_orphan,
      commit_claim(ack), commit_claim(ack), accept, accept, receipt, receipt, issue, issue, consume, consume,
      reopen, replace(c, f), replace(1, 1)
    }
  }

  def safe = and {
    s.launches <= 1 + s.repl,
    s.repl <= 1,
    s.chain <= s.rev,
    s.rcpt <= s.rev,
    s.right == "fresh" implies s.phase == "dispatched",
  }

  run happy_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(receipt).then(issue)
    .then(consume).expect(s.launches == 1 and safe)
    .then(consume).expect(s.stat == "refused" and s.launches == 1)

  run sleep_run = init.then(reserve).then(adv(4, 0)).then(stage).then(commit_claim(1))
    .expect(s.term == "timeout" and s.launches == 0 and safe)

  run elapsed_run = init.then(reserve).then(adv(0, 4)).then(stage).then(commit_claim(1))
    .expect(s.term == "timeout" and s.launches == 0 and safe)

  run equality_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(receipt).then(issue)
    .then(adv(4, 1)).then(consume).expect(s.stat == "refused" and s.launches == 0 and safe)

  run before_equality_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(receipt)
    .then(issue).then(adv(1, 1)).then(adv(1, 0)).then(adv(1, 0)).then(consume).expect(s.launches == 1 and safe)

  run regression_run = init.then(adv(1, 1)).then(reserve).then(rewind).then(stage).then(commit_claim(1))
    .expect(s.term == "timeout" and s.launches == 0 and safe)

  run lost_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(receipt).then(issue)
    .then(lose).then(consume).expect(s.stat == "refused" and s.launches == 0 and safe)

  run cancel_expiry_run = init.then(reserve).then(adv(4, 4)).then(cancel).then(stage).then(commit_claim(1))
    .expect(s.term == "cancelled" and s.launches == 0 and safe)

  run equality_claim_run = init.then(reserve).then(adv(4, 1)).then(stage).then(commit_claim(1))
    .expect(s.term == "timeout" and s.launches == 0 and safe)

  run lost_claim_run = init.then(reserve).then(lose).then(stage).then(commit_claim(1))
    .expect(s.term == "timeout" and s.launches == 0 and safe)

  run orphan_run = init.then(reserve).then(orphan).then(select_orphan)
    .expect(s.stat == "rejected" and s.chain == 2 and s.rev == 2 and safe)

  // Every replayed run ends on a completed step. A disabled step would leave a
  // state without variables in the trace, so the refusal is asserted on `can_issue`.
  run unknown_append_run = init.then(reserve).then(stage).then(commit_claim(0)).then(accept).then(receipt)
    .expect(s.phase == "dispatched" and s.chain == s.rev and s.rcpt == s.rev and not(s.acked)
      and not(can_issue(s)) and safe)

  // Model only and never replayed. The action itself is disabled in that state.
  run unknown_append_refused = init.then(reserve).then(stage).then(commit_claim(0)).then(accept).then(receipt)
    .then(issue.fail())

  run receipt_run = init.then(reserve).then(receipt).expect(s.rcpt == 2 and safe)

  run reopen_dispatch_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(reopen)
    .expect(s.term == "ambiguous" and s.right == "none" and s.launches == 0 and safe)

  run reopen_reserved_run = init.then(reserve).then(reopen).then(stage).then(commit_claim(1)).then(accept)
    .then(receipt).then(issue).then(consume).expect(s.launches == 1 and safe)

  run unsafe_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(replace(1, 0))
    .expect(s.stat == "blocked" and s.deny == "unsafe_effects" and safe)

  run replace_run = init.then(reserve).then(stage).then(commit_claim(1)).then(accept).then(receipt).then(issue)
    .then(consume).then(replace(1, 1)).then(stage).then(commit_claim(1)).then(accept).then(receipt).then(issue)
    .then(consume).expect(s.launches == 2 and s.repl == 1 and safe)
}
