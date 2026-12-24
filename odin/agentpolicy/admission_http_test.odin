package agentpolicy

import "core:testing"
import "../turnprofile"

// Explicit HTTP Turn profile branch of resolve. Each denial changes one field
// of an otherwise passing control.

@(private = "file")
HTTP_IDS :: [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}

@(private = "file")
http_caps :: Limits{10000, 8192, 4096, 20}

@(private = "file")
http_base :: proc(vendor: string, caps: Limits) -> (r: Request, p: Policy, l: Launcher, w: Workspace) {
 base := turnprofile.base_of(turnprofile.profile_of(vendor))
 r = Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
 permit := Http_Permit{true, base}
 l = Launcher{id = 20, revision = 3, vendor = vendor, model = r.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps, http = permit}
 w = Workspace{id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps, http = permit}
 p = Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = caps, http = permit}
 return
}

@(test)
http_resolve_accepts_each_profile_and_issues_once :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  r, p, l, w := http_base(vendor, http_caps)
  route, reason := resolve(r, p, l, w, http_caps)
  testing.expect_value(t, reason, Reason.None)
  testing.expect_value(t, route.request, r)
  g: Grant
  testing.expect_value(t, grant_issue(&g, route, 7), Grant_Result.Ok)
  testing.expect_value(t, g.state, Grant_State.Fresh)
  // The same grant never issues twice. The per-run ledger of the bridge owns
  // the case of another empty grant.
  testing.expect_value(t, grant_issue(&g, route, 8), Grant_Result.Duplicate)
  testing.expect_value(t, g.serial, u64(7))
 }
}

@(test)
http_gemini_alone_refuses_slash_models :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  r, p, l, w := http_base(vendor, http_caps)
  r.model = "vendor/model-1"
  l.model = r.model
  p.request = r
  _, reason := resolve(r, p, l, w, http_caps)
  testing.expect_value(t, reason, Reason.Invalid_Input if vendor == "gemini" else Reason.None)
 }
}

@(test)
http_rejects_each_changed_field :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  Case :: enum {
   Consent, Policy_Revision, Launcher_Id, Launcher_Revision, Workspace_Id, Workspace_Revision, Workspace_Launcher,
   Unrestricted, Not_Isolated, Policy_Request, Launcher_Model, Launcher_Vendor,
   Policy_Permit, Launcher_Permit, Workspace_Permit, Policy_Endpoint, Launcher_Endpoint, Workspace_Endpoint,
   Policy_Op, Launcher_Op, Workspace_Op, Policy_Out, Launcher_Out, Workspace_Out,
   Bad_Policy_Mask, Bad_Launcher_Mask, Bad_Workspace_Mask,
  }
  for c in Case {
   r, p, l, w := http_base(vendor, http_caps)
   switch c {
   case .Consent: p.consent = false
   case .Policy_Revision: p.revision = 0
   case .Launcher_Id: l.id = 21
   case .Launcher_Revision: l.revision = 4
   case .Workspace_Id: w.id = 11
   case .Workspace_Revision: w.revision = 5
   case .Workspace_Launcher: w.launcher_id = 21
   case .Unrestricted: l.restricted_profile = false
   case .Not_Isolated: w.isolated = false
   case .Policy_Request: p.request.prompt = "hellp"
   case .Launcher_Model: l.model = "model-2"
   case .Launcher_Vendor: l.vendor = "openai" if vendor != "openai" else "gemini"
   case .Policy_Permit: p.http.allow = false
   case .Launcher_Permit: l.http.allow = false
   case .Workspace_Permit: w.http.allow = false
   case .Policy_Endpoint: p.http.endpoint = "https://api.cursor.com/v1"
   case .Launcher_Endpoint: l.http.endpoint = ""
   case .Workspace_Endpoint: w.http.endpoint = "https://evil.example/v1"
   case .Policy_Op: p.operations = {}
   case .Launcher_Op: l.operations = {}
   case .Workspace_Op: w.operations = {}
   case .Policy_Out: p.outputs = {}
   case .Launcher_Out: l.outputs = {}
   case .Workspace_Out: w.outputs = {}
   case .Bad_Policy_Mask: p.operations = transmute(Operations)u8(0x12)
   case .Bad_Launcher_Mask: l.outputs = transmute(Outputs)u8(0x16)
   case .Bad_Workspace_Mask: w.operations = transmute(Operations)u8(0x82)
   }
   _, reason := resolve(r, p, l, w, http_caps)
   testing.expectf(t, reason == .Denied, "%s %v got %v", vendor, c, reason)
  }
 }
}

