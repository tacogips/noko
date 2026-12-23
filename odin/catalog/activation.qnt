module activation {
  // Launch admission beside definition changes for two workflows. A selection
  // holds a pin. Activation needs both preconditions and no pin. Definition
  // changes keep the active bit. `claim_wf` and `hide_wf` stand for states that
  // other owners of the catalog produce. `rollback_wf` is a transition whose
  // commit never happens.
  type Row = {
    present: bool, live: bool, owned: bool, claimed: bool, active: bool,
    seq: int, pins: int
  }
  type Pair = { a: Row, b: Row }
  type State = { rows: Pair, marker: bool, writes: int, status: str }
  // `inp` records every input so the production replay needs nothing else.
  type Inp = { op: str, wf: int, seq: int, was: bool, want: bool }
  var s: State
  var inp: Inp
  var prev: State

  pure val EMPTY: Row = {
    present: false, live: false, owned: false, claimed: false, active: true,
    seq: 0, pins: 0
  }

  pure def mk(o: str, w: int): Inp = { op: o, wf: w, seq: 0, was: false, want: false }
  pure def row_of(x: State, w: int): Row = if (w == 0) x.rows.a else x.rows.b
  pure def with_row(x: State, w: int, r: Row): State =
    if (w == 0) { ...x, rows: { ...x.rows, a: r } }
    else { ...x, rows: { ...x.rows, b: r } }
  pure def answer(x: State, st: str): State = { ...x, status: st }

  action init = all {
    s' = { rows: { a: EMPTY, b: EMPTY }, marker: false, writes: 0, status: "init" },
    prev' = { rows: { a: EMPTY, b: EMPTY }, marker: false, writes: 0, status: "init" },
    inp' = mk("init", 0)
  }

  action import_wf(w: int): bool = {
    val r = row_of(s, w)
    all {
      inp' = mk("import", w),
      prev' = s,
      s' = if (r.present) answer(s, "reserved")
           else answer(with_row(s, w, { ...EMPTY, present: true, live: true, owned: true, seq: 1 }), "ok")
    }
  }

  action select_wf(w: int, seq: int): bool = {
    val r = row_of(s, w)
    val st = if (not(r.present and r.live)) "missing"
             else if (seq != r.seq) "conflict"
             else if (not(r.active)) "inactive"
             else "ok"
    all {
      inp' = { ...mk("select", w), seq: seq },
      prev' = s,
      s' = if (st == "ok") answer(with_row(s, w, { ...r, pins: r.pins + 1 }), st)
           else answer(s, st)
    }
  }

  action finish_wf(w: int): bool = {
    val r = row_of(s, w)
    all {
      inp' = mk("finish", w),
      prev' = s,
      s' = if (r.pins > 0) answer(with_row(s, w, { ...r, pins: r.pins - 1 }), "ok")
           else answer(s, "missing")
    }
  }

  action claim_wf(w: int): bool = {
    val r = row_of(s, w)
    all {
      inp' = mk("claim", w),
      prev' = s,
      s' = if (r.present) answer(with_row(s, w, { ...r, claimed: not(r.claimed) }), "ok")
           else answer(s, "missing")
    }
  }

  action hide_wf(w: int): bool = {
    val r = row_of(s, w)
    all {
      inp' = mk("hide", w),
      prev' = s,
      s' = if (r.present) answer(with_row(s, w, { ...r, owned: not(r.owned) }), "ok")
           else answer(s, "missing")
    }
  }

  pure def toggle_status(r: Row, seq: int, was: bool): str =
    if (not(r.present and r.owned and r.live)) "missing"
    else if (r.claimed) "reserved"
    else if (seq != r.seq or was != r.active) "conflict"
    else if (r.pins > 0) "pinned"
    else "ok"

  action toggle_wf(w: int, seq: int, was: bool, want: bool): bool = {
    val r = row_of(s, w)
    val st = toggle_status(r, seq, was)
    val wrote = st == "ok" and want != r.active
    val changed = with_row(s, w, { ...r, active: want })
    all {
      inp' = { op: "toggle", wf: w, seq: seq, was: was, want: want },
      prev' = s,
      s' = if (wrote) { ...changed, marker: true, writes: s.writes + 1, status: st }
           else answer(s, st)
    }
  }

  action rollback_wf(w: int, seq: int, was: bool, want: bool): bool = {
    val st = toggle_status(row_of(s, w), seq, was)
    all {
      inp' = { op: "rollback", wf: w, seq: seq, was: was, want: want },
      prev' = s,
      s' = answer(s, st)
    }
  }

  pure def change_status(op: str, r: Row, seq: int): str =
    if (not(r.present)) "missing"
    else if (not(r.owned) or r.claimed) "reserved"
    else if (seq != r.seq) "conflict"
    else if (op != "restore" and not(r.live)) "missing"
    else if (op == "delete" and r.pins > 0) "pinned"
    else "ok"

  action change_wf(op: str, w: int, seq: int): bool = {
    val r = row_of(s, w)
    val st = change_status(op, r, seq)
    all {
      inp' = { ...mk(op, w), seq: seq },
      prev' = s,
      s' = if (st == "ok")
             answer(with_row(s, w, { ...r, seq: r.seq + 1, live: op != "delete" }), st)
           else answer(s, st)
    }
  }

  // Process exit drops every pin and keeps every stored bit.
  action reopen_wf = all {
    inp' = mk("reopen", 0),
    prev' = s,
    s' = { ...s, status: "ok", rows: { a: { ...s.rows.a, pins: 0 }, b: { ...s.rows.b, pins: 0 } } }
  }

  action step = {
    nondet w = oneOf(Set(0, 1))
    nondet seq = oneOf(Set(1, 2, 3))
    nondet was = oneOf(Set(false, true))
    nondet want = oneOf(Set(false, true))
    nondet op = oneOf(Set("update", "delete", "restore"))
    any {
      import_wf(w),
      select_wf(w, seq),
      finish_wf(w),
      claim_wf(w),
      hide_wf(w),
      toggle_wf(w, seq, was, want),
      rollback_wf(w, seq, was, want),
      change_wf(op, w, seq),
      reopen_wf
    }
  }

  def selection_admitted = (inp.op == "select" and s.status == "ok") implies {
    val r = row_of(s, inp.wf)
    r.live and r.active and r.seq == inp.seq
  }
  def isolated = (inp.op != "reopen" and inp.op != "init") implies
    row_of(s, 1 - inp.wf) == row_of(prev, 1 - inp.wf)
  def toggle_only_bit = (inp.op == "toggle") implies {
    val before = row_of(prev, inp.wf)
    row_of(s, inp.wf) == { ...before, active: row_of(s, inp.wf).active }
  }
  def bit_needs_toggle = (inp.op != "toggle" and inp.op != "init") implies (
    (s.rows.a.active == prev.rows.a.active or (inp.op == "import" and inp.wf == 0)) and
    (s.rows.b.active == prev.rows.b.active or (inp.op == "import" and inp.wf == 1))
  )
  def refusal_stable = (s.status != "ok" and inp.op != "init") implies
    (s.rows == prev.rows and s.writes == prev.writes and s.marker == prev.marker)
  def pinned_bit_fixed = (row_of(prev, inp.wf).pins > 0 and inp.op != "init") implies
    row_of(s, inp.wf).active == row_of(prev, inp.wf).active

  def safe = and {
    selection_admitted, isolated, toggle_only_bit, bit_needs_toggle,
    refusal_stable, pinned_bit_fixed
  }

  // Selection wins the race. The toggle waits for the pin to end.
  run select_first_run = init
    .then(import_wf(0))
    .then(select_wf(0, 1))
    .then(toggle_wf(0, 1, true, false))
    .expect(s.status == "pinned" and s.writes == 0 and safe)
    .then(finish_wf(0))
    .then(toggle_wf(0, 1, true, false))
    .then(select_wf(0, 1))
    .expect(s.status == "inactive" and s.writes == 1 and s.marker and safe)

  // The toggle wins the race. Reactivation permits a later selection.
  run toggle_first_run = init
    .then(import_wf(0))
    .then(toggle_wf(0, 1, true, false))
    .then(select_wf(0, 1))
    .expect(s.status == "inactive" and s.rows.a.pins == 0 and safe)
    .then(toggle_wf(0, 1, false, true))
    .then(select_wf(0, 1))
    .expect(s.status == "ok" and s.rows.a.pins == 1 and s.writes == 2 and safe)

  run stale_run = init
    .then(import_wf(0))
    .then(toggle_wf(0, 1, true, true))
    .expect(s.status == "ok" and s.writes == 0 and not(s.marker) and safe)
    .then(toggle_wf(0, 1, true, false))
    .then(toggle_wf(0, 1, true, false))
    .expect(s.status == "conflict" and s.writes == 1 and safe)
    .then(toggle_wf(0, 1, false, false))
    .expect(s.status == "ok" and s.writes == 1 and safe)
    .then(change_wf("update", 0, 1))
    .then(toggle_wf(0, 1, false, true))
    .expect(s.status == "conflict" and s.rows.a.seq == 2 and not(s.rows.a.active) and safe)

  run isolation_run = init
    .then(import_wf(0))
    .then(import_wf(1))
    .then(toggle_wf(0, 1, true, false))
    .then(select_wf(1, 1))
    .expect(s.status == "ok" and s.rows.b.active and safe)
    .then(change_wf("update", 0, 1))
    .then(change_wf("delete", 0, 2))
    .then(toggle_wf(0, 3, false, true))
    .expect(s.status == "missing" and safe)
    .then(change_wf("restore", 0, 3))
    .then(reopen_wf)
    .then(select_wf(0, 4))
    .expect(s.status == "inactive" and s.rows.b.active and safe)

  run refusal_run = init
    .then(toggle_wf(0, 1, true, false))
    .expect(s.status == "missing" and safe)
    .then(import_wf(0))
    .then(claim_wf(0))
    .then(toggle_wf(0, 9, true, false))
    .expect(s.status == "reserved" and safe)
    .then(hide_wf(0))
    .then(toggle_wf(0, 9, true, false))
    .expect(s.status == "missing" and safe)
    .then(hide_wf(0))
    .then(claim_wf(0))
    .then(rollback_wf(0, 1, true, false))
    .expect(s.status == "ok" and s.rows.a.active and s.writes == 0 and not(s.marker) and safe)
    .then(select_wf(0, 1))
    .expect(s.status == "ok" and safe)
}
