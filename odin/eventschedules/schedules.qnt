// Quint model of the workflow event schedule leaves
// (docs/migration/noko-events-scheduled-sources.md). The file holds three
// ordered sources: cron 1, webhook 2 and cron 3. Id 4 is unknown. A cancel is
// split into a locked snapshot and a commit, so contention, an intervening
// edit, a precommit fault and a directory sync fault are observable.
//
// rows lists the source ordinals of a result as decimal digits. marks holds
// one digit per row, 1 for active with a next time and 2 for paused without.
// Fault 0 is none, 1 fails before the rename and 2 fails the directory sync.
// Every state records the operation and its inputs. odin/eventschedules/replay
// rebuilds each state from the inputs through production decisions.
module schedules {
  type Inp = { op: str, id: int, arg: int }

  type St = {
    pa: bool, pb: bool, rev: int, valid: bool, owned: bool,
    held: bool, snap: int, tgt: int, durable: bool,
    res: str, rows: int, marks: int, probe: int
  }

  var inp: Inp
  var st: St

  pure val initSt: St = {
    pa: false, pb: false, rev: 0, valid: true, owned: true,
    held: false, snap: 0, tgt: 0, durable: true,
    res: "init", rows: 0, marks: 0, probe: 0
  }

  pure def reply(s: St, r: str): St = { ...s, res: r, rows: 0, marks: 0, probe: 0 }
  pure def mark(paused: bool): int = if (paused) 2 else 1
  pure def isCron(i: int): bool = i == 1 or i == 3
  pure def pausedAt(s: St, i: int): bool = if (i == 1) s.pa else s.pb
  pure def shown(s: St, r: str, i: int): St = { ...reply(s, r), rows: i, marks: mark(pausedAt(s, i)) }

  pure def readGate(s: St): str = if (not(s.owned)) "unsafe" else if (not(s.valid)) "invalid" else "ok"

  pure def listed(s: St): St =
    if (readGate(s) != "ok") reply(s, readGate(s))
    else { ...reply(s, "ok"), rows: 13, marks: mark(s.pa) * 10 + mark(s.pb) }

  pure def inspected(s: St, i: int): St =
    if (readGate(s) != "ok") reply(s, readGate(s))
    else if (not(isCron(i))) reply(s, "not_found")
    else shown(s, "ok", i)

  pure def begun(s: St, i: int, fault: int): St =
    if (not(s.owned)) reply(s, "unsafe")
    else if (s.held) reply(s, "busy")
    else if (not(s.valid)) reply(s, "invalid")
    else if (not(isCron(i))) reply(s, "not_found")
    else if (pausedAt(s, i))
      if (fault == 2) { ...reply(s, "unknown"), durable: false }
      else { ...shown(s, "ok", i), durable: true }
    else { ...reply(s, "staged"), held: true, snap: s.rev, tgt: i }

  pure def applied(s: St): St =
    if (s.tgt == 1) { ...s, held: false, pa: true, rev: s.rev + 1 }
    else { ...s, held: false, pb: true, rev: s.rev + 1 }

  pure def committed(s: St, fault: int): St =
    if (fault == 1) reply({ ...s, held: false }, "write_failed")
    else if (s.snap != s.rev or not(s.owned)) reply({ ...s, held: false }, "stale")
    else if (fault == 2) { ...reply(applied(s), "unknown"), durable: false }
    else { ...shown(applied(s), "ok", s.tgt), durable: true }

  pure def within(d: int): int = if (d == 1 or d == 2) 1 else 0
  pure def bit(b: int, w: int): bool = (b / w) % 2 == 1
  // Bits from high to low: day restricted, weekday restricted, day hit, weekday hit.
  pure def chosen(b: int): int =
    if ((bit(b, 8) and bit(b, 2)) or (bit(b, 4) and bit(b, 1)) or (not(bit(b, 8)) and not(bit(b, 4)))) 1 else 0
  // Observation at second 59, 60 or 61 of an every minute schedule.
  pure def following(o: int): int = if (o == 0) 60 else 120

