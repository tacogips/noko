module model {
  // Model selection against a journal. `rev` is the journal revision. Two
  // clients may race `submit` (compare-and-set on the history length); the owner
  // appends Dispatch records. A Dispatch at revision `at` freezes the choice
  // of the last request whose anchor is strictly below `at`. Targets: 0 is
  // the sealed base model, 1 the one sealed alternate. 2 is never sealed.
  // `inp` carries each step's operation and inputs so a production replay
  // runner can drive odin/modelswitch from the trace alone.
  type Row = { anchor: int, steps: Set[int], target: int }
  type Disp = { step: int, at: int, chosen: int, inclusive: int }
  type State = {
    rev: int, hist: List[Row], audit: List[Row], disp: List[Disp],
    used: Set[int], done: bool
  }
  type Inp = { op: str, ex: int, steps: Set[int], tg: int, sid: int }
  var s: State
  var inp: Inp

  pure val sealed = Set(0, 1)

  pure def mk(o: str): Inp = { op: o, ex: 0, steps: Set(), tg: 0, sid: 0 }

  pure def choose(h: List[Row], step: int, d: int): int =
    h.foldl(0, (acc, r) => if (r.anchor < d and r.steps.contains(step)) r.target else acc)

  // Mutant: the anchor is inclusive, so a request landing at the Dispatch
  // revision would retroactively change a decision already taken.
  pure def choose_inclusive(h: List[Row], step: int, d: int): int =
    h.foldl(0, (acc, r) => if (r.anchor <= d and r.steps.contains(step)) r.target else acc)

  pure def desired(h: List[Row], step: int): int =
    h.foldl(0, (acc, r) => if (r.steps.contains(step)) r.target else acc)

  action init = all {
    s' = { rev: 1, hist: List(), audit: List(), disp: List(), used: Set(), done: false },
    inp' = mk("init")
  }

  // Journal progress that is neither a request nor a Dispatch (Poll).
  action poll: bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1 },
    inp' = mk("poll")
  }

  // Reserve and start of a step, and an owner reopen (recovery): journal
  // progress that never touches the history. Frozen choices stay frozen.
  action reserve(sid: int): bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1 },
    inp' = { ...mk("reserve"), sid: sid }
  }

  action start(sid: int): bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1 },
    inp' = { ...mk("start"), sid: sid }
  }

  action reopen: bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1 },
    inp' = mk("reopen")
  }

  action dispatch(sid: int): bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1,
      disp: s.disp.append({ step: sid, at: s.rev + 1,
        chosen: choose(s.hist, sid, s.rev + 1),
        inclusive: choose_inclusive(s.hist, sid, s.rev + 1) }),
      used: s.used.union(Set(choose(s.hist, sid, s.rev + 1))) },
    inp' = { ...mk("dispatch"), sid: sid }
  }

  action finish: bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1, done: true },
    inp' = mk("finish")
  }

  // Cancellation commits a terminal head like finish does.
  action cancel: bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1, done: true },
    inp' = mk("cancel")
  }

  // Compare-and-set append. Anchors at the journal revision observed under
  // the short lock. Terminal heads, stale/future revisions, exhausted
  // histories and all-no-op sets leave the state untouched (no transition).
  action submit(expected: int, steps: Set[int], target: int): bool = all {
    not(s.done),
    expected == s.hist.length(),
    s.hist.length() < 3,
    steps != Set(),
    target == 0 or target == 1,
    steps.filter(x => desired(s.hist, x) != target) != Set(),
    s' = { ...s,
      hist: s.hist.append({ anchor: s.rev, steps: steps, target: target }),
      audit: s.audit.append({ anchor: s.rev, steps: steps, target: target }) },
    inp' = { op: "submit", ex: expected, steps: steps, tg: target, sid: 0 }
  }

  // Mutant: stale overwrite ignoring the expected revision.
  action set_unchecked(expected: int, steps: Set[int], target: int): bool = all {
    not(s.done),
    expected >= 0, expected < s.hist.length(),
    s' = { ...s, hist: s.hist.replaceAt(expected, { anchor: s.rev, steps: steps, target: target }) },
    inp' = { op: "set_unchecked", ex: expected, steps: steps, tg: target, sid: 0 }
  }

  // Mutant: grant bypass, launching with a model that was never sealed.
  action dispatch_unsealed(sid: int): bool = all {
    not(s.done), s.rev < 6,
    s' = { ...s, rev: s.rev + 1,
      disp: s.disp.append({ step: sid, at: s.rev + 1, chosen: 2, inclusive: 2 }),
      used: s.used.union(Set(2)) },
    inp' = { ...mk("dispatch_unsealed"), sid: sid }
  }

  action step = {
    nondet st = oneOf(Set(1, 2))
    nondet sel = oneOf(Set(Set(1), Set(2), Set(1, 2)))
    nondet tg = oneOf(Set(0, 1))
    nondet ex = oneOf(Set(0, 1, 2))
    any { poll, reserve(st), start(st), reopen, dispatch(st), finish, cancel, submit(ex, sel, tg) }
  }

  // Every frozen decision equals the strict rule applied to the final history.
  def prefix_ok = s.disp.indices().forall(i =>
    s.disp.nth(i).chosen == choose(s.hist, s.disp.nth(i).step, s.disp.nth(i).at))
  def inclusive_ok = s.disp.indices().forall(i =>
    s.disp.nth(i).inclusive == choose_inclusive(s.hist, s.disp.nth(i).step, s.disp.nth(i).at))
  def cas_ok = s.hist == s.audit and s.hist.length() <= 3
  def anchors_ok = s.hist.indices().forall(i =>
    s.hist.nth(i).anchor >= 1 and s.hist.nth(i).anchor <= s.rev and
    (i == 0 or s.hist.nth(i - 1).anchor <= s.hist.nth(i).anchor))
  def grant_ok = s.used.subseteq(sealed)
  def dispatch_after_request_ok = s.disp.indices().forall(i => s.disp.nth(i).at >= 2)

  def safe = and {
    prefix_ok, cas_ok, anchors_ok, grant_ok, dispatch_after_request_ok,
    s.rev >= 1, s.rev <= 6
  }

  // A request anchored before a Dispatch is used by the next Dispatch, never
  // by the one already taken; the other step keeps the base model.
  run prefix_run = init.then(dispatch(1)).then(submit(0, Set(1, 2), 1)).then(dispatch(1)).then(dispatch(2))
    .expect(s.disp.nth(0).chosen == 0 and s.disp.nth(1).chosen == 1 and s.disp.nth(2).chosen == 1 and safe)
  run poll_run = init.then(submit(0, Set(1), 1)).then(dispatch(2)).then(dispatch(1)).then(submit(1, Set(1), 0))
    .then(dispatch(1)).expect(s.disp.nth(0).chosen == 0 and s.disp.nth(1).chosen == 1
      and s.disp.nth(2).chosen == 0 and safe)
  // Reserve/start/reopen between request and dispatch do not change the
  // frozen choice; a cancel then makes the head terminal.
  run reopen_cancel_run = init.then(reserve(1)).then(start(1)).then(submit(0, Set(1), 1)).then(reopen)
    .then(dispatch(1)).then(cancel).expect(s.done and s.disp.nth(0).chosen == 1 and safe)
  run terminal_run = init.then(dispatch(1)).then(finish).then(submit(0, Set(1), 1)).fail()
  run cancel_terminal_run = init.then(cancel).then(submit(0, Set(1), 1)).fail()
  run terminal_state_run = init.then(submit(0, Set(1), 1)).then(finish).expect(s.done and s.hist.length() == 1 and safe)
  run stale_run = init.then(submit(0, Set(1), 1)).then(submit(0, Set(2), 1)).fail()
  run noop_run = init.then(submit(0, Set(1), 0)).fail()
  run future_run = init.then(submit(1, Set(1), 1)).fail()

  // Checked counterexamples: each mutant leaves the restored invariants intact
  // in the production rule and violates the named one here.
  run inclusive_counterexample_run = init.then(dispatch(1)).then(submit(0, Set(1), 1))
    .expect(not(inclusive_ok) and safe)
  run stale_overwrite_counterexample_run = init.then(submit(0, Set(1), 1))
    .then(set_unchecked(0, Set(1), 0)).expect(not(cas_ok))
  run grant_bypass_counterexample_run = init.then(dispatch_unsealed(1)).expect(not(grant_ok))
}
