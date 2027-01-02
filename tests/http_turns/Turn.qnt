// HTTP provider turns: settlement of one exchange, binding of one grant and the
// rewrite of the adapter reason.
//
// The model restates the decisions independently of the Odin code. Replay
// (tests/http_turns/replay.py) drives the production decisions, which are
// vendor/miko/httpturn settle_step and the pure procedures of odin/httpturns
// policy.odin, from each recorded input alone, and compares every observable
// after every step. Names are the lowercased spelling of the Odin enums.
module Turn {
  type S = {
    phase: str,
    fault: str,
    sends: int,
    head: bool,
    evidence: bool,
    trailer: bool,
    emits: int,
    stopped: bool,
    unknown: bool,
    status: int
  }

  var kind: str          // init, in, settle or bind: which decision the step drove
  var op: str            // settlement input of an "in" step
  var wrote: bool        // the host's possible_write for that input
  var code: int          // numeric status offered with a head
  var s: S               // settlement state after the step
  var sr_reason: str     // adapter reason offered to the settle rewrite
  var sr_latch: str      // first fault offered to it
  var sr_out: str        // the rewritten reason
  var b_route: str       // provider of the binding request, or "claude" (a foreign route)
  var b_grant: str       // provider of the host grant
  var b_model: str       // same, diff or invalid
  var b_endpoint: str    // loopback, public, diff, bad or badport
  var b_mode: str        // loopback or public
  var b_out: str         // the verdict

  pure val INPUTS = Set(
    "admit", "reject", "head", "bad_status", "delta", "usage", "terminal", "trailer", "bad_frame",
    "provider_error", "eof", "fail", "cancel", "expire", "revoke", "sink_stop"
  )
  pure val ROUTES = Set("cursor-api", "openai", "anthropic", "gemini", "openrouter")
  pure val REASONS = Set(
    "none", "transport_failed", "driver_internal", "driver_cancelled", "protocol_failed", "timed_out",
    "permission_denied", "cancelled", "tool_stop", "output_exceeded", "sink_closed", "refused"
  )
  pure val LATCHES = Set(
    "none", "status", "receiver", "cancel", "expired", "connect_timeout", "head_timeout", "idle_timeout",
    "revoked", "other"
  )

  pure val S0: S = {
    phase: "idle", fault: "none", sends: 0, head: false, evidence: false, trailer: false, emits: 0,
    stopped: false, unknown: false, status: 0
  }

  pure def settled(p: str): bool = p == "success" or p == "failed"

  // The first failure is latched. Uncertainty needs a send and a possible write or an accepted head.
  pure def latch_fail(x: S, f: str, w: bool): S =
    { ...x, phase: "failed", fault: f, stopped: true, unknown: x.sends > 0 and (w or x.head) }

  pure def step_in(x: S, i: str, w: bool, c: int): S =
    if (settled(x.phase)) x
    else if (i == "admit") {
      if (x.phase == "idle") { ...x, phase: "sent", sends: 1 } else latch_fail(x,"protocol", w)
    }
    else if (i == "reject") {
      if (x.phase == "idle") latch_fail(x,"admission", w) else latch_fail(x,"protocol", w)
    }
    else if (i == "head") {
      if (x.phase == "sent") { ...x, phase: "body", head: true, status: c } else latch_fail(x,"protocol", w)
    }
    else if (i == "bad_status") {
      // A refusal the provider answered is known, not uncertain.
      if (x.phase == "sent") { ...latch_fail({ ...x, head: true, status: c }, "status", false), unknown: false }
      else latch_fail(x,"protocol", w)
    }
    else if (i == "delta") {
      if (x.phase == "body") { ...x, emits: x.emits + 1 }
      else if (x.phase == "evidence") latch_fail(x,"late", w)
      else latch_fail(x,"protocol", w)
    }
    else if (i == "usage") {
      if (x.phase == "body" or (x.phase == "evidence" and not(x.trailer))) { ...x, emits: x.emits + 1 }
      else if (x.phase == "evidence") latch_fail(x,"late", w)
      else latch_fail(x,"protocol", w)
    }
    else if (i == "terminal") {
      if (x.phase == "body") { ...x, phase: "evidence", evidence: true }
      else if (x.phase == "evidence") latch_fail(x,"duplicate", w)
      else latch_fail(x,"protocol", w)
    }
    else if (i == "trailer") {
      if (x.phase == "evidence" and not(x.trailer)) { ...x, trailer: true }
      else if (x.phase == "evidence") latch_fail(x,"duplicate", w)
      else latch_fail(x,"protocol", w)
    }
    else if (i == "bad_frame") latch_fail(x,"protocol", w)
    else if (i == "provider_error") latch_fail(x,"provider", w)
    else if (i == "eof") {
      if (x.phase == "evidence") { ...x, phase: "success" }
      else if (x.phase == "body" or x.phase == "sent") latch_fail(x,"missing", w)
      else latch_fail(x,"protocol", w)
    }
    else if (i == "fail") latch_fail(x,"transport", w)
    else if (i == "cancel") latch_fail(x,"cancelled", w)
    else if (i == "expire") latch_fail(x,"expired", w)
    else if (i == "revoke") latch_fail(x,"revoked", w)
    else latch_fail(x,"sink", w)

