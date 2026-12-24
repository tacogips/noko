// Standalone workflow provider selection: parse, bind, refuse, dispatch, cancel, settle and join.
//
// The model states the policy independently of the Odin code. Replay drives the
// production decisions (decide_standalone, standalone_admit and
// standalone_effect_ok) from each recorded input alone and compares decision,
// route, binding, model and dispatch eligibility after every step. The
// lifecycle fields (starts, joins, stopped, published) are not production
// decisions. check.py compares them with the real host events of native noko
// processes. Reasons are names of the model only.
module Select {
  type Input = {
    count: int,        // operator grant rows: 0, 1 or 2 (two selectors)
    route: str,        // the offered route
    launcher: str,     // --grant-launcher, meaningful for the five protocols
    model: str,        // --model
    grant_model: str,  // --grant-model, meaningful for the five protocols
    complete: bool,    // false drops one required option
    paths: str,        // "ok" or "overlap" (scratch inside the working directory)
    nodes: str,        // "same", "none", "later" or "other": agent nodes of the plan against the bound node
    effect: str,       // node of the effect that tries to start: "bound" or "other"
    kind: str          // settlement kind, meaningful for op == "settle"
  }

  var input: Input
  var op: str
  var phase: str       // idle, denied, bound, running, stopped, failed, settled, joined
  var decision: str    // "", admit, deny
  var reason: str
  var route: str
  var model: str
  var starts: int
  var joins: int
  var stopped: bool
  var published: bool
  var dispatch_ok: bool

  pure val PROTOS = Set("pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp")
  pure val ROUTES = PROTOS.union(Set("codex", "agy"))
  pure val SETTLES = Set("ok", "failed", "timeout", "cancelled", "ambiguous", "overflow")
  pure val EFFECTS = Set("bound", "other")
  pure val VARIANTS = Set(
    "ok", "none", "two", "incomplete", "launcher", "model_default", "model_bad", "model_other",
    "model_mismatch", "paths", "nodes_none", "nodes_later", "nodes_other"
  )

  // The finite model domain. Codex and Antigravity take any model their driver
  // syntax allows, so no list exists. A protocol model follows the same kind of
  // rule: Pi needs provider/model, an ACP route takes visible text, and a route's
  // own default sentinel never qualifies.
  pure def model_ok(r: str, m: str): bool =
    if (r == "codex") Set("fake-codex-1", "fake-codex-2", "openai/gpt-4o").contains(m) and m != "openai/gpt-4o"
    else if (r == "agy") Set("vend/fake@1:free[x]", "openai/gpt-4o").contains(m)
    else if (r == "pi-rpc") Set("openai/gpt-4o", "anthropic/claude-x").contains(m)
    else Set("openai/gpt-4o", "anthropic/claude-x", "gpt-4o", "a/b/c").contains(m)

  pure def good_model(r: str): str =
    if (r == "codex") "fake-codex-1"
    else if (r == "agy") "vend/fake@1:free[x]"
    else if (r == "pi-rpc") "openai/gpt-4o"
    else "gpt-4o"

  // A model the route's own syntax refuses.
  pure def other_model(r: str): str =
    if (r == "codex") "fake/codex"
    else if (r == "agy") "fake agy"
    else if (r == "pi-rpc") "gpt-4o"
    else "a b"

  pure def default_sentinel(r: str): str =
    if (r == "pi-rpc") "pi"
    else if (r == "muse-acp") "muse"
    else if (r == "opencode-acp") "opencode"
    else "bad model"

  pure def other_valid_model(r: str): str = if (r == "pi-rpc") "anthropic/claude-x" else "openai/gpt-4o"

  pure def other_route(r: str): str = if (r == "muse-acp") "pi-rpc" else "muse-acp"

  pure def base(r: str): Input = {
    count: 1, route: r, launcher: r, model: good_model(r), grant_model: good_model(r), complete: true,
    paths: "ok", nodes: "same", effect: "bound", kind: "ok"
  }

