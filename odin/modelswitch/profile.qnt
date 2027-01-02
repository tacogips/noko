module profile {
  // Per-step launch-profile selection against a journal. Independent of
  // production code. Targets are catalog slots: 0 claude, 1 codex, 2 agy; the
  // sealed default is slot 1. Steps 1 and 2 are the agent steps of the plan;
  // step 3 is outside the plan. `rev` is the journal revision. Two clients
  // (`cl` 0 and 1) race `submit` (compare-and-set on the history length). A
  // Dispatch at revision `at` freezes the choice of the last row whose anchor
  // is strictly below `at`, else the default. `inp` carries every operation
  // and input so the production replay can drive odin/modelswitch from the
  // trace alone and compare every observable after every action.
  type Row = { anchor: int, steps: Set[int], target: int }
  type Disp = { step: int, at: int, chosen: int, inclusive: int, partial: int }
  type State = {
    rev: int, hist: List[Row], audit: List[Row], disp: List[Disp],
    used: Set[int], done: bool
  }
  type Inp = { op: str, ex: int, steps: Set[int], tg: int, sid: int, cl: int }
  var s: State
  var inp: Inp

  pure val catalog = Set(0, 1, 2)
  pure val plan = Set(1, 2)
  pure val dflt = 1

  pure def mk(o: str): Inp = { op: o, ex: 0, steps: Set(), tg: 0, sid: 0, cl: 0 }

  pure def choose(h: List[Row], step: int, d: int): int =
    h.foldl(dflt, (acc, r) => if (r.anchor < d and r.steps.contains(step)) r.target else acc)

  // Mutant: inclusive anchor, so a row landing at the Dispatch revision would
  // retroactively change a decision already taken.
  pure def choose_inclusive(h: List[Row], step: int, d: int): int =
    h.foldl(dflt, (acc, r) => if (r.anchor <= d and r.steps.contains(step)) r.target else acc)

  // Mutant: partial mask update, applying a row to its first step only.
  pure def choose_partial(h: List[Row], step: int, d: int): int =
    h.foldl(dflt, (acc, r) => if (r.anchor < d and r.steps.contains(step) and step == 1) r.target else acc)

  pure def desired(h: List[Row], step: int): int =
    h.foldl(dflt, (acc, r) => if (r.steps.contains(step)) r.target else acc)

  // Request validity independent of the bound: non-empty, inside the plan,
  // inside the catalog.
  pure def valid(steps: Set[int], target: int): bool =
    steps != Set() and steps.subseteq(plan) and catalog.contains(target)

  pure def changes(h: List[Row], steps: Set[int], target: int): bool =
    steps.filter(x => desired(h, x) != target) != Set()

  pure def accepts(st: State, ex: int, steps: Set[int], target: int): bool =
    not(st.done) and valid(steps, target) and ex == st.hist.length() and changes(st.hist, steps, target)

  pure def is_dup(st: State, ex: int, steps: Set[int], target: int): bool =
    valid(steps, target) and ex >= 0 and ex < st.hist.length() and
      st.hist.nth(ex).steps == steps and st.hist.nth(ex).target == target

  action init = all {
    s' = { rev: 1, hist: List(), audit: List(), disp: List(), used: Set(), done: false },
    inp' = mk("init")
  }

  action poll: bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1 },
    inp' = mk("poll")
  }

  action reserve(sid: int): bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1 },
    inp' = { ...mk("reserve"), sid: sid }
  }

  // Owner reopen (recovery) is journal progress that never touches history.
  action reopen: bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1 },
    inp' = mk("reopen")
  }

  action dispatch(sid: int): bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1,
      disp: s.disp.append({ step: sid, at: s.rev + 1,
        chosen: choose(s.hist, sid, s.rev + 1),
        inclusive: choose_inclusive(s.hist, sid, s.rev + 1),
        partial: choose_partial(s.hist, sid, s.rev + 1) }),
      used: s.used.union(Set(choose(s.hist, sid, s.rev + 1))) },
    inp' = { ...mk("dispatch"), sid: sid }
  }

  action finish: bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1, done: true },
    inp' = mk("finish")
  }

  action stop: bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1, done: true },
    inp' = mk("stop")
  }

  // Compare-and-set append of one atomic mask. Anchors the journal revision
  // observed under the short lock.
  action submit(cl: int, expected: int, steps: Set[int], target: int): bool = all {
    accepts(s, expected, steps, target),
    s.hist.length() < 3,
    s' = { ...s,
      hist: s.hist.append({ anchor: s.rev, steps: steps, target: target }),
      audit: s.audit.append({ anchor: s.rev, steps: steps, target: target }) },
    inp' = { op: "submit", ex: expected, steps: steps, tg: target, sid: 0, cl: cl }
  }

  // Exact retry returns the original result without writing, even after later
  // rows and after termination.
  action retry(cl: int, expected: int, steps: Set[int], target: int): bool = all {
    is_dup(s, expected, steps, target),
    s' = s,
    inp' = { op: "retry", ex: expected, steps: steps, tg: target, sid: 0, cl: cl }
  }

  // Everything else is refused with no state change: stale, future, terminal,
  // empty, outside the plan or catalog, and all-no-op requests.
  action reject(cl: int, expected: int, steps: Set[int], target: int): bool = all {
    not(accepts(s, expected, steps, target)),
    not(is_dup(s, expected, steps, target)),
    s' = s,
    inp' = { op: "reject", ex: expected, steps: steps, tg: target, sid: 0, cl: cl }
  }

  // Mutant: lost update, overwriting a row ignoring the expected revision.
  action set_unchecked(expected: int, steps: Set[int], target: int): bool = all {
    not(s.done),
    expected >= 0, expected < s.hist.length(),
    s' = { ...s, hist: s.hist.replaceAt(expected, { anchor: s.rev, steps: steps, target: target }) },
    inp' = { op: "set_unchecked", ex: expected, steps: steps, tg: target, sid: 0, cl: 0 }
  }

  // Mutant: an unsealed target (slot 3) launches.
  action dispatch_unsealed(sid: int): bool = all {
    not(s.done), s.rev < 7,
    s' = { ...s, rev: s.rev + 1,
      disp: s.disp.append({ step: sid, at: s.rev + 1, chosen: 3, inclusive: 3, partial: 3 }),
      used: s.used.union(Set(3)) },
    inp' = { ...mk("dispatch_unsealed"), sid: sid }
  }

  action step = {
    nondet st = oneOf(Set(1, 2))
    nondet sel = oneOf(Set(Set(1), Set(2), Set(1, 2), Set(3), Set()))
    nondet tg = oneOf(Set(0, 1, 2))
    nondet ex = oneOf(Set(0, 1, 2))
    nondet cl = oneOf(Set(0, 1))
    any {
      poll, reserve(st), reopen, dispatch(st), finish, stop,
      submit(cl, ex, sel, tg), retry(cl, ex, sel, tg), reject(cl, ex, sel, tg)
    }
  }

  def prefix_ok = s.disp.indices().forall(i =>
    s.disp.nth(i).chosen == choose(s.hist, s.disp.nth(i).step, s.disp.nth(i).at))
  def inclusive_ok = s.disp.indices().forall(i =>
    s.disp.nth(i).inclusive == choose_inclusive(s.hist, s.disp.nth(i).step, s.disp.nth(i).at))
  def partial_ok = s.disp.indices().forall(i =>
    s.disp.nth(i).partial == choose(s.hist, s.disp.nth(i).step, s.disp.nth(i).at))
  def cas_ok = s.hist == s.audit and s.hist.length() <= 3
  def anchors_ok = s.hist.indices().forall(i =>
    s.hist.nth(i).anchor >= 1 and s.hist.nth(i).anchor <= s.rev and
    (i == 0 or s.hist.nth(i - 1).anchor <= s.hist.nth(i).anchor))
  def member_ok = s.used.subseteq(catalog)
  def rows_ok = s.hist.indices().forall(i =>
    valid(s.hist.nth(i).steps, s.hist.nth(i).target))

  def safe = and { prefix_ok, cas_ok, anchors_ok, member_ok, rows_ok, s.rev >= 1, s.rev <= 7 }

  // The default applies before any row; a mask updates both steps atomically
  // and only for later dispatches. A dispatch at the anchor still sees the old
  // choice (equal anchors are legal and invisible).
  run atomic_run = init.then(dispatch(1)).then(submit(0, 0, Set(1, 2), 2)).then(dispatch(1)).then(dispatch(2))
    .expect(s.disp.nth(0).chosen == 1 and s.disp.nth(1).chosen == 2 and s.disp.nth(2).chosen == 2 and safe)
  // Two rows share one anchor (legal); the later one wins for the next
  // dispatch, and the dispatch taken at that anchor kept the default.
  run equal_anchor_run = init.then(dispatch(1)).then(submit(0, 0, Set(1), 2)).then(submit(1, 1, Set(1), 0))
    .then(dispatch(1)).then(dispatch(2))
    .expect(s.disp.nth(0).chosen == 1 and s.disp.nth(1).chosen == 0 and s.disp.nth(2).chosen == 1
      and s.hist.nth(0).anchor == s.hist.nth(1).anchor and safe)
  // Two clients race one revision: the first wins, the second is refused, the
  // winner's exact retry is a no-op and the sibling step is untouched.
  run race_run = init.then(submit(0, 0, Set(1), 2)).then(reject(1, 0, Set(1), 0)).then(retry(0, 0, Set(1), 2))
    .then(dispatch(1)).then(dispatch(2))
    .expect(s.hist.length() == 1 and s.disp.nth(0).chosen == 2 and s.disp.nth(1).chosen == 1 and safe)
  // Stop and reopen: reopen leaves a frozen choice alone; an exact retry still
  // succeeds after termination while a new request is refused.
  run stop_run = init.then(submit(0, 0, Set(2), 0)).then(reopen).then(dispatch(2)).then(stop)
    .then(retry(1, 0, Set(2), 0)).then(reject(0, 1, Set(1), 2))
    .expect(s.done and s.disp.nth(0).chosen == 0 and s.hist.length() == 1 and safe)
  run reject_run = init.then(reject(0, 0, Set(), 0)).then(reject(0, 0, Set(3), 0)).then(reject(0, 0, Set(1), 1))
    .then(reject(0, 1, Set(1), 2)).expect(s.hist.length() == 0 and safe)

  // Checked counterexamples: each mutant violates exactly the named invariant.
  run inclusive_counterexample_run = init.then(dispatch(1)).then(submit(0, 0, Set(1), 2))
    .expect(not(inclusive_ok) and safe)
  run partial_counterexample_run = init.then(submit(0, 0, Set(1, 2), 2)).then(dispatch(2))
    .expect(not(partial_ok) and safe)
  run lost_update_counterexample_run = init.then(submit(0, 0, Set(1), 2))
    .then(set_unchecked(0, Set(1), 0)).expect(not(cas_ok))
  run unsealed_counterexample_run = init.then(dispatch_unsealed(1)).expect(not(member_ok))
}
