// One attempt of a typed executeWorkflow or rerunSession host.
// decision and mayPublish mirror the public production decisions of typedrun.
// tests/graphql_operations replays the traces through them.
module typedrun {
  var operation: str
  var phase: str
  var attempts: int
  var admissions: int
  var starts: int
  var terminals: int
  var replies: int
  var writes: int
  var mode: str
  var rights: bool
  var rootCount: int
  var variablesState: str
  var patchState: str
  var priorInvalid: bool
  var priorUnbound: bool
  var mismatch: bool
  var identityEvidence: bool
  var decision: str
  var mayPublish: bool

  pure def wrongShape(shape: str): bool = shape == "scalar"
  pure def hasMembers(shape: str): bool = shape == "one" or shape == "many"

  pure def decideRequest(granted: bool, roots: int, variables: str, patch: str,
      invalid: bool, unbound: bool, differs: bool): str =
    if (not(granted)) "unauthenticated"
    else if (roots > 1) "roots"
    else if (roots == 0) "validation"
    else if (invalid or wrongShape(variables) or wrongShape(patch)) "validation"
    else if (unbound or hasMembers(variables) or hasMembers(patch)) "unsupported"
    else if (differs) "resolver"
    else "none"

  action init = all {
    operation' = "init",
    phase' = "Ready",
    attempts' = 0,
    admissions' = 0,
    starts' = 0,
    terminals' = 0,
    replies' = 0,
    writes' = 0,
    mode' = "execute",
    rights' = false,
    rootCount' = 0,
    variablesState' = "absent",
    patchState' = "absent",
    priorInvalid' = false,
    priorUnbound' = false,
    mismatch' = false,
    identityEvidence' = false,
    decision' = "pending",
    mayPublish' = false,
  }

  action keepRequest = all {
    mode' = mode,
    rights' = rights,
    rootCount' = rootCount,
    variablesState' = variablesState,
    patchState' = patchState,
    priorInvalid' = priorInvalid,
    priorUnbound' = priorUnbound,
    mismatch' = mismatch,
    identityEvidence' = identityEvidence,
    decision' = decision,
  }

  action authenticateWith(kind, granted, roots, variables, patch, invalid, unbound, differs, evidence) = all {
    phase == "Ready",
    operation' = "authenticate",
    phase' = "Authenticated",
    attempts' = attempts + 1,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mode' = kind,
    rights' = granted,
    rootCount' = roots,
    variablesState' = variables,
    patchState' = patch,
    priorInvalid' = invalid,
    priorUnbound' = unbound,
    mismatch' = differs,
    identityEvidence' = evidence,
    decision' = decideRequest(granted, roots, variables, patch, invalid, unbound, differs),
    mayPublish' = false,
  }

  action authenticate = authenticateWith("execute", true, 1, "absent", "absent", false, false, false, true)

  action authenticateObjects(variables, patch) =
    authenticateWith("execute", true, 1, variables, patch, false, false, false, true)

  // Rerun has no object fields, so they stay absent in that mode.
  action authenticateAny = {
    nondet kind = Set("execute", "rerun").oneOf()
    nondet granted = Set(true, false).oneOf()
    nondet roots = Set(0, 1, 2).oneOf()
    nondet variables = Set("absent", "null", "empty", "one", "many", "scalar").oneOf()
    nondet patch = Set("absent", "null", "empty", "one", "many", "scalar").oneOf()
    nondet invalid = Set(true, false).oneOf()
    nondet unbound = Set(true, false).oneOf()
    nondet differs = Set(true, false).oneOf()
    nondet evidence = Set(true, false).oneOf()
    authenticateWith(kind, granted, roots,
      if (kind == "rerun") "absent" else variables,
      if (kind == "rerun") "absent" else patch,
      invalid, unbound, differs, evidence)
  }

  action refuse = all {
    or { phase == "Ready", phase == "Authenticated", phase == "Reserved" },
    operation' = "refuse",
    phase' = "Refused",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action reserveReplies = all {
    phase == "Authenticated",
    decision == "none",
    operation' = "reserveReplies",
    phase' = "Reserved",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action admitOwner = all {
    phase == "Reserved",
    operation' = "admitOwner",
    phase' = "Admitted",
    attempts' = attempts,
    admissions' = admissions + 1,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action createRun = all {
    phase == "Admitted",
    operation' = "createRun",
    phase' = "Started",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts + 1,
    terminals' = terminals,
    replies' = replies,
    writes' = writes + 1,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action confirmTerminal = all {
    phase == "Started",
    operation' = "confirmTerminal",
    phase' = "Confirmed",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals + 1,
    replies' = replies,
    writes' = writes,
    mayPublish' = identityEvidence,
    keepRequest,
  }