  pure def teardown(r: str): bool =
    r == "transport_failed" or r == "driver_internal" or r == "driver_cancelled" or r == "protocol_failed"

  pure def settle_reason(r: str, l: str): str =
    if (not(teardown(r))) r
    else if (l == "connect_timeout" or l == "head_timeout" or l == "idle_timeout") "timed_out"
    else if (l == "revoked") "permission_denied"
    else r

  // The first failing check decides, in the order of httpturns.check_binding.
  pure def bind_verdict(route: str, grant: str, model: str, endpoint: str, mode: str): str =
    if (not(ROUTES.contains(route))) "unknown_provider"
    else if (grant != route) "provider_mismatch"
    else if (model == "invalid") "model_invalid"
    else if (model == "diff") "model_mismatch"
    else if (endpoint == "diff") "endpoint_mismatch"
    else if (mode == "public") {
      if (endpoint == "public") "public_unavailable" else "endpoint_invalid"
    }
    else {
      if (endpoint == "loopback") "ok" else "endpoint_invalid"
    }

  action init = all {
    kind' = "init",
    op' = "init",
    wrote' = false,
    code' = 0,
    s' = S0,
    sr_reason' = "none",
    sr_latch' = "none",
    sr_out' = "none",
    b_route' = "openai",
    b_grant' = "openai",
    b_model' = "same",
    b_endpoint' = "loopback",
    b_mode' = "loopback",
    b_out' = "ok"
  }

  action act(i: str, w: bool, c: int): bool = all {
    kind' = "in",
    op' = i,
    wrote' = w,
    code' = c,
    s' = step_in(s, i, w, c),
    sr_reason' = sr_reason,
    sr_latch' = sr_latch,
    sr_out' = sr_out,
    b_route' = b_route,
    b_grant' = b_grant,
    b_model' = b_model,
    b_endpoint' = b_endpoint,
    b_mode' = b_mode,
    b_out' = b_out
  }

  action settle_act(r: str, l: str): bool = all {
    kind' = "settle",
    op' = op,
    wrote' = wrote,
    code' = code,
    s' = s,
    sr_reason' = r,
    sr_latch' = l,
    sr_out' = settle_reason(r, l),
    b_route' = b_route,
    b_grant' = b_grant,
    b_model' = b_model,
    b_endpoint' = b_endpoint,
    b_mode' = b_mode,
    b_out' = b_out
  }

  action bind_act(r: str, g: str, m: str, e: str, mode: str): bool = all {
    kind' = "bind",
    op' = op,
    wrote' = wrote,
    code' = code,
    s' = s,
    sr_reason' = sr_reason,
    sr_latch' = sr_latch,
    sr_out' = sr_out,
    b_route' = r,
    b_grant' = g,
    b_model' = m,
    b_endpoint' = e,
    b_mode' = mode,
    b_out' = bind_verdict(r, g, m, e, mode)
  }

  action step = {
    nondet i = INPUTS.oneOf()
    nondet w = Set(false, true).oneOf()
    nondet c = Set(200, 302, 429, 500).oneOf()
    nondet r = REASONS.oneOf()
    nondet l = LATCHES.oneOf()
    nondet route = ROUTES.union(Set("claude")).oneOf()
    nondet grant = ROUTES.oneOf()
    nondet m = Set("same", "diff", "invalid").oneOf()
    nondet e = Set("loopback", "public", "diff", "bad", "badport").oneOf()
    nondet mode = Set("loopback", "public").oneOf()
    nondet pick = 0.to(9).oneOf()
    // Half of the steps drive the exchange, with the happy path often enough to reach success.
    val flow = if (s.phase == "idle") "admit"
      else if (s.phase == "sent") "head"
      else if (s.phase == "body") (if (pick < 4) "delta" else "terminal")
      else if (s.phase == "evidence") "eof"
      else i
    any {
      all { pick < 4, act(if (pick < 2) flow else i, w, c) },
      all { pick >= 4 and pick < 7, settle_act(r, l) },
      all { pick >= 7, bind_act(route, if (pick == 7) route else grant, m, e, mode) }
    }
  }