@(test)
http_launch_and_read_bits_confer_no_network :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  r, p, l, w := http_base(vendor, http_caps)
  w.allow_launch = true
  w.allow_read = true
  _, reason := resolve(r, p, l, w, http_caps)
  testing.expect_value(t, reason, Reason.None)
  // Bits alone with no permit anywhere never open the branch to a network request.
  p.http, l.http, w.http = {}, {}, {}
  _, reason = resolve(r, p, l, w, http_caps)
  testing.expect_value(t, reason, Reason.Denied)
 }
}

@(test)
http_rejects_local_fields_and_credentials :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  for field in 0 ..< 8 {
   r, p, l, w := http_base(vendor, http_caps)
   switch field {
   case 0: p.executable = "/bin/agent"
   case 1: l.executable = "/bin/agent"
   case 2: p.cwd = "/work"
   case 3: w.cwd = "/work"
   case 4: p.home = "/work/home"
   case 5: w.home = "/work/home"
   case 6: p.codex_home = "/work/c"
   case 7: w.codex_home = "/work/c"
   }
   _, reason := resolve(r, p, l, w, http_caps)
   testing.expectf(t, reason == .Invalid_Input, "%s field %d got %v", vendor, field, reason)
  }
 }
}

@(test)
http_rejects_bad_request_shape :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  for field in 0 ..< 15 {
   r, p, l, w := http_base(vendor, http_caps)
   want := Reason.Invalid_Input
   switch field {
   case 0: r.output = .Approved; want = .Unsupported_Feature
   case 1: r.tools = .ShellReadonly; want = .Unsupported_Feature
   case 2: r.permission = .Invalid; want = .Invalid_Request
   case 3: r.features = 1; want = .Unsupported_Feature
   case 4: r.endpoint = "https://api.openai.com/v1/"
   case 5: r.endpoint = "http://127.0.0.1:80/v1"
   case 6: r.model = "bad model"
   case 7: r.model = "m:1" if vendor == "gemini" else "m\x01"
   case 8: r.prompt = " \n\t"
   case 9: r.prompt = "a\x00b"
   case 10: r.prompt = "a\xffb"
   case 11: r.model = "a/../b" if vendor == "gemini" else "-m"
   case 12: r.model = "/m" if vendor == "gemini" else "m\xc3\xa9"
   case 13: r.prompt = "\xc2\xa0" // U+00A0 only
   case 14: r.prompt = "\xe3\x80\x80" // U+3000 only
   }
   if field == 4 && vendor == "openai" { r.endpoint = "https://api.openai.com/v1/x" }
   l.model = r.model
   p.request = r
   // A changed endpoint is mirrored into every permit so only the exact base check can refuse it.
   p.http.endpoint, l.http.endpoint, w.http.endpoint = r.endpoint, r.endpoint, r.endpoint
   if field == 0 { l.outputs = {.Text, .Approved}; w.outputs = l.outputs; p.outputs = l.outputs }
   _, reason := resolve(r, p, l, w, http_caps)
   testing.expectf(t, reason == want, "%s field %d got %v", vendor, field, reason)
  }
 }
}