  pure def with_kind(r: str, k: str): Input =
    if (k == "none") { ...base(r), count: 0 }
    else if (k == "two") { ...base(r), count: 2 }
    else if (k == "incomplete") { ...base(r), complete: false }
    else if (k == "launcher") { ...base(r), launcher: other_route(r) }
    else if (k == "model_default") { ...base(r), model: default_sentinel(r), grant_model: default_sentinel(r) }
    else if (k == "model_bad") { ...base(r), model: "bad model", grant_model: "bad model" }
    else if (k == "model_other") { ...base(r), model: other_model(r), grant_model: other_model(r) }
    else if (k == "model_mismatch") { ...base(r), grant_model: other_valid_model(r) }
    else if (k == "paths") { ...base(r), paths: "overlap" }
    else if (k == "nodes_none") { ...base(r), nodes: "none" }
    else if (k == "nodes_later") { ...base(r), nodes: "later" }
    else if (k == "nodes_other") { ...base(r), nodes: "other" }
    else base(r)

  // The first failing rule names the refusal. Only the denial itself is a
  // production decision. Codex placement is a filesystem rule of the host and
  // the model treats its paths as always acceptable here.
  pure def refusal(i: Input): str =
    if (i.count != 1) "offer_count"
    else if (not(i.complete)) "incomplete"
    else if (PROTOS.contains(i.route) and i.launcher != i.route) "launcher"
    else if (not(model_ok(i.route, i.model))) "model"
    else if (PROTOS.contains(i.route) and i.model != i.grant_model) "model"
    else if (i.paths != "ok" and i.route != "codex") "paths"
    else if (i.nodes == "none") "no_agent"
    else if (i.nodes != "same") "node"
    else ""

  action init = all {
    input' = base("codex"),
    op' = "init",
    phase' = "idle",
    decision' = "",
    reason' = "",
    route' = "",
    model' = "",
    starts' = 0,
    joins' = 0,
    stopped' = false,
    published' = false,
    dispatch_ok' = false
  }

  // Parse and bind happen once. A denial leaves the run inert and offers no other route.
  action parse(i: Input): bool = {
    val why = refusal(i)
    all {
      phase == "idle",
      input' = i,
      op' = "parse",
      decision' = if (why == "") "admit" else "deny",
      reason' = why,
      route' = if (why == "") i.route else "",
      model' = if (why == "") i.model else "",
      phase' = if (why == "") "bound" else "denied",
      starts' = starts,
      joins' = joins,
      stopped' = stopped,
      published' = published,
      dispatch_ok' = false
    }
  }

  // A start needs a live run and an effect on the bound node. A refused start owes no join.
  action dispatch(e: str): bool = {
    val ok = e == "bound"
    all {
      phase == "bound",
      not(stopped),
      input' = { ...input, effect: e },
      op' = "dispatch",
      phase' = if (ok) "running" else "failed",
      starts' = starts + (if (ok) 1 else 0),
      dispatch_ok' = ok,
      decision' = decision,
      reason' = reason,
      route' = route,
      model' = model,
      joins' = joins,
      stopped' = stopped,
      published' = published
    }
  }

  // Cancellation before a start prevents it. During work it only requests the stop.
  action cancel = all {
    phase == "bound" or phase == "running",
    input' = input,
    op' = "cancel",
    stopped' = true,
    phase' = if (phase == "bound") "stopped" else phase,
    decision' = decision,
    reason' = reason,
    route' = route,
    model' = model,
    starts' = starts,
    joins' = joins,
    published' = published,
    dispatch_ok' = dispatch_ok
  }

  // Only a complete outcome of a live run publishes. Everything else is distinct and final.
  action settle(k: str): bool = all {
    phase == "running",
    input' = { ...input, kind: k },
    op' = "settle",
    phase' = "settled",
    published' = ((k == "ok") and not(stopped)),
    decision' = decision,
    reason' = reason,
    route' = route,
    model' = model,
    starts' = starts,
    joins' = joins,
    stopped' = stopped,
    dispatch_ok' = dispatch_ok
  }

  // Every started worker is joined before the run ends. A stop that never started owes none.
  action join = all {
    phase == "settled" or phase == "stopped" or (phase == "running" and stopped),
    input' = input,
    op' = "join",
    phase' = "joined",
    joins' = starts,
    decision' = decision,
    reason' = reason,
    route' = route,
    model' = model,
    starts' = starts,
    stopped' = stopped,
    published' = published,
    dispatch_ok' = dispatch_ok
  }

