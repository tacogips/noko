module model {
  // One catalog workflow under `workflow register` and `workflow self-improve`.
  // `w` is the workflow, `req` the request just applied, `reply` its outcome and
  // `before` the workflow it started from. PROPOSED is the digest the session
  // evidence produces and BASE the revision that evidence was built on. The
  // foreign, delete and intervene requests are other actors.
  type W = {
    present: bool, live: bool, owned: bool, claimed: bool, active: bool,
    revision: int, digest: int, settled: bool
  }
  type Req = {
    op: str, overwrite: bool, content: int, dry: bool, session: bool,
    changeSet: bool, proposal: bool, expected: int, reason: bool
  }
  type Reply = { outcome: str, mutated: bool }
  type Result = { after: W, reply: Reply }

  var w: W
  var req: Req
  var reply: Reply
  var before: W

  pure val PROPOSED: int = 7
  pure val BASE: int = 1
  pure val EMPTY: W = {
    present: false, live: false, owned: false, claimed: false, active: false,
    revision: 0, digest: 0, settled: false
  }
  pure val BLANK: Req = {
    op: "init", overwrite: false, content: 0, dry: false, session: false,
    changeSet: false, proposal: false, expected: 0, reason: false
  }

  pure def registerOutcome(c: W, overwrite: bool): str =
    if (not(c.present)) "create"
    else if (not(c.live)) "deleted_refused"
    else if (not(c.owned) or c.claimed) "ownership_conflict"
    else if (not(overwrite)) "duplicate_refused"
    else "overwrite"

  pure def registerResult(c: W, q: Req): Result = {
    pure val outcome = registerOutcome(c, q.overwrite)
    if (outcome == "create")
      { after: { ...c, present: true, live: true, owned: true, active: true,
                 revision: c.revision + 1, digest: q.content },
        reply: { outcome: outcome, mutated: true } }
    else if (outcome == "overwrite")
      { after: { ...c, revision: c.revision + 1, digest: q.content },
        reply: { outcome: outcome, mutated: true } }
    else { after: c, reply: { outcome: outcome, mutated: false } }
  }

  pure def improveOutcome(c: W, q: Req): str =
    if (not(q.session)) "session_evidence_missing"
    else if (not(c.present and c.live and c.owned and c.active)) "workflow_unavailable"
    else if (not(q.proposal)) "proposal_mismatch"
    else if (q.dry and c.revision == BASE) "propose"
    else if (q.dry) "definition_conflict"
    else if (q.expected == 0 or not(q.reason)) "missing_apply_arguments"
    else if (not(q.changeSet)) "change_set_mismatch"
    else if (c.settled and q.expected == PROPOSED) "replayed_applied"
    else if (c.revision != BASE) "definition_conflict"
    else if (q.expected != PROPOSED) "digest_mismatch"
    else "apply_commit"

  pure def improveResult(c: W, q: Req): Result = {
    pure val outcome = improveOutcome(c, q)
    if (outcome == "apply_commit")
      { after: { ...c, revision: c.revision + 1, digest: q.expected, settled: true },
        reply: { outcome: outcome, mutated: true } }
    else { after: c, reply: { outcome: outcome, mutated: false } }
  }

  pure def otherActor(c: W, q: Req): W =
    if (q.op == "foreign") { ...c, owned: false }
    else if (q.op == "delete") { ...c, live: false }
    else { ...c, revision: c.revision + 1, digest: 9 }

  pure def resultOf(c: W, q: Req): Result =
    if (q.op == "register") registerResult(c, q)
    else if (q.op == "improve") improveResult(c, q)
    else { after: otherActor(c, q), reply: { outcome: "environment", mutated: false } }

  action init = all {
    w' = EMPTY,
    req' = BLANK,
    reply' = { outcome: "none", mutated: false },
    before' = EMPTY,
  }

  action perform(q: Req): bool = all {
    w' = resultOf(w, q).after,
    req' = q,
    reply' = resultOf(w, q).reply,
    before' = w,
  }

  action submit(overwrite: bool, content: int): bool =
    perform({ ...BLANK, op: "register", overwrite: overwrite, content: content })

  action improve(dry: bool, session: bool, expected: int): bool =
    perform({ ...BLANK, op: "improve", dry: dry, session: session, changeSet: true,
              proposal: true, expected: expected, reason: true })

  action disturb(kind: str): bool = all {
    w.present,
    perform({ ...BLANK, op: kind }),
  }

  action anySubmit = {
    nondet overwrite = Set(true, false).oneOf()
    nondet content = Set(5, 6).oneOf()
    submit(overwrite, content)
  }

  action anyImprove = {
    nondet dry = Set(true, false).oneOf()
    nondet session = Set(true, false).oneOf()
    nondet changeSet = Set(true, false).oneOf()
    nondet proposal = Set(true, false).oneOf()
    nondet reason = Set(true, false).oneOf()
    nondet expected = Set(0, 7, 8).oneOf()
    perform({ ...BLANK, op: "improve", dry: dry, session: session, changeSet: changeSet,
              proposal: proposal, expected: expected, reason: reason })
  }

  action anyDisturb = {
    nondet kind = Set("foreign", "delete", "intervene").oneOf()
    disturb(kind)
  }

  action step = any { anySubmit, anyImprove, anyDisturb }

  pure def command(op: str): bool = op == "register" or op == "improve"

  val safe = and {
    (command(req.op) and not(reply.mutated)) implies (w == before),
    reply.mutated implies (w.revision == before.revision + 1),
    (req.op == "improve" and req.dry) implies (not(reply.mutated) and w == before),
    (req.op == "register" and reply.mutated and before.present) implies
      (req.overwrite and before.owned and before.live and not(before.claimed)),
    (req.op == "improve" and reply.mutated) implies
      (not(req.dry) and req.session and req.changeSet and req.reason and
       req.expected == PROPOSED and before.revision == BASE and w.digest == req.expected),
  }

  run overwrite_run =
    init.then(submit(false, 5)).then(submit(true, 6))
      .expect(safe and reply.outcome == "overwrite" and w.revision == 2)
  run duplicate_run =
    init.then(submit(false, 5)).then(submit(false, 6))
      .expect(safe and reply.outcome == "duplicate_refused")
  run ownership_run =
    init.then(submit(false, 5)).then(disturb("foreign")).then(submit(true, 6))
      .expect(safe and reply.outcome == "ownership_conflict")
  run deleted_run =
    init.then(submit(false, 5)).then(disturb("delete")).then(submit(true, 6))
      .expect(safe and reply.outcome == "deleted_refused")
  run proposal_run =
    init.then(submit(false, 5)).then(improve(true, true, 0))
      .expect(safe and reply.outcome == "propose")
  run missing_session_run =
    init.then(submit(false, 5)).then(improve(false, false, 7))
      .expect(safe and reply.outcome == "session_evidence_missing")
  run digest_mismatch_run =
    init.then(submit(false, 5)).then(improve(false, true, 8))
      .expect(safe and reply.outcome == "digest_mismatch")
  run apply_replay_run =
    init.then(submit(false, 5)).then(improve(false, true, 7)).then(improve(false, true, 7))
      .expect(safe and reply.outcome == "replayed_applied" and w.revision == 2)
  run conflict_run =
    init.then(submit(false, 5)).then(disturb("intervene")).then(improve(false, true, 7))
      .expect(safe and reply.outcome == "definition_conflict")
}
