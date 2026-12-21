// Independent model of one durable local Git finalization. It never reads
// the implementation. odin/gitfinalize/replay drives the production pure
// decisions (select, observe, publish_allowed, adopt) from init with each
// trace input and compares phase, tip, epoch, claim, decision, reason and the
// publication count.
//
// Phases of the durable record: Absent, Pending, Conflict, Done. The branch
// tip is P (unchanged), C (the successor) or Other (moved by someone else).
// A branch update happens only in `commit` and at most once.
module model {
  type St = {
    phase: str, tip: str, epoch: int, claim: str, prepared: bool, selected: bool,
    revoked: bool, cancelled: bool, pubs: int, decision: str, reason: str
  }
  type Inp = {
    present: bool, phase: str, tip: str, claim: str, gen: bool, base: bool, ws: bool,
    direct: bool, exact: bool, revoked: bool, cancelled: bool, forged: bool, epoch: int
  }

  var op: str
  var inp: Inp
  var s: St

  pure val noInp: Inp = {
    present: false, phase: "Absent", tip: "P", claim: "none", gen: true, base: true, ws: true,
    direct: true, exact: true, revoked: false, cancelled: false, forged: false, epoch: 0
  }
  pure val start: St = {
    phase: "Absent", tip: "P", epoch: 0, claim: "none", prepared: false, selected: false,
    revoked: false, cancelled: false, pubs: 0, decision: "none", reason: "None"
  }

  // The recovery table, written independently of the production switch.
  pure def decide(present: bool, phase: str, tip: str): { a: str, r: str } =
    if (tip == "Unknown") { a: "Report_Unknown", r: "Unknown" }
    else if (not(present))
      (if (tip == "P") { a: "Start_Intent", r: "None" } else { a: "Deny", r: "No_Intent" })
    else if (phase == "Pending")
      (if (tip == "P") { a: "Send_Cas", r: "Unchanged" }
       else if (tip == "C") { a: "Settle_Done", r: "None" }
       else { a: "Record_Conflict", r: "Divergent" })
    else if (phase == "Done")
      (if (tip == "C") { a: "Return_Done", r: "Done" } else { a: "Report_Divergence", r: "Drift" })
    else { a: "Report_Divergence", r: "Conflict" }

  // The last-boundary guard order is part of the contract.
  pure def guard(i: Inp): str =
    if (i.claim != "live") "Stale_Owner"
    else if (not(i.gen) or not(i.base)) "Identity"
    else if (not(i.ws) or not(i.direct)) "Workspace"
    else if (not(i.exact)) "Claim"
    else if (i.revoked) "Revoked"
    else if (i.cancelled) "Cancelled"
    else "None"

  pure def selectReason(i: Inp): str =
    if (not(i.gen)) "Identity"
    else if (not(i.ws)) "Workspace"
    else if (i.forged) "Lineage"
    else "None"

  action record(name: str, i: Inp, after: St): bool = all {
    op' = name, inp' = i, s' = after
  }

  // Current durable facts as the inputs of a decision.
  pure def seen(x: St): Inp = {
    ...noInp, present: x.phase != "Absent", phase: x.phase, tip: x.tip, claim: x.claim,
    revoked: x.revoked, cancelled: x.cancelled, epoch: x.epoch
  }

  action init = record("init", noInp, start)

  action pick(g: bool, w: bool, f: bool): bool = all {
    not(s.selected), s.phase == "Absent",
    record("select", { ...noInp, gen: g, ws: w, forged: f },
      { ...s, selected: selectReason({ ...noInp, gen: g, ws: w, forged: f }) == "None",
        decision: "Select", reason: selectReason({ ...noInp, gen: g, ws: w, forged: f }) })
  }

  action stage: bool = all {
    s.selected, s.phase == "Absent", s.tip == "P",
    record("stage", seen(s),
      { ...s, phase: "Pending", epoch: 1, claim: "live", decision: "Start_Intent", reason: "None" })
  }

  action prepare: bool = all {
    s.phase == "Pending", s.tip == "P", s.claim == "live", not(s.prepared),
    record("prepare", seen(s), { ...s, prepared: true, decision: "Send_Cas", reason: "Unchanged" })
  }

  // A foreign move is impossible while the prepared transaction holds the ref lock.
  action move: bool = all {
    not(s.prepared), s.tip != "Other",
    record("move", seen(s), { ...s, tip: "Other" })
  }

  action revoke: bool = record("revoke", seen(s), { ...s, revoked: true })
  action cancel: bool = record("cancel", seen(s), { ...s, cancelled: true })