  action step = {
    nondet r = ROUTES.oneOf()
    nondet k = VARIANTS.oneOf()
    nondet e = EFFECTS.oneOf()
    nondet s = SETTLES.oneOf()
    nondet bias = 0.to(3).oneOf()
    // A quarter of the fresh decisions are the all-clear plan, so every route dispatches often.
    val kk = if (bias == 0) "ok" else k
    any { parse(with_kind(r, kk)), dispatch(e), cancel, settle(s), join }
  }

  val inert_denial = (phase == "denied") implies (starts == 0 and joins == 0 and not(published))
  val one_start = starts <= 1
  val no_start_after_stop = (phase == "stopped") implies (starts == 0)
  val joined_balanced = (phase == "joined") implies (joins == starts)
  val publish_is_clean = published implies (input.kind == "ok" and not(stopped) and starts == 1)
  val effect_identity = (op == "dispatch" and starts == 1) implies (input.effect == "bound" and dispatch_ok)
  val admission_iff = op != "parse" or ((decision == "admit") == (refusal(input) == ""))
  val binding_exact = (decision == "admit") implies (route == input.route and model == input.model)
  val safe = inert_denial and one_start and no_start_after_stop and joined_balanced and publish_is_clean and effect_identity and admission_iff and binding_exact

  // Directed witnesses: each route admits, dispatches, settles and joins.
  run codex_run = init.then(parse(base("codex"))).then(dispatch("bound")).then(settle("ok")).then(join)
  run agy_run = init.then(parse(base("agy"))).then(dispatch("bound")).then(settle("ok")).then(join)
  run pi_run = init.then(parse(base("pi-rpc"))).then(dispatch("bound")).then(settle("ok")).then(join)
  run cursor_run = init.then(parse(base("cursor-acp"))).then(dispatch("bound")).then(settle("ok")).then(join)
  run kiro_run = init.then(parse(base("kiro-acp"))).then(dispatch("bound")).then(settle("ok")).then(join)
  run opencode_run = init.then(parse(base("opencode-acp"))).then(dispatch("bound")).then(settle("ok")).then(join)
  run muse_run = init.then(parse(base("muse-acp"))).then(dispatch("bound")).then(settle("ok")).then(join)

  // One witness per rejection class. Every one is inert.
  run none_run = init.then(parse(with_kind("pi-rpc", "none")))
  run two_run = init.then(parse(with_kind("pi-rpc", "two")))
  run incomplete_run = init.then(parse(with_kind("agy", "incomplete")))
  run launcher_run = init.then(parse(with_kind("kiro-acp", "launcher")))
  run default_model_run = init.then(parse(with_kind("pi-rpc", "model_default")))
  run bad_model_run = init.then(parse(with_kind("cursor-acp", "model_bad")))
  run other_model_run = init.then(parse(with_kind("codex", "model_other")))
  run mismatch_model_run = init.then(parse(with_kind("opencode-acp", "model_mismatch")))
  run paths_run = init.then(parse(with_kind("muse-acp", "paths")))
  run no_agent_run = init.then(parse(with_kind("pi-rpc", "nodes_none")))
  run later_node_run = init.then(parse(with_kind("agy", "nodes_later")))
  run other_node_run = init.then(parse(with_kind("codex", "nodes_other")))

  // Stop races, ambiguity, overflow and a refused start.
  run cancel_before_start_run = init.then(parse(base("kiro-acp"))).then(cancel).then(join)
  run cancel_during_run = init.then(parse(base("codex"))).then(dispatch("bound")).then(cancel).then(settle("cancelled")).then(join)
  run cancel_before_settle_run = init.then(parse(base("agy"))).then(dispatch("bound")).then(cancel).then(join)
  run timeout_run = init.then(parse(base("pi-rpc"))).then(dispatch("bound")).then(settle("timeout")).then(join)
  run ambiguous_run = init.then(parse(base("muse-acp"))).then(dispatch("bound")).then(settle("ambiguous")).then(join)
  run overflow_run = init.then(parse(base("cursor-acp"))).then(dispatch("bound")).then(settle("overflow")).then(join)
  run failed_run = init.then(parse(base("opencode-acp"))).then(dispatch("bound")).then(settle("failed")).then(join)
  run effect_mismatch_run = init.then(parse(base("codex"))).then(dispatch("other"))
}
