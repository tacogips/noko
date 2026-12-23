// Independent model of finalizing one derived child. It never reads the
// implementation. tests/derived_finalize/replay drives the production pure
// decisions from init with each trace input and compares child, eligibility,
// claim, phase, tip, epoch, decision, reason and the publication count.
module model {
  type St = {
    child: int, phase: str, tip: str, epoch: int, claim: str, prepared: bool,
    eligible: bool, pubs: int, decision: str, reason: str
  }
  // Each flag says whether one independent observation still matches.
  type Ev = {
    ident: bool, policy: bool, lineage: bool, repo: bool, grant: bool,
    parentGrant: bool, supported: bool
  }
  type Inp = { ev: Ev, present: bool, phase: str, tip: str, claim: str, epoch: int }

  var op: str
  var inp: Inp
  var s: St

  pure val good: Ev = {
    ident: true, policy: true, lineage: true, repo: true, grant: true,
    parentGrant: true, supported: true
  }
  pure val start: St = {
    child: 8, phase: "Absent", tip: "P", epoch: 0, claim: "none", prepared: false,
    eligible: false, pubs: 0, decision: "none", reason: "None"
  }

  pure def eligibility(e: Ev): str =
    if (not(e.ident) or not(e.policy)) "Identity"
    else if (not(e.lineage)) "Lineage"
    else if (not(e.repo) or not(e.grant)) "Grant"
    else if (not(e.supported)) "Unsupported_Policy"
    else "None"

  // Live authority is judged before the repeated evidence check.
  pure def boundary(claim: str, e: Ev): str =
    if (claim != "live") "Stale_Owner" else eligibility(e)

  pure def decide(present: bool, phase: str, tip: str): { a: str, r: str } =
    if (not(present))
      (if (tip == "P") { a: "Start_Intent", r: "None" } else { a: "Deny", r: "No_Intent" })
    else if (phase == "Pending")
      (if (tip == "P") { a: "Send_Cas", r: "Unchanged" }
       else if (tip == "C") { a: "Settle_Done", r: "None" }
       else { a: "Record_Conflict", r: "Divergent" })
    else if (phase == "Done")
      (if (tip == "C") { a: "Return_Done", r: "Done" } else { a: "Report_Divergence", r: "Drift" })
    else { a: "Report_Divergence", r: "Conflict" }

  pure def seen(x: St, e: Ev): Inp =
    { ev: e, present: x.phase != "Absent", phase: x.phase, tip: x.tip, claim: x.claim, epoch: x.epoch }