  action answerData = all {
    phase == "Confirmed",
    mayPublish,
    operation' = "answerData",
    phase' = "Answered",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies + 1,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action loseEvidence = all {
    or { phase == "Admitted", phase == "Started", phase == "Confirmed" },
    operation' = "loseEvidence",
    phase' = "Uncertain",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action releaseSession = all {
    or { phase == "Refused", phase == "Answered", phase == "Uncertain" },
    operation' = "releaseSession",
    phase' = "Released",
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action step = any {
    authenticateAny,
    authenticate,
    refuse,
    reserveReplies,
    admitOwner,
    createRun,
    confirmTerminal,
    answerData,
    loseEvidence,
    releaseSession,
  }

  val safe = and {
    replies <= terminals,
    terminals <= starts,
    starts <= admissions,
    admissions <= attempts,
    attempts <= 1,
    (phase == "Refused") implies (starts == 0),
    (decision != "none") implies (admissions == 0 and starts == 0 and writes == 0 and replies == 0),
    (replies == 1) implies (identityEvidence and mayPublish),
  }

  run answered_run = init.then(authenticate).then(reserveReplies).then(admitOwner)
    .then(createRun).then(confirmTerminal).then(answerData).expect(replies == 1)

  run refused_before_effect_run = init.then(authenticate).then(refuse).expect(starts == 0 and replies == 0)

  run lost_evidence_has_no_reply_run = init.then(authenticate).then(reserveReplies).then(admitOwner)
    .then(createRun).then(loseEvidence).expect(replies == 0 and starts == 1)

  run empty_objects_answered_run = init.then(authenticateObjects("empty", "empty")).then(reserveReplies)
    .then(admitOwner).then(createRun).then(confirmTerminal).then(answerData).then(releaseSession)
    .expect(replies == 1 and writes == 1)

  run null_objects_answered_run = init.then(authenticateObjects("null", "empty")).then(reserveReplies)
    .then(admitOwner).then(createRun).then(confirmTerminal).then(answerData).expect(replies == 1)

  run variables_member_refused_run = init.then(authenticateObjects("one", "empty")).then(refuse)
    .expect(decision == "unsupported" and starts == 0 and writes == 0)

  run patch_member_refused_run = init.then(authenticateObjects("empty", "one")).then(refuse)
    .expect(decision == "unsupported" and writes == 0)

  run many_members_refused_run = init.then(authenticateObjects("many", "many")).then(refuse)
    .expect(decision == "unsupported" and writes == 0)

  run variables_shape_invalid_run = init.then(authenticateObjects("scalar", "one")).then(refuse)
    .expect(decision == "validation" and writes == 0)

  run patch_shape_invalid_run = init.then(authenticateObjects("one", "scalar")).then(refuse)
    .expect(decision == "validation" and writes == 0)

  run prior_invalid_kept_run = init
    .then(authenticateWith("execute", true, 1, "empty", "empty", true, false, false, true)).then(refuse)
    .expect(decision == "validation" and writes == 0)

  run prior_unbound_kept_run = init
    .then(authenticateWith("execute", true, 1, "empty", "empty", false, true, false, true)).then(refuse)
    .expect(decision == "unsupported" and writes == 0)

  run mismatch_refused_run = init
    .then(authenticateWith("execute", true, 1, "empty", "absent", false, false, true, true)).then(refuse)
    .expect(decision == "resolver" and writes == 0)

  run duplicate_roots_refused_run = init
    .then(authenticateWith("execute", true, 2, "empty", "empty", false, false, false, true)).then(refuse)
    .expect(decision == "roots" and writes == 0)

  run skipped_root_refused_run = init
    .then(authenticateWith("execute", true, 0, "absent", "absent", false, false, false, true)).then(refuse)
    .expect(decision == "validation" and writes == 0)

  run denied_refused_run = init
    .then(authenticateWith("rerun", false, 1, "absent", "absent", false, false, false, true)).then(refuse)
    .expect(decision == "unauthenticated" and writes == 0)

  run missing_identity_has_no_reply_run = init
    .then(authenticateWith("execute", true, 1, "empty", "empty", false, false, false, false))
    .then(reserveReplies).then(admitOwner).then(createRun).then(confirmTerminal).then(loseEvidence)
    .expect(replies == 0 and not(mayPublish))

  run rerun_answered_run = init
    .then(authenticateWith("rerun", true, 1, "absent", "absent", false, false, false, true))
    .then(reserveReplies).then(admitOwner).then(createRun).then(confirmTerminal).then(answerData)
    .expect(replies == 1)

  run rerun_refused_run = init
    .then(authenticateWith("rerun", true, 1, "absent", "absent", false, true, false, true)).then(refuse)
    .expect(decision == "unsupported" and writes == 0)
}
