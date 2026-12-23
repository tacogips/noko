// Two owners and two families of local session maintenance
// (docs/migration/noko-session-maintenance.md). The decisions are written here
// independently of odin/sessionmaintenance. Every state keeps the input of the
// action that produced it, so a replay drives production from inputs alone.
module session_maintenance {
  type Input = { op: str, fam: int, owner: int, expected: int, apply: bool,
    expired: bool, old: bool, task: bool, marker: str, exclusive: bool, fault: bool,
    localRow: bool, blocked: bool }
  // One row of the configured database.
  type Row = { updated: int, running: bool }
  type Family = { rev: int, terminal: bool, present: bool, kept: bool }

  var inp: Input
  var fams: List[Family]
  var holder: int
  var reason: str
  var keep: str
  var remaining: int
  var row: Row

  pure def blank(o: str): Input =
    { op: o, fam: 0, owner: 0, expected: 0, apply: false, expired: false, old: false,
      task: false, marker: "absent", exclusive: false, fault: false,
      localRow: false, blocked: false }

  pure def keepOf(marker: str, exclusive: bool): str =
    if (marker == "foreign") "artifactOwnedByAnotherStore"
    else if (marker == "unreadable") "artifactOwnerUnreadable"
    else if (marker == "absent" and not(exclusive)) "artifactRootNotBoundToStore"
    else ""

