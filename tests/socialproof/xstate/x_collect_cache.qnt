// Invariant: only accepted pages contribute author deltas. A failed read
// still contributes actual usage to an authorized usage cache. Neither
// cache can publish with a stale owner / scope / generation, and a failed
// persistence attempt never licenses another provider call.
module x_collect_cache {
  type Input = { op: str, fixture: str, author: bool, usage: bool }
  type State = {
    phase: str, status: str, author: bool, usage: bool, reads: int, accepted: int,
    ownerReads: int, authorWrites: int, usageWrites: int, storeOpens: int, locked: bool,
    plannedGeneration: int, generation: int, identityMatches: bool, finalReads: int
  }
  pure val initialInput: Input = { op: "init", fixture: "", author: false, usage: false }
  pure val initial: State = {
    phase: "idle", status: "none", author: false, usage: false, reads: 0,
    accepted: 0, ownerReads: 0, authorWrites: 0, usageWrites: 0, storeOpens: 0,
    locked: false, plannedGeneration: 1, generation: 1, identityMatches: true, finalReads: 0
  }
  var input: Input
  var s: State

  action init = all { input' = initialInput, s' = initial }

  pure def finish(x: State, status: str): State =
    { ...x, phase: "done", status: status, locked: false, finalReads: x.reads }

  pure def advance(x: State, i: Input): State =
    if (x.phase == "done") x
    else if (i.op == "collect" and x.phase == "idle") {
      if (Set("denied", "no_preview", "no_approval", "read_only_right").contains(i.fixture))
        finish(x, "denied")
      else if (i.fixture == "empty") finish(x, "empty")
      else { ...x, phase: "reads", ownerReads: 1, author: i.author, usage: i.usage,
        plannedGeneration: x.generation }
    } else if (i.op == "response" and x.phase == "reads" and x.reads < 2)
      { ...x, reads: x.reads + 1, accepted: x.accepted + (if (i.fixture == "accepted") 1 else 0) }
    else if (i.op == "end_reads" and x.phase == "reads") {
      if ((x.author and x.accepted > 0) or (x.usage and x.ownerReads + x.reads > 0))
        { ...x, phase: "ready" }
      else finish(x, "no_delta")
    } else if (i.op == "change_identity")
      { ...x, identityMatches: false }
    else if (i.op == "change_generation")
      { ...x, generation: 2 }
    else if (i.op == "lock" and x.phase == "ready") {
      val attempted = { ...x, storeOpens: x.storeOpens + 1 }
      if (i.fixture == "unavailable") finish(attempted, "failed")
      else { ...attempted, phase: "locked", locked: true }
    } else if (i.op == "commit" and x.phase == "locked") {
      if (not(x.identityMatches) or x.generation != x.plannedGeneration)
        finish(x, "stale")
      else if (i.fixture == "valid")
        finish({ ...x, authorWrites: if (x.author) x.accepted else 0,
          usageWrites: if (x.usage) x.ownerReads + x.reads else 0 }, "persisted")
      else if (i.fixture == "author_store_failed" and x.author and x.accepted > 0 and x.usage)
        finish({ ...x, usageWrites: x.ownerReads + x.reads }, "partial")
      else finish(x, if (i.fixture == "sync_failure") "uncertain" else "failed")
    } else if (i.op == "cancel" and x.phase != "idle") finish(x, "cancelled")
    else x

  action apply(i: Input): bool = all { input' = i, s' = advance(s, i) }
  action collect(detail: str, author: bool, usage: bool): bool =
    apply({ op: "collect", fixture: detail, author: author, usage: usage })
  action act(kind: str, detail: str): bool =
    apply({ ...initialInput, op: kind, fixture: detail })
  action step = any {
    collect("approved", true, true), collect("approved", true, false),
    collect("approved", false, true), collect("read", false, false), collect("empty", true, true),
    collect("denied", true, true), collect("no_preview", true, false), collect("no_approval", false, true),
    collect("read_only_right", false, true), act("response", "accepted"), act("response", "failed"),
    act("end_reads", ""), act("lock", "valid"), act("lock", "unavailable"), act("commit", "valid"),
    act("commit", "sync_failure"), act("commit", "over_budget"), act("commit", "author_store_failed"), act("change_identity", ""),
    act("change_generation", ""), act("cancel", "")
  }

