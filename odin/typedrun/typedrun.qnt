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
  var controls: List[str]
  var priorInvalid: bool
  var priorUnbound: bool
  var mismatch: bool
  var identityEvidence: bool
  var decision: str
  var mayPublish: bool

  var prefixState: str
  var prefixIntent: bool
  var prefixMeasured: bool
  var prefixOwner: bool
  var prefixRevision: bool
  var prefixUnchanged: bool
  var prefixSwapped: bool
  var prefixDecision: str
  var prefixMode: str
  var prefixRows: List[int]
  var prefixPublished: int
  var prefixRight: bool
  var prefixStepStarts: List[int]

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

  pure val omitted = ["omitted", "omitted", "omitted", "omitted", "omitted", "omitted"]
  pure def compared(e: str): bool = e == "matches" or e == "different"

  pure def decideEffective(variables: str, patch: str, invalid: bool, unbound: bool,
                           differs: bool, evidence: List[str]): str =
    if (invalid or wrongShape(variables) or wrongShape(patch) or evidence.indices().exists(i => evidence[i] == "invalid")) "validation"
    else if (unbound or evidence.indices().exists(i => evidence[i] == "missing") or
             (hasMembers(variables) and not(compared(evidence[0]))) or
             (hasMembers(patch) and not(compared(evidence[1])))) "unsupported"
    else if (differs or evidence.indices().exists(i => evidence[i] == "different")) "resolver"
    else "none"

  action init = all {
    operation' = "init",
    phase' = "Ready",
    prefixState' = "idle",
    prefixIntent' = false,
    prefixMeasured' = false,
    prefixOwner' = false,
    prefixRevision' = false,
    prefixUnchanged' = false,
    prefixSwapped' = false,
    prefixDecision' = "pending",
    prefixMode' = "invalid",
    prefixRows' = [],
    prefixPublished' = 0,
    prefixRight' = false,
    prefixStepStarts' = [0, 0, 0],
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
    controls' = omitted,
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
    controls' = controls,
    priorInvalid' = priorInvalid,
    priorUnbound' = priorUnbound,
    mismatch' = mismatch,
    identityEvidence' = identityEvidence,
    decision' = decision,
  }

  action keepPrefix = all {
    prefixState' = prefixState,
    prefixIntent' = prefixIntent,
    prefixMeasured' = prefixMeasured,
    prefixOwner' = prefixOwner,
    prefixRevision' = prefixRevision,
    prefixUnchanged' = prefixUnchanged,
    prefixSwapped' = prefixSwapped,
    prefixDecision' = prefixDecision,
    prefixMode' = prefixMode,
    prefixRows' = prefixRows,
    prefixPublished' = prefixPublished,
    prefixRight' = prefixRight,
    prefixStepStarts' = prefixStepStarts,
  }

  action keepRequestEffects = all {
    phase' = phase,
    attempts' = attempts,
    admissions' = admissions,
    starts' = starts,
    terminals' = terminals,
    replies' = replies,
    writes' = writes,
    mayPublish' = mayPublish,
    keepRequest,
  }

  action authenticateMeasured(kind, granted, roots, variables, patch, invalid, unbound, differs, evidence, measured) = all {
    phase == "Ready",
    prefixState == "idle",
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
    controls' = measured,
    priorInvalid' = invalid,
    priorUnbound' = unbound,
    mismatch' = differs,
    identityEvidence' = evidence,
    decision' = if (kind == "effective")
      decideEffective(variables, patch, invalid, unbound, differs, measured)
      else decideRequest(granted, roots, variables, patch, invalid, unbound, differs),
    mayPublish' = false,
    keepPrefix,
  }

  action authenticateWith(kind, granted, roots, variables, patch, invalid, unbound, differs, evidence) =
    authenticateMeasured(kind, granted, roots, variables, patch, invalid, unbound, differs, evidence, omitted)

  action effective(variables, patch, unbound, measured) =
    authenticateMeasured("effective", true, 1, variables, patch, false, unbound, false, true, measured)

  action effectiveAny = {
    nondet variable = Set("omitted", "invalid", "missing", "different", "matches").oneOf()
    nondet patch = Set("omitted", "invalid", "missing", "different", "matches").oneOf()
    nondet limit = Set("omitted", "invalid", "missing", "different", "matches").oneOf()
    nondet unbound = Set(false, true).oneOf()
    effective("one", "many", unbound, [variable, patch, limit, "omitted", "omitted", "omitted"])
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
    prefixState == "idle",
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
    keepPrefix,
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
    keepPrefix,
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
    keepPrefix,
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
    keepPrefix,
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
    keepPrefix,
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
    keepPrefix,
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
    keepPrefix,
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
    keepPrefix,
  }

  action prefixValidate(intent, measured, owner, revision) = all {
    prefixState == "idle",
    phase == "Ready",
    operation' = "prefixValidate",
    keepRequestEffects,
    prefixState' = "validated",
    prefixIntent' = intent,
    prefixMeasured' = measured,
    prefixOwner' = owner,
    prefixRevision' = revision,
    prefixUnchanged' = true,
    prefixSwapped' = prefixSwapped,
    prefixDecision' = if (not(intent)) "none" else if (not(measured)) "unsupported" else if (not(owner and revision)) "resolver" else "none",
    prefixMode' = if (not(intent)) "fresh" else if (measured and owner and revision) "preserve" else "invalid",
    prefixRows' = prefixRows,
    prefixPublished' = prefixPublished,
    prefixRight' = prefixRight,
    prefixStepStarts' = prefixStepStarts,
  }

  action prefixInvalidate(owner, revision, unchanged) = all {
    prefixState == "validated",
    operation' = "prefixInvalidate",
    keepRequestEffects,
    prefixState' = "invalidated",
    prefixIntent' = prefixIntent,
    prefixMeasured' = prefixMeasured,
    prefixOwner' = owner,
    prefixRevision' = revision,
    prefixUnchanged' = unchanged,
    prefixSwapped' = prefixSwapped,
    prefixDecision' = prefixDecision,
    prefixMode' = prefixMode,
    prefixRows' = prefixRows,
    prefixPublished' = prefixPublished,
    prefixRight' = prefixRight,
    prefixStepStarts' = prefixStepStarts,
  }

  action prefixSelect(swapped) = {
    val selected = prefixDecision == "none" and prefixMeasured and prefixOwner and
      prefixRevision and prefixUnchanged and prefixPublished == 0 and (not(prefixIntent) or not(swapped))
    all {
      prefixState.in(Set("validated", "invalidated", "selected", "reopened")),
      operation' = "prefixSelect",
      keepRequestEffects,
      prefixState' = if (selected) "selected" else prefixState,
      prefixIntent' = prefixIntent,
      prefixMeasured' = prefixMeasured,
      prefixOwner' = prefixOwner,
      prefixRevision' = prefixRevision,
      prefixUnchanged' = prefixUnchanged,
      prefixSwapped' = swapped,
      prefixDecision' = prefixDecision,
      prefixMode' = prefixMode,
      prefixRows' = if (selected and prefixIntent) [0, 1] else prefixRows,
      prefixPublished' = if (selected) prefixPublished + 1 else prefixPublished,
      prefixRight' = (prefixRight or selected),
      prefixStepStarts' = prefixStepStarts,
    }
  }

  action prefixLoseAck = all {
    prefixState == "selected",
    operation' = "prefixLoseAck",
    keepRequestEffects,
    prefixState' = "lost",
    prefixIntent' = prefixIntent,
    prefixMeasured' = prefixMeasured,
    prefixOwner' = prefixOwner,
    prefixRevision' = prefixRevision,
    prefixUnchanged' = prefixUnchanged,
    prefixSwapped' = prefixSwapped,
    prefixDecision' = prefixDecision,
    prefixMode' = prefixMode,
    prefixRows' = prefixRows,
    prefixPublished' = prefixPublished,
    prefixRight' = false,
    prefixStepStarts' = prefixStepStarts,
  }

  action prefixReopen = all {
    prefixState.in(Set("selected", "lost", "reopened")),
    operation' = "prefixReopen",
    keepRequestEffects,
    prefixState' = "reopened",
    prefixIntent' = prefixIntent,
    prefixMeasured' = prefixMeasured,
    prefixOwner' = prefixOwner,
    prefixRevision' = prefixRevision,
    prefixUnchanged' = prefixUnchanged,
    prefixSwapped' = prefixSwapped,
    prefixDecision' = prefixDecision,
    prefixMode' = prefixMode,
    prefixRows' = prefixRows,
    prefixPublished' = prefixPublished,
    prefixRight' = false,
    prefixStepStarts' = prefixStepStarts,
  }

  action prefixStartSuffix = all {
    prefixState == "selected",
    prefixRight,
    operation' = "prefixStartSuffix",
    keepRequestEffects,
    prefixState' = prefixState,
    prefixIntent' = prefixIntent,
    prefixMeasured' = prefixMeasured,
    prefixOwner' = prefixOwner,
    prefixRevision' = prefixRevision,
    prefixUnchanged' = prefixUnchanged,
    prefixSwapped' = prefixSwapped,
    prefixDecision' = prefixDecision,
    prefixMode' = prefixMode,
    prefixRows' = prefixRows,
    prefixPublished' = prefixPublished,
    prefixRight' = false,
    prefixStepStarts' = [0, 0, 1],
  }

  action prefixValidateAny = {
    nondet intent = Set(true, false).oneOf()
    nondet measured = Set(true, false).oneOf()
    nondet owner = Set(true, false).oneOf()
    nondet revision = Set(true, false).oneOf()
    prefixValidate(intent, measured, owner, revision)
  }

  action prefixInvalidateAny = {
    nondet owner = Set(true, false).oneOf()
    nondet revision = Set(true, false).oneOf()
    nondet unchanged = Set(true, false).oneOf()
    prefixInvalidate(owner, revision, unchanged)
  }

  action step = any {
    authenticateAny,
    effectiveAny,
    authenticate,
    refuse,
    reserveReplies,
    admitOwner,
    createRun,
    confirmTerminal,
    answerData,
    loseEvidence,
    releaseSession,
    prefixValidateAny,
    prefixInvalidateAny,
    prefixSelect(false),
    prefixSelect(true),
    prefixLoseAck,
    prefixReopen,
    prefixStartSuffix,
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
    prefixPublished <= 1,
    prefixStepStarts[0] == 0 and prefixStepStarts[1] == 0,
    (prefixPublished == 0) implies (prefixRows == [] and prefixStepStarts[2] == 0 and not(prefixRight)),
    (not(prefixIntent)) implies (prefixRows == []),
    (prefixPublished == 1 and prefixIntent) implies (prefixRows == [0, 1]),
    (prefixState.in(Set("lost", "reopened"))) implies (prefixPublished == 1 and not(prefixRight)),
  }

  run effective_bound_run = init
    .then(effective("one", "many", false, ["matches", "matches", "matches", "matches", "matches", "matches"]))
    .then(reserveReplies).then(admitOwner).then(createRun).then(confirmTerminal).then(answerData)
    .expect(decision == "none" and replies == 1)

  run effective_missing_run = init
    .then(effective("one", "many", false, ["matches", "matches", "missing", "omitted", "omitted", "omitted"]))
    .then(refuse).expect(decision == "unsupported" and starts == 0 and writes == 0)

  run effective_invalid_run = init
    .then(effective("one", "many", false, ["invalid", "missing", "omitted", "omitted", "omitted", "omitted"]))
    .then(refuse).expect(decision == "validation" and starts == 0 and writes == 0)

  run effective_mismatch_run = init
    .then(effective("one", "many", false, ["matches", "different", "matches", "omitted", "omitted", "omitted"]))
    .then(refuse).expect(decision == "resolver" and starts == 0 and writes == 0)

  run effective_unrelated_run = init
    .then(effective("one", "many", true, ["matches", "matches", "matches", "omitted", "omitted", "omitted"]))
    .then(refuse).expect(decision == "unsupported" and starts == 0 and writes == 0)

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
  run unchecked_true_run = init.then(prefixValidate(true, false, true, true)).then(prefixSelect(false))
    .expect(prefixDecision == "unsupported" and prefixPublished == 0)

  run verified_two_rows_run = init.then(prefixValidate(true, true, true, true)).then(prefixSelect(false))
    .then(prefixStartSuffix).expect(prefixRows == [0, 1] and prefixStepStarts == [0, 0, 1])

  run false_with_evidence_run = init.then(prefixValidate(false, true, true, true)).then(prefixSelect(false))
    .expect(prefixPublished == 1 and prefixRows == [])

  run swapped_rows_run = init.then(prefixValidate(true, true, true, true)).then(prefixSelect(true))
    .expect(prefixPublished == 0)

  run stale_ancestor_run = init.then(prefixValidate(true, true, true, true))
    .then(prefixInvalidate(true, true, false)).then(prefixSelect(false)).expect(prefixPublished == 0)

  run lost_owner_run = init.then(prefixValidate(true, true, true, true))
    .then(prefixInvalidate(false, true, true)).then(prefixSelect(false)).expect(prefixPublished == 0)

  run duplicate_reopen_run = init.then(prefixValidate(true, true, true, true)).then(prefixSelect(false))
    .then(prefixLoseAck).then(prefixReopen).then(prefixSelect(false))
    .expect(prefixPublished == 1 and not(prefixRight) and prefixRows == [0, 1])
}