  action init = all {
    inp' = blank("init"),
    fams' = List({ rev: 1, terminal: false, present: true, kept: false },
                 { rev: 1, terminal: true, present: true, kept: false }),
    holder' = 0,
    reason' = "",
    keep' = "",
    remaining' = 1,
    row' = { updated: 1, running: true },
  }

  action acquire(o: int): bool = all {
    holder == 0,
    inp' = { ...blank("acquire"), owner: o },
    holder' = o,
    fams' = fams, reason' = "", keep' = "", remaining' = remaining, row' = row,
  }

  // Release, crash and reopen all drop ownership and keep durable state.
  action reopen = all {
    inp' = blank("reopen"),
    holder' = 0,
    fams' = fams, reason' = "", keep' = "", remaining' = remaining, row' = row,
  }

  // Another writer publishes a terminal head between discovery and ownership.
  action race(f: int): bool = all {
    holder == 0,
    not(fams.nth(f).terminal),
    inp' = { ...blank("race"), fam: f },
    fams' = fams.replaceAt(f, { ...fams.nth(f), rev: fams.nth(f).rev + 1, terminal: true }),
    holder' = holder, reason' = "", keep' = "", remaining' = remaining, row' = row,
  }

  // Another writer advances the row between selection and the fenced write.
  action sqliteTouch = all {
    row.running,
    row.updated < 3,
    inp' = blank("sqliteTouch"),
    row' = { ...row, updated: row.updated + 1 },
    holder' = holder, fams' = fams, reason' = "", keep' = "", remaining' = remaining,
  }

  action sqliteReconcile(seen: int, localRow: bool, blocked: bool, old: bool, apply: bool): bool = {
    val outcome =
      if (not(localRow)) "protected"
      else if (blocked) "lockedOrRetired"
      else if (seen != row.updated) "changed"
      else if (not(row.running) or not(old)) "protected"
      else "candidate"
    all {
      inp' = { ...blank("sqliteReconcile"), expected: seen, localRow: localRow,
        blocked: blocked, old: old, apply: apply },
      reason' = outcome,
      row' = if (outcome == "candidate" and apply)
        { updated: row.updated + 1, running: false } else row,
      holder' = holder, fams' = fams, keep' = "", remaining' = remaining,
    }
  }

  action reconcile(f: int, o: int, expected: int, expired: bool, old: bool, task: bool, apply: bool): bool = {
    val fam = fams.nth(f)
    val outcome =
      if (holder != o) "locked"
      else if (expected != fam.rev) "changed"
      else if (fam.terminal or not(expired) or not(old) or task) "protected"
      else "candidate"
    all {
      inp' = { ...blank("reconcile"), fam: f, owner: o, expected: expected, expired: expired,
        old: old, task: task, apply: apply },
      reason' = outcome,
      fams' = if (outcome == "candidate" and apply)
        fams.replaceAt(f, { ...fam, rev: fam.rev + 1, terminal: true }) else fams,
      holder' = holder, keep' = "", remaining' = remaining, row' = row,
    }
  }

  // A fault stands for a failed rename or sync and rolls the removal back.
  action prune(f: int, o: int, expected: int, old: bool, task: bool, marker: str,
      exclusive: bool, apply: bool, fault: bool): bool = {
    val fam = fams.nth(f)
    val outcome =
      if (holder != o) "locked"
      else if (expected != fam.rev) "changed"
      else if (not(fam.terminal) or task or not(old)) "protected"
      else if (not(fam.present)) "absent"
      else if (keepOf(marker, exclusive) != "") "kept"
      else if (remaining == 0) "limit"
      else "eligible"
    val updated =
      if (outcome == "kept" and apply) { ...fam, kept: true }
      else if (outcome == "eligible" and apply and not(fault)) { ...fam, present: false, kept: false }
      else fam
    all {
      inp' = { ...blank("prune"), fam: f, owner: o, expected: expected, old: old, task: task,
        marker: marker, exclusive: exclusive, apply: apply, fault: fault },
      reason' = outcome,
      keep' = if (outcome == "kept") keepOf(marker, exclusive) else "",
      remaining' = if (outcome == "eligible") remaining - 1 else remaining,
      fams' = fams.replaceAt(f, updated),
      holder' = holder, row' = row,
    }
  }

  action step = any {
    nondet o = Set(1, 2).oneOf()
    acquire(o),
    reopen,
    nondet f = Set(0, 1).oneOf()
    race(f),
    nondet f = Set(0, 1).oneOf()
    nondet o = Set(1, 2).oneOf()
    nondet expected = Set(1, 2).oneOf()
    nondet expired = Set(true, false).oneOf()
    nondet old = Set(true, false).oneOf()
    nondet task = Set(true, false).oneOf()
    nondet apply = Set(true, false).oneOf()
    reconcile(f, o, expected, expired, old, task, apply),
    nondet f = Set(0, 1).oneOf()
    nondet o = Set(1, 2).oneOf()
    nondet expected = Set(1, 2).oneOf()
    nondet old = Set(true, false).oneOf()
    nondet task = Set(true, false).oneOf()
    nondet marker = Set("absent", "matched", "foreign", "unreadable").oneOf()
    nondet exclusive = Set(true, false).oneOf()
    nondet apply = Set(true, false).oneOf()
    nondet fault = Set(true, false).oneOf()
    prune(f, o, expected, old, task, marker, exclusive, apply, fault),
    sqliteTouch,
    nondet seen = Set(1, 2, 3).oneOf()
    nondet localRow = Set(true, false).oneOf()
    nondet blocked = Set(true, false).oneOf()
    nondet old = Set(true, false).oneOf()
    nondet apply = Set(true, false).oneOf()
    sqliteReconcile(seen, localRow, blocked, old, apply),
  }

  val removalKeepsHistory = fams.indices().forall(i => not(fams.nth(i).present) implies fams.nth(i).terminal)
  val oneAppend = fams.indices().forall(i => fams.nth(i).rev <= 2)
  // A stale or refused selection never stalls a row, and a stall happens once.
  val sqliteFenced = not(row.running) implies row.updated >= 2
  val inv = removalKeepsHistory and oneAppend and remaining >= 0 and sqliteFenced and row.updated <= 4

  run commitTest =
    init.then(acquire(1)).then(reconcile(0, 1, 1, true, true, false, true))
      .expect(reason == "candidate" and fams.nth(0).rev == 2 and fams.nth(0).terminal)
  run previewTest =
    init.then(acquire(1)).then(reconcile(0, 1, 1, true, true, false, false))
      .expect(reason == "candidate" and fams.nth(0).rev == 1)
  run lockedTest =
    init.then(acquire(1)).then(reconcile(0, 2, 1, true, true, false, true))
      .expect(reason == "locked" and fams.nth(0).rev == 1)
  run staleRevisionTest =
    init.then(race(0)).then(acquire(1)).then(reconcile(0, 1, 1, true, true, false, true))
      .expect(reason == "changed" and fams.nth(0).rev == 2)
  run protectedTest =
    init.then(acquire(1)).then(reconcile(0, 1, 1, false, true, false, true))
      .expect(reason == "protected" and fams.nth(0).rev == 1)
  run foreignMarkerTest =
    init.then(acquire(1)).then(prune(1, 1, 1, true, false, "foreign", true, true, false))
      .expect(reason == "kept" and fams.nth(1).present and fams.nth(1).kept and remaining == 1)
  run unboundTest =
    init.then(acquire(2)).then(prune(1, 2, 1, true, false, "absent", false, true, false))
      .expect(keep == "artifactRootNotBoundToStore" and fams.nth(1).present)
  run unreadableMarkerTest =
    init.then(acquire(1)).then(prune(1, 1, 1, true, false, "unreadable", true, true, false))
      .expect(keep == "artifactOwnerUnreadable" and fams.nth(1).present and remaining == 1)
  run linkedTaskTest =
    init.then(acquire(1)).then(prune(1, 1, 1, true, true, "matched", true, true, false))
      .expect(reason == "protected" and fams.nth(1).present and remaining == 1)
  run limitTest =
    init.then(acquire(1)).then(prune(1, 1, 1, true, false, "matched", false, false, false))
      .then(prune(1, 1, 1, true, false, "matched", false, true, false))
      .expect(reason == "limit" and fams.nth(1).present)
  run rollbackTest =
    init.then(acquire(1)).then(prune(1, 1, 1, true, false, "matched", false, true, true))
      .expect(reason == "eligible" and fams.nth(1).present)
  run reopenRetryTest =
    init.then(acquire(1)).then(reconcile(0, 1, 1, true, true, false, true)).then(reopen)
      .then(acquire(2)).then(reconcile(0, 2, 2, true, true, false, true))
      .expect(reason == "protected" and fams.nth(0).rev == 2)
  run removedThenAbsentTest =
    init.then(acquire(1)).then(prune(1, 1, 1, true, false, "absent", true, true, false))
      .then(prune(1, 1, 1, true, false, "absent", true, true, false))
      .expect(reason == "absent" and not(fams.nth(1).present) and remaining == 0)
  run sqliteCommitTest =
    init.then(sqliteReconcile(1, true, false, true, true))
      .expect(reason == "candidate" and row.updated == 2 and not(row.running))
      .then(sqliteReconcile(2, true, false, true, true))
      .expect(reason == "protected" and row.updated == 2)
  run sqlitePreviewTest =
    init.then(sqliteReconcile(1, true, false, true, false))
      .expect(reason == "candidate" and row.running)
  run sqliteStaleTest =
    init.then(sqliteTouch).then(sqliteReconcile(1, true, false, true, true))
      .expect(reason == "changed" and row.running)
  run sqliteLockedTest =
    init.then(sqliteReconcile(1, true, true, true, true))
      .expect(reason == "lockedOrRetired" and row.running)
}