  action record(op: str, i: int, arg: int, s: St): bool = all {
    inp' = { op: op, id: i, arg: arg },
    st' = s,
  }

  action init = record("init", 0, 0, initSt)
  action doList = record("list", 0, 0, listed(st))
  action doInspect(i: int): bool = record("inspect", i, 0, inspected(st, i))
  action doBegin(i: int, fault: int): bool = record("begin", i, fault, begun(st, i, fault))
  action doCommit(fault: int): bool = all {
    st.held,
    record("commit", 0, fault, committed(st, fault)),
  }
  action doEdit = record("edit", 0, 0, { ...reply(st, "edited"), rev: st.rev + 1 })
  // Kind 1 is an invalid document, kind 2 a foreign owner.
  action doBreak(kind: int): bool = record("break", 0, kind,
    if (kind == 1) { ...reply(st, "broken"), valid: false, rev: st.rev + 1 }
    else { ...reply(st, "broken"), owned: false })
  action doRepair = record("repair", 0, 0,
    { ...reply(st, "repaired"), valid: true, owned: true, rev: if (st.valid) st.rev else st.rev + 1 })
  // Distances 0, 1, H and H + 1.
  action doHorizon(d: int): bool = record("horizon", 0, d, { ...reply(st, "probe"), probe: within(d) })
  action doDay(b: int): bool = record("day", 0, b, { ...reply(st, "probe"), probe: chosen(b) })
  action doBoundary(o: int): bool = record("boundary", 0, o, { ...reply(st, "probe"), probe: following(o) })

  action step = {
    nondet i = 1.to(4).oneOf()
    nondet fault = 0.to(2).oneOf()
    nondet kind = 1.to(2).oneOf()
    nondet d = 0.to(3).oneOf()
    nondet b = 0.to(15).oneOf()
    nondet o = 0.to(2).oneOf()
    any {
      doList, doInspect(i), doBegin(i, fault), doCommit(fault), doEdit,
      doBreak(kind), doRepair, doHorizon(d), doDay(b), doBoundary(o),
    }
  }

  val safe: bool = and {
    st.rows == 0 or st.rows == 1 or st.rows == 3 or st.rows == 13,
    st.snap <= st.rev,
    st.res == "unknown" implies not(st.durable),
    st.res == "staged" implies st.held,
    st.res == "stale" implies not(st.held),
  }

  run list_run = init.then(doList).then(doInspect(1)).then(doInspect(3)).then(doList)
  run missing_run = init.then(doInspect(2)).then(doInspect(4)).then(doBegin(2, 0)).then(doBegin(4, 0))
  run cancel_run = init.then(doBegin(3, 0)).then(doCommit(0)).then(doList).then(doBegin(3, 0)).then(doInspect(3))
  run first_cancel_run = init.then(doBegin(1, 0)).then(doCommit(0)).then(doInspect(1))
  run refusal_run = init.then(doBreak(1)).then(doList).then(doBegin(1, 0)).then(doRepair)
    .then(doBreak(2)).then(doBegin(1, 0)).then(doList).then(doRepair).then(doList)
  run contention_run = init.then(doBegin(1, 0)).then(doBegin(3, 0)).then(doCommit(0))
    .then(doBegin(3, 0)).then(doCommit(0)).then(doList)
  run stale_run = init.then(doBegin(1, 0)).then(doEdit).then(doCommit(0)).then(doList)
  run precommit_run = init.then(doBegin(1, 0)).then(doCommit(1)).then(doList).then(doBegin(1, 0)).then(doCommit(0))
  run sync_run = init.then(doBegin(1, 0)).then(doCommit(2)).then(doList).then(doBegin(1, 2)).then(doBegin(1, 0))
  run horizon_run = init.then(doHorizon(0)).then(doHorizon(1)).then(doHorizon(2)).then(doHorizon(3))
  run day_run = init.then(doDay(14)).then(doDay(13)).then(doDay(12)).then(doDay(10)).then(doDay(5)).then(doDay(1)).then(doDay(0))
  run boundary_run = init.then(doBoundary(0)).then(doBoundary(1)).then(doBoundary(2))
}