  val safe = all {
    s.accepted <= s.reads, s.reads <= 2, s.ownerReads <= 1,
    s.authorWrites <= s.accepted, s.usageWrites <= s.ownerReads + s.reads,
    s.locked == (s.phase == "locked"), s.storeOpens <= 1,
    s.phase == "done" implies s.finalReads == s.reads,
    Set("persisted", "partial").contains(s.status) implies (s.identityMatches and s.plannedGeneration == s.generation),
    not(s.author) implies s.authorWrites == 0,
    not(s.usage) implies s.usageWrites == 0,
    not(Set("persisted", "partial").contains(s.status)) implies (s.authorWrites == 0 and s.usageWrites == 0)
  }

  run usage_failed_page_run = init.then(collect("approved", true, true)).then(act("response", "failed"))
    .then(act("end_reads", "")).then(act("lock", "valid")).then(act("commit", "valid"))
    .expect(safe and s.status == "persisted" and s.authorWrites == 0 and s.usageWrites == 2)
  run combined_cache_run = init.then(collect("approved", true, true))
    .then(act("response", "accepted")).then(act("response", "failed"))
    .then(act("end_reads", "")).then(act("lock", "valid")).then(act("commit", "valid"))
    .expect(safe and s.authorWrites == 1 and s.usageWrites == 3)
  run independent_store_failure_run = init.then(collect("approved", true, true))
    .then(act("response", "accepted")).then(act("end_reads", ""))
    .then(act("lock", "valid")).then(act("commit", "author_store_failed"))
    .expect(safe and s.status == "partial" and s.authorWrites == 0 and s.usageWrites == 2)
  run empty_no_cache_run = init.then(collect("empty", true, true)).then(act("lock", "valid"))
    .expect(safe and s.status == "empty" and s.storeOpens == 0 and s.ownerReads == 0)
  run missing_approval_run = init.then(collect("no_approval", false, true))
    .then(act("response", "accepted")).expect(safe and s.status == "denied" and s.ownerReads == 0)
  run missing_write_right_run = init.then(collect("read_only_right", false, true))
    .then(act("response", "failed")).expect(safe and s.status == "denied" and s.ownerReads == 0)
  run stale_scope_run = init.then(collect("approved", true, true)).then(act("response", "accepted"))
    .then(act("end_reads", "")).then(act("lock", "valid")).then(act("change_identity", ""))
    .then(act("commit", "valid")).expect(safe and s.status == "stale" and s.reads == 1)
  run stale_generation_run = init.then(collect("approved", false, true)).then(act("response", "failed"))
    .then(act("end_reads", "")).then(act("change_generation", "")).then(act("lock", "valid"))
    .then(act("commit", "valid")).expect(safe and s.status == "stale" and s.reads == 1)
  run over_budget_run = init.then(collect("approved", true, false)).then(act("response", "accepted"))
    .then(act("end_reads", "")).then(act("lock", "valid")).then(act("commit", "over_budget"))
    .expect(safe and s.status == "failed" and s.storeOpens == 1)
  run sync_failed_run = init.then(collect("approved", true, true)).then(act("response", "accepted"))
    .then(act("end_reads", "")).then(act("lock", "valid")).then(act("commit", "sync_failure"))
    .then(act("response", "accepted")).then(act("commit", "valid"))
    .expect(safe and s.status == "uncertain" and s.reads == 1 and s.storeOpens == 1)
  run cancelled_cache_run = init.then(collect("approved", true, true)).then(act("response", "accepted"))
    .then(act("end_reads", "")).then(act("lock", "valid")).then(act("cancel", ""))
    .then(act("commit", "valid")).expect(safe and s.status == "cancelled")
}
