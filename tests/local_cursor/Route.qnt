// Standalone local Cursor route: selection, admission, exposure, settlement and
// publication of one grant.
//
// The model states the policy independently of the Odin code. Replay drives the
// production decisions (aicli.decide, adapter.authorize_cursor,
// adapter.admission_reason, adapter.machine_admit, adapter.acp_flags and the aicli
// machine) from each recorded input alone and compares every observable after
// every step. Reasons and stops use the spelling of the Odin enums lowercased.
module Route {
  type Input = {
    selector: str,     // argv shape, meaningful for op == "select"
    step_route: str,   // "cursor" or "cursor_acp", the authored route of the step
    model: str,        // the authored, untrusted Step.model
    grant_model: str,  // the host's allowed model
    permission: str,   // "deny", "unspecified" or "escalate"
    tools: str,        // "none" or "web"
    feature: bool,     // any requested feature, effort or system prompt
    trusted: bool,     // the trusted profile attestation
    prompt: bool,      // false is a blank prompt
    paths: str,        // "ok", "exe_inside", "exe_relative", "dirs_overlap", "dir_relative"
    env: bool,         // caller environment supplied
    limits: bool,      // false exceeds the deadline bound
    cancelled: bool,   // host cancellation already requested
    fresh: bool,       // false is a grant that was already consumed
    foreign: bool,     // a model grant of another route rides on the authorization
    kind: str,         // settlement kind, meaningful for op == "settle"
    write: str         // stdout publication result: "ok", "partial" or "failed"
  }

  var input: Input
  var op: str
  var phase: str       // idle, selected, refused, admitted, settled
  var route: str       // selected route: cursor, cursor_acp or none
  var stop: str        // selection or settlement stop
  var decision: str    // "", admit, refuse
  var reason: str
  var model: str
  var dispatches: int
  var exposed: bool
  var unknown: bool
  var publication: str // none, complete, partial or failed

  pure val SELECTORS = Set("cursor", "cursor_acp", "mixed_cursor_acp", "mixed_acp_cursor", "mixed_claude", "tmp_stray")
  pure val SETTLES = Set("complete", "transport", "unverified", "timeout", "known_protocol", "cancelled", "close_failed")
  pure val WRITES = Set("ok", "partial", "failed")
  pure val VARIANTS = Set(
    "ok", "perm_unspecified", "perm_escalate", "tools", "feature", "untrusted", "prompt", "model_blank",
    "model_bad", "model_colon", "model_mismatch", "grant_model_bad", "env", "exe_inside", "exe_relative",
    "dirs_overlap", "dir_relative", "limits", "cancelled", "consumed", "step_acp", "foreign"
  )

  // The concrete models of the finite domain that satisfy the Cursor grammar.
  pure def model_ok(m: str): bool = Set("gpt-5.5", "claude-4.5-sonnet").contains(m)

  pure val base: Input = {
    selector: "cursor", step_route: "cursor", model: "gpt-5.5", grant_model: "gpt-5.5", permission: "deny",
    tools: "none", feature: false, trusted: true, prompt: true, paths: "ok", env: false, limits: true,
    cancelled: false, fresh: true, foreign: false, kind: "complete", write: "ok"
  }

  pure def with_kind(k: str): Input =
    if (k == "perm_unspecified") { ...base, permission: "unspecified" }
    else if (k == "perm_escalate") { ...base, permission: "escalate" }
    else if (k == "tools") { ...base, tools: "web" }
    else if (k == "feature") { ...base, feature: true }
    else if (k == "untrusted") { ...base, trusted: false }
    else if (k == "prompt") { ...base, prompt: false }
    else if (k == "model_blank") { ...base, model: "", grant_model: "" }
    else if (k == "model_bad") { ...base, model: "bad model", grant_model: "bad model" }
    else if (k == "model_colon") { ...base, model: "a b", grant_model: "a b" }
    else if (k == "model_mismatch") { ...base, grant_model: "claude-4.5-sonnet" }
    else if (k == "grant_model_bad") { ...base, grant_model: "a b" }
    else if (k == "env") { ...base, env: true }
    else if (k == "exe_inside") { ...base, paths: "exe_inside" }
    else if (k == "exe_relative") { ...base, paths: "exe_relative" }
    else if (k == "dirs_overlap") { ...base, paths: "dirs_overlap" }
    else if (k == "dir_relative") { ...base, paths: "dir_relative" }
    else if (k == "limits") { ...base, limits: false }
    else if (k == "cancelled") { ...base, cancelled: true }
    else if (k == "consumed" or k == "reuse") { ...base, fresh: false }
    else if (k == "step_acp") { ...base, step_route: "cursor_acp" }
    else if (k == "foreign") { ...base, foreign: true }
    else base