@(test)
http_prompt_and_model_bounds :: proc(t: ^testing.T) {
 caps := Limits{10000, 8192, 4096, 20}
 big := make([]u8, turnprofile.MAX_PROMPT_BYTES + 1)
 defer delete(big)
 for &c in big { c = 'x' }
 for vendor in HTTP_IDS {
  r, p, l, w := http_base(vendor, caps)
  r.prompt = string(big[:turnprofile.MAX_PROMPT_BYTES])
  p.request = r
  _, reason := resolve(r, p, l, w, caps)
  testing.expect_value(t, reason, Reason.None)
  r.prompt = string(big)
  p.request = r
  _, reason = resolve(r, p, l, w, caps)
  testing.expect_value(t, reason, Reason.Invalid_Input)
  // A hostile equal-length policy copy cannot force the comparison.
  r.prompt = string(big[:turnprofile.MAX_PROMPT_BYTES])
  p.request = r
  p.request.prompt = string(big[:turnprofile.MAX_PROMPT_BYTES - 1])
  _, reason = resolve(r, p, l, w, caps)
  testing.expect_value(t, reason, Reason.Denied)
 }
}

@(test)
http_limits_apply_tighter_caps_before_issue :: proc(t: ^testing.T) {
 wide := Limits{300000, 1048576, 65536, 4096}
 for vendor in HTTP_IDS {
  r, p, l, w := http_base(vendor, wide)
  cases := [?]Limits{
   {1000, 65536, 65536, 10}, // result 65536 with stream 65536
   {1000, 1048576, 4097, 10}, // result above the host text ceiling
   {1000, 8191, 4096, 10}, // stream one short of twice the result
   {0, 8192, 4096, 10},
   {300001, 8192, 4096, 10},
   {1000, 8192, 4096, 0},
   {1000, 8192, 0, 10},
  }
  for lim, i in cases {
   route, reason := resolve(r, p, l, w, lim)
   testing.expectf(t, reason == .Invalid_Input, "%s case %d got %v", vendor, i, reason)
   g: Grant
   testing.expect_value(t, grant_issue(&g, route, 1), Grant_Result.Invalid)
   testing.expect_value(t, g.state, Grant_State.Invalid)
  }
  ok := Limits{1000, 8192, 4096, 10}
  _, reason := resolve(r, p, l, w, ok)
  testing.expect_value(t, reason, Reason.None)
 }
}

@(test)
http_limits_each_ceiling_and_plus_one :: proc(t: ^testing.T) {
 lim := Limits{1000, 8192, 4096, 10}
 for vendor in HTTP_IDS {
  for who in 0 ..< 3 {
   for field in 0 ..< 4 {
    r, p, l, w := http_base(vendor, http_caps)
    c := lim
    switch field {
    case 0: c.deadline_ms -= 1
    case 1: c.stream_bytes -= 1
    case 2: c.result_bytes -= 1
    case 3: c.events -= 1
    }
    switch who {
    case 0: p.ceilings = c
    case 1: l.ceilings = c
    case 2: w.ceilings = c
    }
    _, reason := resolve(r, p, l, w, lim)
    testing.expectf(t, reason == .Invalid_Input, "%s who %d field %d got %v", vendor, who, field, reason)
   }
  }
 }
}

// Differential against the pure profile rule. For a grid of limits the branch
// accepts exactly what http_limits_valid and within accept.
@(test)
http_limits_differential :: proc(t: ^testing.T) {
 values_ms := [?]u64{0, 1, 10000, 300000, 300001}
 values_stream := [?]u64{0, 1, 8191, 8192, 65536, 1048576, 1048577}
 values_result := [?]u64{0, 1, 4096, 4097, 65536, 65537}
 values_events := [?]u32{0, 1, 20, 4096, 4097}
 for vendor in ([2]string{"openai", "openrouter"}) {
  wide := Limits{300000, 1048576, 65536, 4096}
  r, p, l, w := http_base(vendor, wide)
  for ms in values_ms {
   for sb in values_stream {
    for rb in values_result {
     for ev in values_events {
      lim := Limits{ms, sb, rb, ev}
      _, reason := resolve(r, p, l, w, lim)
      want := turnprofile.http_limits_valid(profile_limits(lim))
      testing.expectf(t, (reason == .None) == want, "%v got %v", lim, reason)
     }
    }
   }
  }
 }
}

