// Local protocol routes: admission, dispatch, exposure and settlement of one grant.
//
// The model states the policy independently of the Odin code. Replay drives the
// production adapter decisions (authorize_protocol, plan_protocol, machine_admit
// and acp_flags) from each recorded input alone and compares every observable
// after every step. Reasons use the spelling of adapter.Reason lowercased.
module Route {
  type Input = {
    route: str,        // one of the five profiles, or "claude" (a foreign route)
    grant_route: str,  // the profile the host grant names
    model: str,        // the authored, untrusted Step.model
    grant_model: str,  // the host's allowed model
    permission: str,   // "deny", "unspecified" or "escalate"
    tools: str,        // "none" or "web"
    effort: str,       // "unset", "none" or "medium"
    feature: bool,     // any requested feature, system prompt or trust attestation
    prompt: bool,      // false is a blank prompt
    paths: str,        // "ok", "exe_inside", "exe_relative", "dirs_overlap", "dir_relative"
    env: bool,         // caller environment supplied
    limits: bool,      // false exceeds the deadline bound
    cancelled: bool,   // host cancellation already requested
    fresh: bool,       // false is a grant that was already consumed
    kind: str          // settlement kind, meaningful for op == "settle"
  }

  var input: Input
  var op: str
  var phase: str       // idle, refused, admitted, settled
  var decision: str    // "", admit, refuse
  var reason: str
  var vendor: str
  var driver: str
  var model: str
  var dispatches: int
  var exposed: bool
  var unknown: bool

  pure val PROFILES = Set("pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp")
  pure val ROUTES = PROFILES.union(Set("claude"))
  pure val SETTLES = Set("complete", "transport", "unverified", "timeout", "known_protocol")
  pure val VARIANTS = Set(
    "ok", "perm_unspecified", "perm_escalate", "tools", "effort_none", "effort_medium", "feature", "prompt",
    "model_default", "model_blank", "model_bad", "model_other_route", "model_mismatch", "grant_model_bad",
    "env", "exe_inside", "exe_relative", "dirs_overlap", "dir_relative", "limits", "cancelled", "consumed",
    "foreign_route", "grant_other_route"
  )

  // The name the model_default variant tries. Only an empty name means the
  // provider's default, so the ACP routes get a refused one; pi has no slash.
  pure def default_of(route: str): str =
    if (route == "pi-rpc") "pi"
    else if (route == "opencode-acp" or route == "muse-acp") "a b"
    else ""

  // The concrete models of the finite domain that satisfy each route's rule:
  // Pi needs text on both sides of the first slash, an ACP profile takes any
  // visible text, its own word included.
  pure def model_ok(route: str, m: str): bool =
    if (route == "pi-rpc") Set("openai/gpt-4o", "anthropic/claude-x", "a/b/c", "a//b").contains(m)
    else if (PROFILES.contains(route))
      Set("openai/gpt-4o", "gpt-4o", "a/b/c", "a//b", "pi", "opencode", "muse").contains(m)
    else false

  pure def good_model(route: str): str = if (route == "pi-rpc") "openai/gpt-4o" else "gpt-4o"

  pure def other_route(r: str): str = if (r == "muse-acp") "pi-rpc" else "muse-acp"

  pure def base(r: str): Input = {
    route: r, grant_route: r, model: good_model(r), grant_model: good_model(r), permission: "deny",
    tools: "none", effort: "unset", feature: false, prompt: true, paths: "ok", env: false, limits: true,
    cancelled: false, fresh: true, kind: "complete"
  }

  pure def with_kind(r: str, k: str): Input =
    if (k == "perm_unspecified") { ...base(r), permission: "unspecified" }
    else if (k == "perm_escalate") { ...base(r), permission: "escalate" }
    else if (k == "tools") { ...base(r), tools: "web" }
    else if (k == "effort_none") { ...base(r), effort: "none" }
    else if (k == "effort_medium") { ...base(r), effort: "medium" }
    else if (k == "feature") { ...base(r), feature: true }
    else if (k == "prompt") { ...base(r), prompt: false }
    else if (k == "model_default") { ...base(r), model: default_of(r), grant_model: default_of(r) }
    else if (k == "model_blank") { ...base(r), model: "", grant_model: "" }
    else if (k == "model_bad") { ...base(r), model: "bad model", grant_model: "bad model" }
    else if (k == "model_other_route") {
      ...base(r), model: if (r == "pi-rpc") "gpt-4o" else "a/b/c",
      grant_model: if (r == "pi-rpc") "gpt-4o" else "a/b/c"
    }
    else if (k == "model_mismatch") {
      ...base(r), grant_model: if (r == "pi-rpc") "anthropic/claude-x" else "openai/gpt-4o"
    }
    else if (k == "grant_model_bad") { ...base(r), grant_model: "a b" }
    else if (k == "env") { ...base(r), env: true }
    else if (k == "exe_inside") { ...base(r), paths: "exe_inside" }
    else if (k == "exe_relative") { ...base(r), paths: "exe_relative" }
    else if (k == "dirs_overlap") { ...base(r), paths: "dirs_overlap" }
    else if (k == "dir_relative") { ...base(r), paths: "dir_relative" }
    else if (k == "limits") { ...base(r), limits: false }
    else if (k == "cancelled") { ...base(r), cancelled: true }
    else if (k == "consumed" or k == "reuse") { ...base(r), fresh: false }
    else if (k == "foreign_route") { ...base(r), route: "claude" }
    else if (k == "grant_other_route") { ...base(r), grant_route: other_route(r) }
    else base(r)

