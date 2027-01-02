// Quint model of the workflow draft store (docs/migration/noko-workflow-draft.md,
// sections 4, 5 and 7). Two slots and one agent turn: late answers, discards,
// slot reuse and stale revisions interleave. tests/workflow_draft/replay
// performs every step of each witness on the public webeditor procedures from
// `op`, `inSlot`, `inRev` and `inGood` alone and compares `out` and the slots.
// `safe` is written from section 4.
module workflow_drafts {
  type Slot = { state: str, live: bool, rev: int, good: bool, serial: int }

  var slots: List[Slot]
  var op: str
  var inSlot: int
  var inRev: int      // the revision an edit or save expects, 0 for none
  var inGood: bool
  var out: str
  var nextRev: int    // a fresh number for each kept document
  var serial: int     // age of the newest draft
  // Ghost history for the invariant.
  var savedGood: bool
  var lateChange: bool

  pure val TURNS = 1
  pure val empty: Slot = { state: "none", live: false, rev: 0, good: false, serial: 0 }

  def liveCount: int = slots.indices().filter(i => slots[i].live).size()
  def kept(s: Slot): bool = or { s.state == "ready", s.state == "rejected" }
  def reusable(s: Slot): bool =
    and { not(s.live), Set("none", "failed", "discarded", "saved").contains(s.state) }

  // The oldest reusable slot, the lower index on a tie, or -1.
  def chosen: int = range(0, length(slots)).foldl(-1, (best, i) =>
    if (not(reusable(slots[i]))) best
    else if (best < 0) i
    else if (slots[i].serial < slots[best].serial) i
    else best)

  action record(name: str, i: int, r: int, g: bool, result: str, list: List[Slot],
                fresh: int, age: int, saved: bool, late: bool): bool = all {
    op' = name,
    inSlot' = i,
    inRev' = r,
    inGood' = g,
    out' = result,
    slots' = list,
    nextRev' = fresh,
    serial' = age,
    savedGood' = saved,
    lateChange' = late,
  }

  action init: bool = all {
    slots' = [empty, empty],
    op' = "init", inSlot' = -1, inRev' = 0, inGood' = false, out' = "ok",
    nextRev' = 1, serial' = 0, savedGood' = true, lateChange' = false,
  }

  action begin: bool = {
    val i = chosen
    if (i < 0 or liveCount >= TURNS)
      record("begin", -1, 0, false, "unavailable", slots, nextRev, serial, savedGood, lateChange)
    else
      record("begin", i, 0, false, "ok",
             slots.replaceAt(i, { state: "running", live: true, rev: 0, good: false, serial: serial + 1 }),
             nextRev, serial + 1, savedGood, lateChange)
  }

  action answer(i: int, g: bool): bool = {
    val s = slots[i]
    val accepted = s.state == "running"
    val after =
      if (accepted) { state: if (g) "ready" else "rejected", live: false, rev: nextRev, good: g, serial: s.serial }
      else s.with("live", false)
    all {
      s.live,
      record("answer", i, 0, g, if (accepted) "taken" else "ignored", slots.replaceAt(i, after),
             if (accepted) nextRev + 1 else nextRev, serial, savedGood,
             lateChange or (s.state == "discarded" and (after.state != s.state or after.rev != s.rev))),
    }
  }

  action turnFail(i: int): bool = {
    val s = slots[i]
    val taken = s.state == "running"
    val after = if (taken) s.with("state", "failed").with("live", false) else s.with("live", false)
    all {
      s.live,
      record("fail", i, 0, false, if (taken) "taken" else "ignored", slots.replaceAt(i, after),
             nextRev, serial, savedGood,
             lateChange or (s.state == "discarded" and (after.state != s.state or after.rev != s.rev))),
    }
  }

  action edit(i: int, r: int, g: bool): bool = {
    val s = slots[i]
    val ok = kept(s) and r == s.rev
    val after = s.with("state", if (g) "ready" else "rejected").with("rev", nextRev).with("good", g)
    all {
      s.state != "none",
      record("edit", i, r, g, if (ok) "ok" else "conflict",
             if (ok) slots.replaceAt(i, after) else slots,
             if (ok) nextRev + 1 else nextRev, serial, savedGood, lateChange),
    }
  }

  action save(i: int, r: int): bool = {
    val s = slots[i]
    val result =
      if (not(kept(s)) or r != s.rev) "conflict"
      else if (s.state != "ready") "unsupported"
      else "ok"
    all {
      s.state != "none",
      record("save", i, r, false, result,
             if (result == "ok") slots.replaceAt(i, s.with("state", "saved")) else slots,
             nextRev, serial, savedGood and (result != "ok" or s.good), lateChange),
    }
  }

  action discard(i: int): bool = {
    val s = slots[i]
    val result = if (s.state == "saved") "conflict" else if (s.live) "cancel" else "ok"
    val after =
      if (s.state == "saved") s
      else s.with("state", "discarded").with("rev", 0).with("good", false)
    all {
      s.state != "none",
      record("discard", i, 0, false, result, slots.replaceAt(i, after), nextRev, serial, savedGood, lateChange),
    }
  }

  action step: bool = {
    nondet i = 0.to(1).oneOf()
    nondet g = Set(true, false).oneOf()
    nondet back = 0.to(2).oneOf()
    any {
      begin,
      answer(i, g),
      turnFail(i),
      edit(i, slots[i].rev - back, g),
      save(i, slots[i].rev - back),
      discard(i),
    }
  }

  val safe: bool = and {
    liveCount <= 1,
    slots.indices().forall(i => and {
      slots[i].live implies (slots[i].state == "running" or slots[i].state == "discarded"),
      kept(slots[i]) implies slots[i].rev > 0,
      (slots[i].state == "running" or slots[i].state == "failed" or slots[i].state == "discarded")
        implies slots[i].rev == 0,
    }),
    savedGood,
    not(lateChange),
  }

  run ready_run = init.then(begin).then(answer(0, true)).then(save(0, 1))

  run repair_run = init.then(begin).then(answer(0, false)).then(edit(0, 1, true)).then(save(0, 2))

  run stale_run = init.then(begin).then(answer(0, true)).then(edit(0, 1, true)).then(save(0, 1))

  run late_run = init.then(begin).then(discard(0)).then(begin).then(answer(0, true)).then(begin)

  run failed_run = init.then(begin).then(answer(0, true)).then(begin).then(turnFail(1)).then(begin)

  run full_run = init.then(begin).then(answer(0, true)).then(begin).then(answer(1, true)).then(begin)

  run rejectedSave_run = init.then(begin).then(answer(0, false)).then(save(0, 1))

  run savedReuse_run = init.then(begin).then(answer(0, true)).then(save(0, 1))
    .then(begin).then(answer(1, true)).then(begin)
}