@(test)
http_fabricated_and_copied_routes_fail :: proc(t: ^testing.T) {
 r, p, l, w := http_base("openai", http_caps)
 route, reason := resolve(r, p, l, w, http_caps)
 testing.expect_value(t, reason, Reason.None)
 forged := route
 forged.limits.result_bytes = 5000
 g: Grant
 testing.expect_value(t, grant_issue(&g, forged, 1), Grant_Result.Invalid)
 forged = route
 forged.vendor = .Anthropic
 testing.expect_value(t, grant_issue(&g, forged, 1), Grant_Result.Invalid)
 forged = route
 forged.workspace.http.allow = false
 testing.expect_value(t, grant_issue(&g, forged, 1), Grant_Result.Invalid)
 testing.expect_value(t, grant_issue(&g, route, 0), Grant_Result.Invalid)
 testing.expect_value(t, grant_issue(&g, route, 1), Grant_Result.Ok)
 // A different serial or route cannot reserve the Fresh grant.
 o, op, ol, ow := http_base("gemini", http_caps)
 oroute, why := resolve(o, op, ol, ow, http_caps)
 testing.expect_value(t, why, Reason.None)
 testing.expect_value(t, grant_reserve(&g, oroute, 1), Grant_Result.Stale)
 testing.expect_value(t, grant_reserve(&g, route, 2), Grant_Result.Stale)
 testing.expect_value(t, g.state, Grant_State.Fresh)
 testing.expect_value(t, grant_reserve(&g, route, 1), Grant_Result.Ok)
}

@(test)
http_begin_runs_the_lifecycle :: proc(t: ^testing.T) {
 r, p, l, w := http_base("anthropic", http_caps)
 route, _ := resolve(r, p, l, w, http_caps)
 g: Grant
 s: Lifecycle
 testing.expect_value(t, grant_issue(&g, route, 9), Grant_Result.Ok)
 testing.expect_value(t, grant_begin(&g, &s, route, 9), Grant_Result.Ok)
 testing.expect_value(t, g.state, Grant_State.Held)
 testing.expect_value(t, s.phase, Phase.Held)
}

// Local branches and old HTTP inputs keep their reasons and reject mixed fields.
@(test)
http_fields_are_rejected_by_local_and_old_inputs :: proc(t: ^testing.T) {
 caps := Limits{10000, 4096, 1024, 20}
 for vendor in ([2]string{"claude-code", "codex"}) {
  for field in 0 ..< 4 {
   r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
   l := Launcher{id = 20, revision = 3, vendor = vendor, model = r.model, executable = "/bin/agent", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
   w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
   if vendor == "codex" { w.codex_home = "/work/codex" }
   p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
   _, reason := resolve(r, p, l, w, caps)
   testing.expect_value(t, reason, Reason.None)
   switch field {
   case 0: r.endpoint = "https://api.openai.com/v1"; p.request = r
   case 1: p.http = {true, ""}
   case 2: l.http = {false, "https://api.openai.com/v1"}
   case 3: w.http = {true, "https://api.openai.com/v1"}
   }
   _, reason = resolve(r, p, l, w, caps)
   testing.expectf(t, reason == .Invalid_Request, "%s field %d got %v", vendor, field, reason)
  }
 }
 // An HTTP vendor with no endpoint stays unsupported, with or without permits.
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "openai", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 _, reason := resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Unsupported_Transport)
 _, reason = resolve(r, {http = {true, "x"}}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 // Cursor CLI and ACP stay distinct from the cursor-api profile.
 for vendor in ([2]string{"cursor", "cursor-acp"}) {
  r.vendor = vendor
  r.endpoint = "https://api.cursor.com/v0"
  _, reason = resolve(r, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Invalid_Request)
 }
}

@(test)
http_decision_and_fetch_stay_unsupported :: proc(t: ^testing.T) {
 for vendor in HTTP_IDS {
  base := turnprofile.base_of(turnprofile.profile_of(vendor))
  d := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, workspace_id = 10, operation = .Decision, decision = .TypeSafe}
  _, reason := resolve(d, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Unsupported_Decision)
  f := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, workspace_id = 10, operation = .Subscription_Fetch}
  _, reason = resolve(f, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Unsupported_Fetch)
  // An endpoint on a non-Turn request is malformed.
  d.endpoint = base
  _, reason = resolve(d, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Invalid_Request)
  f.endpoint = base
  _, reason = resolve(f, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Invalid_Request)
 }
}