  // First failing rule decides, in the order of the production admission.
  pure def refusal(i: Input): str =
    if (not(i.fresh)) "duplicate_dispatch"
    else if (not(PROFILES.contains(i.route)) or i.route != i.grant_route) "authorization_mismatch"
    else if (i.permission == "unspecified") "permission_required"
    else if (i.permission == "escalate") "permission_escalation"
    else if (i.tools != "none") "tools_unavailable"
    else if (i.feature or i.effort != "unset") "unsupported_feature"
    else if (not(i.prompt)) "invalid_prompt"
    else if (not(model_ok(i.route, i.model)) or not(model_ok(i.route, i.grant_model))) "invalid_model"
    else if (i.model != i.grant_model) "authorization_mismatch"
    else if (i.env) "environment_not_allowed"
    else if (i.paths == "exe_inside" or i.paths == "exe_relative") "invalid_executable"
    else if (i.paths != "ok") "invalid_working_dir"
    else if (not(i.limits)) "invalid_limits"
    else if (i.cancelled) "cancelled"
    else ""

  pure def vendor_of(r: str): str =
    if (r == "pi-rpc") "pirpc"
    else if (r == "cursor-acp") "cursoracp"
    else if (r == "kiro-acp") "kiroacp"
    else if (r == "opencode-acp") "opencodeacp"
    else "museacp"

  pure def driver_of(r: str): str = if (r == "pi-rpc") "pi_rpc" else "acp"

  // Uncertainty after a dispatch: only an exposed prompt without a verified end.
  pure def settled_unknown(k: str, ex: bool): bool =
    if (k == "complete" or k == "known_protocol") false else ex

  action init = all {
    input' = base("pi-rpc"),
    op' = "init",
    phase' = "idle",
    decision' = "",
    reason' = "",
    vendor' = "",
    driver' = "",
    model' = "",
    dispatches' = 0,
    exposed' = false,
    unknown' = false
  }

  // A consumed grant can only be refused; a fresh one is decided once.
  action admit(i: Input): bool = {
    val why = refusal(i)
    all {
      phase == "idle" or not(i.fresh),
      input' = i,
      op' = "admit",
      decision' = if (why == "") "admit" else "refuse",
      reason' = why,
      vendor' = if (why == "") vendor_of(i.route) else "",
      driver' = if (why == "") driver_of(i.route) else "",
      model' = if (why == "") i.grant_model else "",
      phase' = if (phase != "idle") phase else if (why == "") "admitted" else "refused",
      dispatches' = dispatches + (if (why == "") 1 else 0),
      exposed' = exposed,
      unknown' = unknown
    }
  }

  // The prompt bytes were written to the peer: from here on the turn may have run.
  action expose = all {
    phase == "admitted",
    not(exposed),
    input' = input,
    op' = "expose",
    exposed' = true,
    phase' = phase,
    decision' = decision,
    reason' = reason,
    vendor' = vendor,
    driver' = driver,
    model' = model,
    dispatches' = dispatches,
    unknown' = unknown
  }

  action settle(k: str): bool = all {
    phase == "admitted",
    k != "complete" or exposed,
    input' = { ...input, kind: k },
    op' = "settle",
    phase' = "settled",
    unknown' = settled_unknown(k, exposed),
    exposed' = exposed,
    decision' = decision,
    reason' = reason,
    vendor' = vendor,
    driver' = driver,
    model' = model,
    dispatches' = dispatches
  }

  action step = {
    nondet r = PROFILES.oneOf()
    nondet k = VARIANTS.oneOf()
    nondet s = SETTLES.oneOf()
    nondet bias = 0.to(3).oneOf()
    // A quarter of the fresh decisions are the all-clear plan, so every route dispatches often.
    val kk = if (phase == "idle") (if (bias == 0) "ok" else k) else "reuse"
    val sk = if (s == "complete" and not(exposed)) "transport" else s
    any { admit(with_kind(r, kk)), expose, settle(sk) }
  }

  // At most one dispatch ever; a refusal and a duplicate dispatch nothing.
  val one_dispatch = dispatches <= 1
  val refusal_is_inert = (phase == "refused") implies (dispatches == 0)
  val admission_iff = op != "admit" or ((decision == "admit") == (refusal(input) == ""))
  val dispatch_matches = (decision == "admit") implies (vendor == vendor_of(input.route) and driver == driver_of(input.route) and model == input.model and input.model == input.grant_model)
  val uncertainty_needs_exposure = unknown implies exposed
  val safe = one_dispatch and refusal_is_inert and admission_iff and dispatch_matches and uncertainty_needs_exposure

  // Directed runs: each profile admits, exposes, settles, and a reuse is refused.
  run pi_run = init.then(admit(base("pi-rpc"))).then(expose).then(settle("complete")).then(admit(with_kind("pi-rpc", "reuse")))
  run cursor_run = init.then(admit(base("cursor-acp"))).then(expose).then(settle("timeout"))
  run kiro_run = init.then(admit(base("kiro-acp"))).then(settle("transport"))
  run opencode_run = init.then(admit(base("opencode-acp"))).then(expose).then(settle("known_protocol"))
  run muse_run = init.then(admit(base("muse-acp"))).then(expose).then(settle("unverified"))
}