  // Process exit. An open transaction aborts with the closed pipe.
  action crash: bool = all {
    s.claim == "live",
    record("crash", seen(s), { ...s, claim: "stale", prepared: false })
  }

  // Ownership lost while the prepared transaction is still held.
  action loseOwner: bool = all {
    s.claim == "live",
    record("lose_owner", seen(s), { ...s, claim: "stale" })
  }

  action adopt: bool = all {
    s.phase == "Pending", s.claim == "stale", s.epoch < 4,
    record("adopt", seen(s), { ...s, epoch: s.epoch + 1, claim: "live", decision: "Adopt", reason: "None" })
  }

  action observe: bool = record("observe", seen(s),
    { ...s, decision: decide(s.phase != "Absent", s.phase, s.tip).a, reason: decide(s.phase != "Absent", s.phase, s.tip).r })

  // A successor already exists with no intent. It proves no operation.
  action preexisting: bool = all {
    s.phase == "Absent", s.tip == "P",
    record("move_c", seen(s), { ...s, tip: "C" })
  }

  // The tip cannot be read.
  action unreadable: bool = record("observe", { ...seen(s), tip: "Unknown" },
    { ...s, decision: decide(s.phase != "Absent", s.phase, "Unknown").a, reason: decide(s.phase != "Absent", s.phase, "Unknown").r })

  action conflict: bool = all {
    s.phase == "Pending", s.tip == "Other", s.claim == "live",
    record("conflict", seen(s), { ...s, phase: "Conflict", decision: "Record_Conflict", reason: "Divergent" })
  }

  // The last boundary. Every guard value is an independent observation.
  action commit(i: Inp): bool = all {
    s.prepared, s.tip == "P",
    guard({ ...i, claim: s.claim, revoked: s.revoked, cancelled: s.cancelled }) == "None",
    record("commit", { ...i, claim: s.claim, revoked: s.revoked, cancelled: s.cancelled, phase: s.phase, tip: s.tip, present: true },
      { ...s, tip: "C", prepared: false, pubs: s.pubs + 1, decision: "Send_Cas", reason: "None" })
  }

  action deny(i: Inp): bool = all {
    s.prepared,
    guard({ ...i, claim: s.claim, revoked: s.revoked, cancelled: s.cancelled }) != "None",
    record("deny", { ...i, claim: s.claim, revoked: s.revoked, cancelled: s.cancelled, phase: s.phase, tip: s.tip, present: true },
      { ...s, prepared: false, decision: "Deny",
        reason: guard({ ...i, claim: s.claim, revoked: s.revoked, cancelled: s.cancelled }) })
  }

  action settle: bool = all {
    s.phase == "Pending", s.tip == "C", s.claim == "live", not(s.revoked), not(s.cancelled),
    record("settle", seen(s), { ...s, phase: "Done", decision: "Settle_Done", reason: "None" })
  }

  action replay: bool = all {
    s.phase == "Done", s.tip == "C",
    record("replay", seen(s), { ...s, decision: "Return_Done", reason: "Done" })
  }

  pure def mk(g: bool, b: bool, w: bool, d: bool, e: bool): Inp =
    { ...noInp, gen: g, base: b, ws: w, direct: d, exact: e }

  action step = {
    nondet g = oneOf(Set(true, false))
    nondet b = oneOf(Set(true, false))
    nondet w = oneOf(Set(true, false))
    nondet d = oneOf(Set(true, false))
    nondet e = oneOf(Set(true, false))
    nondet f = oneOf(Set(true, false))
    any {
      pick(g, w, f), stage, prepare, move, preexisting, revoke, cancel, crash, loseOwner, adopt,
      observe, unreadable, conflict, commit(mk(g, b, w, d, e)), deny(mk(g, b, w, d, e)), settle, replay
    }
  }

  def safe = and {
    s.pubs <= 1,
    s.phase != "Done" or s.pubs == 1,
    s.tip != "C" or s.pubs == 1 or s.phase == "Absent",
    s.pubs == 0 or s.phase != "Absent",
    not(s.prepared) or s.phase == "Pending",
    (s.phase == "Absent") == (s.epoch == 0),
    s.epoch <= 4,
    s.phase != "Done" or s.tip != "P"
  }

  // Reachability probes. Each must be violated by a real trace.
  def neverDone = s.phase != "Done"
  def neverConflict = s.phase != "Conflict"
  def neverDenied = s.decision != "Deny" or s.reason == "No_Intent"

