module model {
  // Local profile settings lifecycle: private create, expected-revision set,
  // external changes of the file, reload into a process, failures, and reopen.
  // `s` holds the disk (present, valid, rev, rs, ar), the admitted in-process
  // snapshot (adm, mrev, mrs, mar) and the last stable reason. `inp` carries
  // every step's operation and inputs so a production replay runner can drive
  // odin/localconfig from the trace alone. Leaf ids: 0 stored default, 1 alpha,
  // 2 beta, 3 gamma, 10 runs (the run_store default), 11 artifacts (the
  // artifact_root default).
  type S = {
    present: bool, valid: bool, rev: int, rs: int, ar: int,
    adm: bool, mrev: int, mrs: int, mar: int, reason: str
  }
  type Inp = { op: str, ex: int, key: int, vl: int, rev: int, rs: int, ar: int, f: int }
  var s: S
  var inp: Inp

  pure def mk(o: str): Inp = { op: o, ex: 0, key: 0, vl: 0, rev: 0, rs: 0, ar: 0, f: 0 }
  pure def eff_rs(x: int): int = if (x == 0) 10 else x
  pure def eff_ar(x: int): int = if (x == 0) 11 else x
  pure def distinct(rs: int, ar: int): bool = eff_rs(rs) != eff_ar(ar)

