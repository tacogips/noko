module workflowcopy {
  // One `workflow checkout|create` publication. `s` holds the phase, the visible
  // leaf, the displaced tree, the stable outcome and the number of identifier
  // tokens changed in the staged bundle. `inp` records every operation and its
  // inputs so the production replay needs only the trace. The target "current"
  // and "prior" trees are complete exports. "extra" holds one unrelated file.
  type S = { phase: str, leaf: str, kept: str, reason: str, edits: int }
  type Inp = {
    op: str, verb: str, scope: str, bound: bool, sameName: bool,
    overwrite: bool, target: str, headSeq: int, compete: bool, leafIsNew: bool
  }
  var s: S
  var inp: Inp

  pure val blank: Inp = {
    op: "init", verb: "checkout", scope: "auto", bound: false, sameName: true,
    overwrite: false, target: "absent", headSeq: 1, compete: false, leafIsNew: true
  }

  pure def owned(kind: str): bool = (kind == "current" or kind == "prior")
  pure def foreign_target(kind: str): bool = (kind == "extra" or kind == "foreign")
  pure def first_leaf(kind: str): str =
    if (kind == "absent") "absent" else if (owned(kind)) "old" else "foreign"
  pure def stop(c: S, why: str): S = { ...c, phase: "done", reason: why }

  action init: bool = all {
    s' = { phase: "idle", leaf: "absent", kept: "none", reason: "none", edits: 0 },
    inp' = blank
  }

  action begin_copy(verb: str, scope: str, bound: bool, sameName: bool, overwrite: bool, target: str): bool = all {
    s.phase == "idle",
    s' = { ...s, phase: "requested", leaf: first_leaf(target) },
    inp' = { ...blank, op: "begin", verb: verb, scope: scope, bound: bound,
             sameName: sameName, overwrite: overwrite, target: target }
  }

  action admit_request: bool = all {
    s.phase == "requested",
    s' = if (inp.scope == "user") stop(s, "user_scope")
         else if (inp.scope == "project" and not(inp.bound)) stop(s, "unbound")
         else { ...s, phase: "selected" },
    inp' = { ...inp, op: "admit" }
  }

  action validate_target(headSeq: int): bool = all {
    s.phase == "selected",
    s' = if (headSeq != 1) stop(s, "stale")
         else if (inp.target == "absent") { ...s, phase: "validated" }
         else if (not(inp.overwrite)) stop(s, "exists")
         else if (foreign_target(inp.target)) stop(s, "foreign")
         else { ...s, phase: "validated" },
    inp' = { ...inp, op: "validate", headSeq: headSeq }
  }

  action stage_bundle: bool = all {
    s.phase == "validated",
    s' = { ...s, phase: "staged", edits: if (inp.verb == "create" and not(inp.sameName)) 1 else 0 },
    inp' = { ...inp, op: "stage" }
  }

  // A competing writer creates the absent leaf or edits the old tree.
  action publish_bundle(headSeq: int, compete: bool): bool = all {
    s.phase == "staged",
    s' = if (headSeq != 1) stop(s, "stale")
         else if (compete) stop({ ...s, leaf: if (inp.target == "absent") "foreign" else "edited" }, "failed")
         else { ...s, phase: "published", leaf: "new", kept: if (owned(inp.target)) "old" else "none" },
    inp' = { ...inp, op: "publish", headSeq: headSeq, compete: compete }
  }

  // Failure after the rename. Another entry at the leaf is never moved.
  action break_publication(leafIsNew: bool): bool = all {
    s.phase == "published",
    s' = if (not(leafIsNew)) stop({ ...s, leaf: "foreign" }, "recovery")
         else if (s.kept == "old") stop({ ...s, leaf: "old", kept: "none" }, "failed")
         else stop({ ...s, leaf: "absent" }, "failed"),
    inp' = { ...inp, op: "break", leafIsNew: leafIsNew }
  }

  action commit_bundle: bool = all {
    s.phase == "published",
    s' = stop({ ...s, kept: "none" }, if (s.kept == "old") "replaced" else "created"),
    inp' = { ...inp, op: "commit" }
  }

  // Process death keeps whatever is visible and whatever was retained.
  action interrupt_publication: bool = all {
    (s.phase == "staged" or s.phase == "published"),
    s' = stop(s, "recovery"),
    inp' = { ...inp, op: "interrupt" }
  }

  action begin_any: bool =
    nondet verb = oneOf(Set("checkout", "create"))
    nondet scope = oneOf(Set("auto", "project", "user"))
    nondet bound = oneOf(Set(true, false))
    nondet same = oneOf(Set(true, false))
    nondet force = oneOf(Set(true, false))
    nondet target = oneOf(Set("absent", "current", "prior", "extra", "foreign"))
    begin_copy(verb, scope, bound, same, force, target)

  action validate_any: bool =
    nondet observedSeq = oneOf(Set(1, 2))
    validate_target(observedSeq)

  action publish_any: bool =
    nondet observedSeq = oneOf(Set(1, 2))
    nondet race = oneOf(Set(true, false))
    publish_bundle(observedSeq, race)

  action break_any: bool =
    nondet ours = oneOf(Set(true, false))
    break_publication(ours)

  action rest_done: bool = all {
    s.phase == "done",
    s' = s,
    inp' = { ...inp, op: "idle" }
  }

  action step: bool = any {
    begin_any,
    admit_request,
    validate_any,
    stage_bundle,
    publish_any,
    break_any,
    commit_bundle,
    interrupt_publication,
    rest_done
  }

  // Old bytes survive until commit, foreign entries stay, and success needs
  // every admission.
  val safe: bool = and {
    (owned(inp.target) and s.phase != "idle" and s.reason != "replaced") implies
      (s.leaf == "old" or s.kept == "old" or s.leaf == "edited"),
    (foreign_target(inp.target) and s.phase != "idle") implies (s.leaf == "foreign"),
    (s.reason == "replaced") implies (inp.overwrite and owned(inp.target) and s.leaf == "new"),
    (s.reason == "created") implies (inp.target == "absent" and s.leaf == "new"),
    (s.reason == "created" or s.reason == "replaced") implies
      (inp.scope != "user" and (inp.scope != "project" or inp.bound) and inp.headSeq == 1),
    s.edits <= 1,
    (s.edits == 1) implies (inp.verb == "create" and not(inp.sameName))
  }

  run checkout_new_run = init
    .then(begin_copy("checkout", "auto", false, false, false, "absent"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(commit_bundle)
  run create_rename_run = init
    .then(begin_copy("create", "project", true, false, false, "absent"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(commit_bundle)
  run create_same_name_run = init
    .then(begin_copy("create", "auto", false, true, false, "absent"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(commit_bundle)
  run replace_current_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "current"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(commit_bundle)
  run replace_prior_run = init
    .then(begin_copy("create", "auto", false, false, true, "prior"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(commit_bundle)
  run exists_run = init
    .then(begin_copy("checkout", "auto", false, true, false, "current"))
    .then(admit_request).then(validate_target(1))
  run foreign_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "foreign"))
    .then(admit_request).then(validate_target(1))
  run extra_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "extra"))
    .then(admit_request).then(validate_target(1))
  run user_scope_run = init
    .then(begin_copy("checkout", "user", true, true, false, "absent"))
    .then(admit_request)
  run unbound_run = init
    .then(begin_copy("create", "project", false, false, false, "absent"))
    .then(admit_request)
  run stale_select_run = init
    .then(begin_copy("checkout", "auto", false, true, false, "absent"))
    .then(admit_request).then(validate_target(2))
  run stale_publish_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "current"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(2, false))
  run race_run = init
    .then(begin_copy("create", "auto", false, false, false, "absent"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, true))
  run edited_target_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "current"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, true))
  run rollback_exchange_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "current"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(break_publication(true))
  run rollback_withdraw_run = init
    .then(begin_copy("create", "auto", false, false, false, "absent"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(break_publication(true))
  run blocked_restore_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "current"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(break_publication(false))
  run interrupt_run = init
    .then(begin_copy("checkout", "auto", false, true, true, "prior"))
    .then(admit_request).then(validate_target(1)).then(stage_bundle)
    .then(publish_bundle(1, false)).then(interrupt_publication)
}