  // At most one send. Success needs the head, the terminal and exactly one send.
  val one_send = s.sends <= 1
  val success_complete = (s.phase == "success") implies (s.head and s.evidence and s.sends == 1)
  val idle_never_sent = (s.phase == "idle") implies (s.sends == 0)
  val failure_latched = (s.phase == "failed") == (s.fault != "none")
  val failure_stops = (s.phase == "failed") implies s.stopped
  val unknown_needs_send = s.unknown implies s.sends > 0
  val known_status = (s.fault == "status") implies (not(s.unknown) and s.head)
  val settle_is_sound = (kind != "settle") or (sr_out != sr_reason implies (teardown(sr_reason) and (sr_latch == "revoked" or sr_latch == "connect_timeout" or sr_latch == "head_timeout" or sr_latch == "idle_timeout")))
  val public_never_ok = (kind != "bind") or (b_mode != "public" or b_out != "ok")
  val safe = one_send and success_complete and idle_never_sent and failure_latched and failure_stops and unknown_needs_send and known_status and settle_is_sound and public_never_ok

  // Directed runs. Each is replayed through the production decisions.
  run success_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("delta", false, 0)).then(act("usage", false, 0)).then(act("terminal", false, 0)).then(act("eof", false, 0))
  run router_trailer_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("terminal", false, 0)).then(act("trailer", false, 0)).then(act("eof", false, 0))
  run usage_after_terminal_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("terminal", false, 0)).then(act("usage", false, 0)).then(act("eof", false, 0))
  run late_usage_after_trailer_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("terminal", false, 0)).then(act("trailer", false, 0)).then(act("usage", true, 0))
  run denied_reject_run = init.then(act("reject", false, 0)).then(act("admit", false, 0))
  run pre_write_failure_run = init.then(act("admit", false, 0)).then(act("fail", false, 0))
  run post_write_failure_run = init.then(act("admit", false, 0)).then(act("fail", true, 0))
  run known_status_run = init.then(act("admit", false, 0)).then(act("bad_status", true, 429)).then(act("fail", true, 0))
  run missing_head_run = init.then(act("admit", false, 0)).then(act("eof", true, 0))
  run repeated_head_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("head", true, 200))
  run eof_alone_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("eof", true, 0))
  run partial_stream_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("delta", false, 0)).then(act("eof", true, 0))
  run duplicate_terminal_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("terminal", false, 0)).then(act("terminal", true, 0))
  run late_content_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("terminal", false, 0)).then(act("delta", true, 0))
  run provider_error_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("provider_error", true, 0))
  run bad_frame_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("bad_frame", true, 0))
  run second_admit_run = init.then(act("admit", false, 0)).then(act("admit", true, 0))
  run cancel_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("cancel", true, 0))
  run expire_run = init.then(act("admit", false, 0)).then(act("expire", true, 0))
  run revoke_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("delta", false, 0)).then(act("revoke", true, 0))
  run sink_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("sink_stop", true, 0))
  run late_after_failed_run = init.then(act("admit", false, 0)).then(act("fail", true, 0)).then(act("head", false, 200)).then(act("eof", false, 0))
  run late_after_success_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("terminal", false, 0)).then(act("eof", false, 0)).then(act("delta", true, 0))
  run protocol_then_revoke_run = init.then(act("admit", false, 0)).then(act("head", false, 200)).then(act("bad_frame", true, 0)).then(act("revoke", true, 0))
  run settle_rewrite_run = init.then(settle_act("transport_failed", "idle_timeout")).then(settle_act("transport_failed", "revoked")).then(settle_act("protocol_failed", "head_timeout")).then(settle_act("driver_internal", "connect_timeout"))
  run settle_keeps_run = init.then(settle_act("transport_failed", "status")).then(settle_act("cancelled", "revoked")).then(settle_act("tool_stop", "idle_timeout")).then(settle_act("timed_out", "revoked")).then(settle_act("sink_closed", "head_timeout")).then(settle_act("protocol_failed", "receiver"))
  run bind_run = init.then(bind_act("openai", "openai", "same", "loopback", "loopback")).then(bind_act("anthropic", "anthropic", "same", "public", "public")).then(bind_act("gemini", "openai", "same", "loopback", "loopback")).then(bind_act("claude", "openai", "same", "loopback", "loopback")).then(bind_act("openrouter", "openrouter", "diff", "loopback", "loopback")).then(bind_act("cursor-api", "cursor-api", "invalid", "loopback", "loopback")).then(bind_act("openai", "openai", "same", "diff", "loopback")).then(bind_act("openai", "openai", "same", "bad", "loopback")).then(bind_act("openai", "openai", "same", "badport", "loopback")).then(bind_act("openai", "openai", "same", "loopback", "public")).then(bind_act("openai", "openai", "same", "public", "loopback"))
}