  action init: bool = all {
    s' = { present: false, valid: false, rev: 0, rs: 0, ar: 0,
           adm: false, mrev: 0, mrs: 0, mar: 0, reason: "none" },
    inp' = mk("start")
  }

  // Exclusive init: never replaces an existing settings file.
  action create: bool = all {
    s' = if (s.present) { ...s, reason: "exists" }
         else { ...s, present: true, valid: true, rev: 1, rs: 0, ar: 0, reason: "ok" },
    inp' = mk("create")
  }

  // Failure before the rename (create, write, file sync, rename) leaves the
  // disk as it was.
  action create_fault(f: int): bool = all {
    not(s.present),
    s' = { ...s, reason: "io_error" },
    inp' = { ...mk("create_fault"), f: f }
  }

  // Failure after the rename (directory sync): the file is there, durability
  // is reported as uncertain.
  action create_uncertain: bool = all {
    not(s.present),
    s' = { ...s, present: true, valid: true, rev: 1, rs: 0, ar: 0, reason: "uncertain_durability" },
    inp' = mk("create_uncertain")
  }

  pure def set_next(c: S, ex: int, key: int, vl: int, done: str): S =
    if (not(c.present)) { ...c, reason: "missing" }
    else if (not(c.valid)) { ...c, reason: "invalid" }
    else if (ex != c.rev) { ...c, reason: "stale_revision" }
    else if (not(distinct(if (key == 1) vl else c.rs, if (key == 2) vl else c.ar))) { ...c, reason: "bad_value" }
    else { ...c, rev: c.rev + 1, rs: if (key == 1) vl else c.rs, ar: if (key == 2) vl else c.ar, reason: done }

  action write_setting(ex: int, key: int, vl: int): bool = all {
    s.rev < 5,
    s' = set_next(s, ex, key, vl, "ok"),
    inp' = { ...mk("set"), ex: ex, key: key, vl: vl }
  }

  // A write failure leaves the target unchanged, whatever the target held.
  action set_fault(ex: int, key: int, vl: int, f: int): bool = all {
    s.present, s.valid, ex == s.rev, distinct(if (key == 1) vl else s.rs, if (key == 2) vl else s.ar),
    s' = { ...s, reason: "io_error" },
    inp' = { ...mk("set_fault"), ex: ex, key: key, vl: vl, f: f }
  }

  action set_uncertain(ex: int, key: int, vl: int): bool = all {
    s.rev < 5, s.present, s.valid, ex == s.rev,
    distinct(if (key == 1) vl else s.rs, if (key == 2) vl else s.ar),
    s' = set_next(s, ex, key, vl, "uncertain_durability"),
    inp' = { ...mk("set_uncertain"), ex: ex, key: key, vl: vl }
  }

  // Another writer publishes a valid file (any revision, e.g. a rollback).
  action external(rev: int, rs: int, ar: int): bool = all {
    rev >= 1, rev <= 5, distinct(rs, ar),
    s' = { ...s, present: true, valid: true, rev: rev, rs: rs, ar: ar, reason: "ok" },
    inp' = { ...mk("external"), rev: rev, rs: rs, ar: ar }
  }

  // The file is replaced by unreadable content.
  action corrupt: bool = all {
    s.present,
    s' = { ...s, valid: false, reason: "ok" },
    inp' = mk("corrupt")
  }

  pure def reload_next(c: S): S =
    if (not(c.present)) { ...c, reason: "missing" }
    else if (not(c.valid)) { ...c, reason: "invalid" }
    else if (not(c.adm) or c.rev > c.mrev or (c.rev == c.mrev and c.rs == c.mrs and c.ar == c.mar))
      { ...c, adm: true, mrev: c.rev, mrs: c.rs, mar: c.ar, reason: "ok" }
    else { ...c, reason: "rollback" }

  action reload: bool = all {
    s' = reload_next(s),
    inp' = mk("reload")
  }

  // A reopened process starts with no admitted snapshot.
  action reopen: bool = all {
    s' = { ...s, adm: false, mrev: 0, mrs: 0, mar: 0, reason: "ok" },
    inp' = mk("reopen")
  }

  // Mutant: set ignores the expected revision.
  action set_unchecked(key: int, vl: int): bool = all {
    s.present, s.valid, s.rev < 5,
    s' = { ...s, rev: s.rev + 1, rs: if (key == 1) vl else s.rs, ar: if (key == 2) vl else s.ar, reason: "ok" },
    inp' = { ...mk("set_unchecked"), key: key, vl: vl }
  }

  // Mutant: reload adopts any valid file, including an older revision.
  action reload_blind: bool = all {
    s.present, s.valid,
    s' = { ...s, adm: true, mrev: s.rev, mrs: s.rs, mar: s.ar, reason: "ok" },
    inp' = mk("reload_blind")
  }

  action step = {
    nondet f = oneOf(Set(1, 2, 3, 4))
    nondet ex = oneOf(Set(1, 2, 3, 4, 5))
    nondet key = oneOf(Set(1, 2))
    nondet vl = oneOf(Set(1, 2, 3, 10, 11))
    nondet rs = oneOf(Set(0, 1, 2, 10))
    nondet ar = oneOf(Set(0, 2, 3, 11))
    nondet rev = oneOf(Set(1, 2, 3, 4, 5))
    any {
      create, create_uncertain, create_fault(f),
      write_setting(ex, key, vl), set_fault(ex, key, vl, f), set_uncertain(ex, key, vl),
      external(rev, rs, ar), corrupt, reload, reopen
    }
  }

  def disk_ok = s.valid implies (s.present and s.rev >= 1 and s.rev <= 5 and distinct(s.rs, s.ar))
  def mem_ok = s.adm implies (s.mrev >= 1 and distinct(s.mrs, s.mar))
  def safe = and { disk_ok, mem_ok, s.adm or s.mrev == 0 }

  run create_run = init.then(create).then(create).then(reload).then(reopen)
    .expect(s.present and s.rev == 1 and not(s.adm) and s.reason == "ok" and safe)
  run stale_run = init.then(create).then(write_setting(1, 1, 1)).then(write_setting(1, 2, 2)).then(write_setting(2, 1, 11)).then(write_setting(2, 2, 2))
    .expect(s.rev == 3 and s.reason == "ok" and safe)
  run corrupt_run = init.then(create).then(reload).then(write_setting(1, 1, 1)).then(corrupt).then(reload)
    .then(write_setting(2, 2, 2)).then(external(1, 1, 0)).then(reload).then(external(5, 1, 2)).then(reload).then(reopen)
    .then(reload)
    .expect(s.adm and s.mrev == 5 and s.reason == "ok" and safe)
  run rollback_run = init.then(create).then(write_setting(1, 1, 1)).then(reload).then(external(1, 0, 0)).then(reload)
    .expect(s.mrev == 2 and s.reason == "rollback" and safe)
  run fault_run = init.then(create_fault(1)).then(create_fault(2)).then(create_fault(3)).then(create_fault(4))
    .then(reload).then(create_uncertain).then(set_fault(1, 1, 1, 2)).then(set_uncertain(1, 1, 1)).then(reload)
    .expect(s.rev == 2 and s.mrev == 2 and s.reason == "ok" and safe)
  run missing_run = init.then(write_setting(1, 1, 1)).then(reload).expect(not(s.present) and s.reason == "missing" and safe)

  // Counterexamples: each mutant breaks the named property here and is
  // rejected by the production replay when the trace is mutated.
  run unchecked_counterexample_run = init.then(create).then(write_setting(1, 1, 1)).then(set_unchecked(2, 2))
    .expect(s.rev == 3)
  run blind_reload_counterexample_run = init.then(create).then(write_setting(1, 1, 1)).then(reload)
    .then(external(1, 0, 0)).then(reload_blind).expect(s.mrev == 1)
}