  action record(name: str, i: Inp, after: St): bool = all { op' = name, inp' = i, s' = after }

  action init = record("init", seen(start, good), start)

  action admit(e: Ev): bool = all {
    s.phase == "Absent", not(s.eligible),
    record("admit", seen(s, e),
      { ...s, eligible: eligibility(e) == "None", decision: "Select", reason: eligibility(e) })
  }

  action stage: bool = all {
    s.eligible, s.phase == "Absent", s.tip == "P",
    record("stage", seen(s, good),
      { ...s, phase: "Pending", epoch: 1, claim: "live", decision: "Start_Intent", reason: "None" })
  }

  action prepare: bool = all {
    s.phase == "Pending", s.tip == "P", s.claim == "live", not(s.prepared),
    record("prepare", seen(s, good), { ...s, prepared: true, decision: "Send_Cas", reason: "Unchanged" })
  }

  action commit(e: Ev): bool = all {
    s.prepared, s.tip == "P", boundary(s.claim, e) == "None",
    record("commit", seen(s, e),
      { ...s, tip: "C", prepared: false, pubs: s.pubs + 1, decision: "Send_Cas", reason: "None" })
  }

  action deny(e: Ev): bool = all {
    s.prepared, boundary(s.claim, e) != "None",
    record("deny", seen(s, e), { ...s, prepared: false, decision: "Deny", reason: boundary(s.claim, e) })
  }

  action crash: bool = all {
    s.claim == "live",
    record("crash", seen(s, good), { ...s, claim: "stale", prepared: false })
  }

  action adopt: bool = all {
    s.phase == "Pending", s.claim == "stale", s.epoch < 4,
    record("adopt", seen(s, good), { ...s, epoch: s.epoch + 1, claim: "live", decision: "Adopt", reason: "None" })
  }

  action observe: bool = record("observe", seen(s, good),
    { ...s, decision: decide(s.phase != "Absent", s.phase, s.tip).a, reason: decide(s.phase != "Absent", s.phase, s.tip).r })

  action settle(e: Ev): bool = all {
    s.phase == "Pending", s.tip == "C", boundary(s.claim, e) == "None",
    record("settle", seen(s, e), { ...s, phase: "Done", decision: "Settle_Done", reason: "None" })
  }

  action denySettle(e: Ev): bool = all {
    s.phase == "Pending", s.tip == "C", boundary(s.claim, e) != "None",
    record("deny_settle", seen(s, e), { ...s, decision: "Deny", reason: boundary(s.claim, e) })
  }

  action duplicate: bool = all {
    s.phase == "Done", s.tip == "C",
    record("duplicate", seen(s, good), { ...s, decision: "Return_Done", reason: "Done" })
  }

  action step = {
    nondet e = oneOf(Set(
      good, { ...good, ident: false }, { ...good, policy: false }, { ...good, lineage: false },
      { ...good, repo: false }, { ...good, grant: false }, { ...good, supported: false }))
    any {
      admit(e), stage, prepare, commit(e), deny(e), crash, adopt, observe, settle(e), denySettle(e), duplicate
    }
  }

  def safe = and {
    s.pubs <= 1,
    s.phase != "Done" or s.pubs == 1,
    s.pubs == 0 or s.eligible,
    (s.phase == "Absent") == (s.epoch == 0),
    not(s.prepared) or (s.phase == "Pending" and s.tip == "P"),
    (s.tip == "C") == (s.pubs == 1)
  }

  run admit_run = init.then(admit(good))
    .expect(s.eligible and s.reason == "None" and safe)
  run happy_run = init.then(admit(good)).then(stage).then(prepare).then(commit(good)).then(settle(good))
    .expect(s.phase == "Done" and s.pubs == 1 and safe)
  run duplicate_done_run = init.then(admit(good)).then(stage).then(prepare).then(commit(good)).then(settle(good))
    .then(duplicate).then(observe)
    .expect(s.decision == "Return_Done" and s.pubs == 1 and safe)
  run parent_authority_run = init.then(admit({ ...good, grant: false }))
    .expect(s.reason == "Grant" and not(s.eligible) and safe)
  run changed_lineage_run = init.then(admit({ ...good, lineage: false }))
    .expect(s.reason == "Lineage" and not(s.eligible) and safe)
  run changed_policy_run = init.then(admit({ ...good, policy: false }))
    .expect(s.reason == "Identity" and not(s.eligible) and safe)
  run unsupported_policy_run = init.then(admit({ ...good, supported: false }))
    .expect(s.reason == "Unsupported_Policy" and not(s.eligible) and safe)
  run source_substitution_run = init.then(admit(good)).then(stage).then(prepare)
    .then(deny({ ...good, lineage: false }))
    .expect(s.reason == "Lineage" and s.tip == "P" and s.pubs == 0 and safe)
  run approval_loss_run = init.then(admit(good)).then(stage).then(prepare)
    .then(deny({ ...good, grant: false }))
    .expect(s.reason == "Grant" and s.tip == "P" and s.pubs == 0 and safe)
  run crash_before_commit_run = init.then(admit(good)).then(stage).then(prepare).then(crash)
    .then(observe).then(adopt).then(prepare).then(commit(good)).then(settle(good))
    .expect(s.epoch == 2 and s.pubs == 1 and s.phase == "Done" and safe)
  run crash_after_commit_run = init.then(admit(good)).then(stage).then(prepare).then(commit(good)).then(crash)
    .then(observe)
    .expect(s.decision == "Settle_Done" and s.pubs == 1 and safe)
  run reconcile_run = init.then(admit(good)).then(stage).then(prepare).then(commit(good)).then(crash)
    .then(adopt).then(settle(good))
    .expect(s.phase == "Done" and s.epoch == 2 and s.pubs == 1 and safe)
  run settle_substitution_run = init.then(admit(good)).then(stage).then(prepare).then(commit(good))
    .then(denySettle({ ...good, lineage: false }))
    .expect(s.reason == "Lineage" and s.phase == "Pending" and s.pubs == 1 and safe)
}