  // The route and stop of the argv decision. Mixed selectors never run anything.
  pure def selected_route(s: str): str =
    if (s == "cursor") "cursor" else if (s == "cursor_acp") "cursor_acp" else "none"

  pure def selected_stop(s: str): str =
    if (s == "cursor" or s == "cursor_acp") "none"
    else if (s == "tmp_stray") "cursor_option_invalid"
    else "cursor_conflict"

  // First failing rule decides, in the order of the production admission.
  pure def refusal(i: Input): str =
    if (not(i.fresh)) "duplicate_dispatch"
    else if (i.step_route != "cursor") "authorization_mismatch"
    else if (i.foreign) "authorization_mismatch"
    else if (i.permission == "unspecified") "permission_required"
    else if (i.permission == "escalate") "permission_escalation"
    else if (i.tools != "none") "tools_unavailable"
    else if (i.feature or not(i.trusted)) "unsupported_feature"
    else if (not(i.prompt)) "invalid_prompt"
    else if (not(model_ok(i.model)) or not(model_ok(i.grant_model))) "invalid_model"
    else if (i.model != i.grant_model) "authorization_mismatch"
    else if (i.env) "environment_not_allowed"
    else if (i.paths != "ok") "invalid_working_dir"
    else if (not(i.limits)) "invalid_limits"
    else if (i.cancelled) "cancelled"
    else ""

  // Uncertainty after a dispatch: only an exposed prompt without a verified end.
  pure def settled_unknown(k: str, ex: bool): bool =
    if (k == "complete" or k == "known_protocol") false else ex

  pure def settled_stop(k: str, w: str): str =
    if (k == "complete") (if (w == "ok") "completed" else "output_failed")
    else if (k == "unverified") "unverified"
    else if (k == "timeout") "timed_out"
    else if (k == "cancelled") "cancelled"
    else "run_failed"

  pure def settled_publication(k: str, w: str): str =
    if (k != "complete") "none"
    else if (w == "ok") "complete"
    else if (w == "partial") "partial"
    else "failed"

  action init = all {
    input' = base,
    op' = "init",
    phase' = "idle",
    route' = "none",
    stop' = "none",
    decision' = "",
    reason' = "",
    model' = "",
    dispatches' = 0,
    exposed' = false,
    unknown' = false,
    publication' = "none"
  }

  action choose_route(s: str): bool = all {
    phase == "idle",
    input' = { ...base, selector: s },
    op' = "select",
    route' = selected_route(s),
    stop' = selected_stop(s),
    phase' = if (selected_route(s) == "none") "refused" else "selected",
    decision' = decision,
    reason' = reason,
    model' = model,
    dispatches' = dispatches,
    exposed' = exposed,
    unknown' = unknown,
    publication' = publication
  }

  // A consumed grant can only be refused; a fresh one is decided once.
  action admit(i: Input): bool = {
    val why = refusal(i)
    all {
      (phase == "selected" and (route == "cursor" or i.step_route == "cursor_acp")) or (phase != "idle" and not(i.fresh)),
      input' = i,
      op' = "admit",
      decision' = if (why == "") "admit" else "refuse",
      reason' = why,
      model' = if (why == "") i.grant_model else "",
      phase' = if (phase != "selected") phase else if (why == "") "admitted" else "refused",
      dispatches' = dispatches + (if (why == "") 1 else 0),
      route' = route,
      stop' = stop,
      exposed' = exposed,
      unknown' = unknown,
      publication' = publication
    }
  }