  // Directed drives for the reachability probes.
  action driveDone = any { pick(true, true, false), stage, prepare, commit(noInp), settle }
  action driveConflict = any { pick(true, true, false), stage, move, conflict }
  action driveDenied = any { pick(true, true, false), stage, prepare, revoke, deny(noInp) }

  pure val ok: Inp = noInp

  run happy_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(commit(ok))
    .then(settle).then(replay)
    .expect(s.phase == "Done" and s.tip == "C" and s.pubs == 1 and s.decision == "Return_Done" and safe)
  run crash_before_cas_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(crash)
    .then(observe).then(adopt).then(prepare).then(commit(ok)).then(settle)
    .expect(s.phase == "Done" and s.epoch == 2 and s.pubs == 1 and safe)
  run crash_after_cas_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(commit(ok)).then(crash)
    .then(observe).then(adopt).then(settle)
    .expect(s.phase == "Done" and s.epoch == 2 and s.pubs == 1 and s.decision == "Settle_Done" and safe)
  run pending_at_c_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(commit(ok)).then(crash)
    .then(observe)
    .expect(s.decision == "Settle_Done" and s.reason == "None" and s.tip == "C" and s.pubs == 1 and safe)
  run missing_evidence_run = init.then(unreadable)
    .expect(s.decision == "Report_Unknown" and s.reason == "Unknown" and s.pubs == 0 and safe)
  run no_intent_moved_run = init.then(move).then(observe)
    .expect(s.decision == "Deny" and s.reason == "No_Intent" and s.pubs == 0 and safe)
  run no_intent_at_c_run = init.then(preexisting).then(observe)
    .expect(s.decision == "Deny" and s.reason == "No_Intent" and s.tip == "C" and s.pubs == 0 and safe)
  run forged_lineage_run = init.then(pick(true, true, true))
    .expect(s.reason == "Lineage" and not(s.selected) and s.pubs == 0 and safe)
  run wrong_generation_run = init.then(pick(false, true, false))
    .expect(s.reason == "Identity" and not(s.selected) and safe)
  run wrong_workspace_run = init.then(pick(true, false, false))
    .expect(s.reason == "Workspace" and not(s.selected) and safe)
  run stale_owner_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(loseOwner)
    .then(deny(ok))
    .expect(s.reason == "Stale_Owner" and s.tip == "P" and s.pubs == 0 and not(s.prepared) and safe)
  run revoked_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(revoke).then(deny(ok))
    .expect(s.reason == "Revoked" and s.tip == "P" and s.pubs == 0 and safe)
  run cancelled_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(cancel).then(deny(ok))
    .expect(s.reason == "Cancelled" and s.tip == "P" and s.pubs == 0 and safe)
  run workspace_substitution_run = init.then(pick(true, true, false)).then(stage).then(prepare)
    .then(deny({ ...ok, ws: false }))
    .expect(s.reason == "Workspace" and s.tip == "P" and s.pubs == 0 and safe)
  run claim_mismatch_run = init.then(pick(true, true, false)).then(stage).then(prepare)
    .then(deny({ ...ok, exact: false }))
    .expect(s.reason == "Claim" and s.tip == "P" and s.pubs == 0 and safe)
  run generation_drift_run = init.then(pick(true, true, false)).then(stage).then(prepare)
    .then(deny({ ...ok, gen: false }))
    .expect(s.reason == "Identity" and s.tip == "P" and s.pubs == 0 and safe)
  run divergent_run = init.then(pick(true, true, false)).then(stage).then(crash).then(move).then(observe)
    .expect(s.decision == "Record_Conflict" and s.reason == "Divergent" and s.pubs == 0 and safe)
  run conflict_recorded_run = init.then(pick(true, true, false)).then(stage).then(move).then(conflict).then(observe)
    .expect(s.phase == "Conflict" and s.decision == "Report_Divergence" and s.reason == "Conflict" and s.pubs == 0 and safe)
  run pending_unchanged_run = init.then(pick(true, true, false)).then(stage).then(crash).then(observe)
    .expect(s.decision == "Send_Cas" and s.reason == "Unchanged" and s.tip == "P" and s.pubs == 0 and safe)
  run drift_after_done_run = init.then(pick(true, true, false)).then(stage).then(prepare).then(commit(ok))
    .then(settle).then(move).then(observe)
    .expect(s.phase == "Done" and s.decision == "Report_Divergence" and s.reason == "Drift" and s.pubs == 1 and safe)
}