  // The prompt bytes reached the child: from here on the turn may have run.
  action expose = all {
    phase == "admitted",
    not(exposed),
    input' = input,
    op' = "expose",
    exposed' = true,
    phase' = phase,
    route' = route,
    stop' = stop,
    decision' = decision,
    reason' = reason,
    model' = model,
    dispatches' = dispatches,
    unknown' = unknown,
    publication' = publication
  }

  action settle(k: str, w: str): bool = all {
    phase == "admitted",
    k != "complete" or exposed,
    input' = { ...input, kind: k, write: w },
    op' = "settle",
    phase' = "settled",
    stop' = settled_stop(k, w),
    unknown' = settled_unknown(k, exposed),
    publication' = settled_publication(k, w),
    route' = route,
    exposed' = exposed,
    decision' = decision,
    reason' = reason,
    model' = model,
    dispatches' = dispatches
  }

  action step = {
    nondet sel = SELECTORS.oneOf()
    nondet k = VARIANTS.oneOf()
    nondet s = SETTLES.oneOf()
    nondet w = WRITES.oneOf()
    nondet bias = 0.to(3).oneOf()
    // Most selections and a quarter of the fresh decisions are the all-clear path.
    val sel2 = if (bias < 3) "cursor" else sel
    // A selected ACP route is only ever tried with an ACP step, which must be refused.
    val kk = if (phase == "selected" and route == "cursor_acp") "step_acp" else if (phase == "selected") (if (bias == 0) "ok" else k) else "reuse"
    val sk = if (s == "complete" and not(exposed)) "transport" else s
    any { choose_route(sel2), admit(with_kind(kk)), expose, settle(sk, w) }
  }

  // At most one dispatch ever; a refusal and a duplicate dispatch nothing.
  val one_dispatch = dispatches <= 1
  val refusal_is_inert = (phase == "refused") implies (dispatches == 0)
  val admission_iff = op != "admit" or ((decision == "admit") == (refusal(input) == ""))
  val dispatch_is_cursor = (decision == "admit") implies (input.step_route == "cursor" and input.model == input.grant_model and model == input.grant_model)
  val uncertainty_needs_exposure = unknown implies exposed
  val publication_needs_clean_dispatch = (publication != "none") implies (dispatches == 1 and input.kind == "complete" and exposed)
  val completed_needs_clean_write = (stop == "completed") implies (publication == "complete" and input.write == "ok")
  val acp_never_dispatches_as_cursor = (route == "cursor_acp") implies (dispatches == 0 or input.step_route == "cursor")
  val safe = one_dispatch and refusal_is_inert and admission_iff and dispatch_is_cursor and uncertainty_needs_exposure and publication_needs_clean_dispatch and completed_needs_clean_write and acp_never_dispatches_as_cursor

  // Directed runs for the deterministic witnesses.
  run success_run = init.then(choose_route("cursor")).then(admit(base)).then(expose).then(settle("complete", "ok"))
  run acp_separation_run = init.then(choose_route("cursor_acp")).then(admit(with_kind("step_acp")))
  run grant_mismatch_run = init.then(choose_route("cursor")).then(admit(with_kind("model_mismatch")))
  run duplicate_run = init.then(choose_route("cursor")).then(admit(base)).then(admit(with_kind("consumed")))
  run cancellation_run = init.then(choose_route("cursor")).then(admit(base)).then(expose).then(settle("cancelled", "ok"))
  run expiry_run = init.then(choose_route("cursor")).then(admit(base)).then(expose).then(settle("timeout", "ok"))
  run ambiguous_run = init.then(choose_route("cursor")).then(admit(base)).then(expose).then(settle("transport", "ok")).then(admit(with_kind("consumed")))
  run failed_close_run = init.then(choose_route("cursor")).then(admit(base)).then(expose).then(settle("close_failed", "ok"))
  run partial_write_run = init.then(choose_route("cursor")).then(admit(base)).then(expose).then(settle("complete", "partial"))
  run mixed_run = init.then(choose_route("mixed_cursor_acp"))
}
