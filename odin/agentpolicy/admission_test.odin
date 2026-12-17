package agentpolicy

import "core:testing"
import agent "../../vendor/miko/agent"

@(test)
admission_model_ascii_grammar :: proc(t: ^testing.T) {
 for model in ([3]string{"a", "Z09._:-", "model-1"}) {
  testing.expect(t, valid_model(model))
 }
 for model in ([7]string{"", "-model", ".model", "model/name", "model\x00x", "modelé", "model\xff"}) {
  testing.expect(t, !valid_model(model))
 }
}

// The reviewed grammar defines the first and subsequent bytes separately.
// Check the complete byte alphabet, including invalid UTF-8, at both positions.
@(test)
admission_model_all_byte_positions :: proc(t: ^testing.T) {
 for n in 0..<256 {
  c := byte(n)
  alnum := (n >= 48 && n <= 57) || (n >= 65 && n <= 90) || (n >= 97 && n <= 122)
  suffix := alnum || n == 46 || n == 95 || n == 58 || n == 45
  first := [1]byte{c}
  later := [2]byte{'a', c}
  testing.expect(t, valid_model(string(first[:])) == alnum)
  testing.expect(t, valid_model(string(later[:])) == suffix)
 }
 at_limit: [128]byte
 for &c in at_limit { c = 'a' }
 over_limit: [129]byte
 for &c in over_limit { c = 'a' }
 testing.expect(t, valid_model(string(at_limit[:])))
 testing.expect(t, !valid_model(string(over_limit[:])))
}

@(test)
admission_rejects_missing_fields_and_unknown_tags_first :: proc(t: ^testing.T) {
 base := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "m", prompt = "p", workspace_id = 1, operation = .Turn, output = .Text, permission = .Deny_All}
 // Empty authorities deliberately make a later admission stage fail. Each
 // malformed request must be rejected before vendor and authority checks.
 r := base
 r.vendor = ""
 _, reason := resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.model = ""
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.prompt = ""
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.permission = .Invalid
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.permission = Permission(255)
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.tools = agent.Tool_Policy(255)
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.tools = .WebSearch
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Unsupported_Feature)
}

@(test)
admission_bounds_equal_authority_strings :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 oversized: [65537]u8
 for &byte in oversized { byte = 'x' }
 r.prompt = string(oversized[:])
 // A length mismatch denies before content validation; equal oversized inputs
 // are rejected as invalid before their contents can be compared.
 _, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 p.request = r
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Invalid_Input)
}

@(test)
admission_intersects_authority :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = caps}
 _, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 p.operations = {.Turn, .Invalid}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 p.operations = {.Turn}
 l.outputs = {.Approved, .Invalid}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 l.outputs = {.Approved}
 p.consent = false
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 p.consent = true
 w.outputs = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 w.outputs = {.Approved}
 w.codex_home = "/work/home/nested"
 p.codex_home = w.codex_home
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Invalid_Input)
 r.vendor = "openai"
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Unsupported_Transport)
 r.vendor = "CODEX"
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Unknown_Vendor)
}

@(test)
admission_rejects_each_independent_authority :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 _, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 p.operations = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 p.operations = {.Turn}
 l.operations = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 l.operations = {.Turn}
 w.operations = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 w.operations = {.Turn}
 p.outputs = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 p.outputs = {.Text}
 l.outputs = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
 l.outputs = {.Text}
 w.outputs = {}
 _, reason = resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.Denied)
}

@(test)
admission_rejects_invalid_workspace_and_limits :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 homes := []string{"/work", "/workspace/home", "/work/../home", "/work//home", "/work/home/"}
 for home in homes {
  w.home = home
  p.home = home
  _, reason := resolve(r, p, l, w, caps)
  testing.expect_value(t, reason, Reason.Invalid_Input)
 }
 w.home = "/work/home"
 p.home = w.home
 cases := []Limits{{0, 1, 1, 1}, {1, 0, 1, 1}, {1, 1, 0, 1}, {1, 1, 1, 0}, {300001, 1, 1, 1}, {1, 1048577, 1, 1}, {1, 1, 2, 1}, {1, 1, 1, 4097}}
 for limits in cases {
  _, reason := resolve(r, p, l, w, limits)
  testing.expect_value(t, reason, Reason.Invalid_Input)
 }
}

@(test)
admission_request_tags_and_operation_pairings :: proc(t: ^testing.T) {
 base := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "m", prompt = "p", workspace_id = 1, operation = .Turn, output = .Text, permission = .Deny_All}
 r := base; r.operation = Operation(255)
 _, reason := resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.output = Output_Mode(255)
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.decision = Decision_Provider(255)
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = base; r.decision = .TypeSafe
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r = Request{attempt = base.attempt, vendor = base.vendor, workspace_id = 1, operation = .Decision}
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r.decision = .TypeSafe
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Unsupported_Decision)
 r.decision = .OpenRouter
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Unsupported_Decision)
 r.operation = .Subscription_Fetch
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
 r.decision = .Unspecified
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Unsupported_Fetch)
 r.model = "unexpected"
 _, reason = resolve(r, {}, {}, {}, {})
 testing.expect_value(t, reason, Reason.Invalid_Request)
}

@(test)
admission_rejects_changed_binding :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 _, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 for i in 0..<12 {
  changed := p
  switch i {
  case 0: changed.request.attempt.run += 1
  case 1: changed.request.attempt.generation += 1
  case 2: changed.request.attempt.owner += 1
  case 3: changed.request.attempt.execution += 1
  case 4: changed.request.attempt.step += 1
  case 5: changed.request.attempt.node += 1
  case 6: changed.request.prompt = "jello"
  case 7: changed.launcher_revision += 1
  case 8: changed.workspace_revision += 1
  case 9: changed.executable = "/bin/codex2"
  case 10: changed.home = "/work/Home"
  case 11: changed.codex_home = "/work/Codex"
  }
  _, reason = resolve(r, changed, l, w, caps)
  testing.expect_value(t, reason, Reason.Denied)
 }
}

// Every one of the 14 canonical vendors, across all operations and both
// outputs, against independently built matching authorities. Only
// claude-code (Text) and codex (Text, Approved) may resolve a Turn.
@(test)
admission_all_14_vendors_matrix :: proc(t: ^testing.T) {
 caps := Limits{10000, 4096, 1024, 20}
 vendors := [14]string{"claude-code", "codex", "cursor", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp", "pi-rpc", "antigravity", "cursor-api", "openai", "anthropic", "gemini", "openrouter"}
 for vendor in vendors {
  for output in ([2]Output_Mode{.Text, .Approved}) {
   r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = output, permission = .Deny_All}
   l := Launcher{id = 20, revision = 3, vendor = vendor, model = r.model, executable = "/bin/agent", restricted_profile = true, operations = {.Turn}, outputs = {.Text, .Approved}, ceilings = caps}
   w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text, .Approved}, ceilings = caps}
   if vendor == "codex" { w.codex_home = "/work/codex" }
   p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text, .Approved}, ceilings = caps}
   _, reason := resolve(r, p, l, w, caps)
   want := Reason.Unsupported_Transport
   if vendor == "codex" { want = .None } else if vendor == "claude-code" { want = .None if output == .Text else .Unsupported_Feature }
   testing.expect_value(t, reason, want)
  }
  // Decision and Fetch are rejected for every known vendor, before any
  // transport or authority check.
  d := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, workspace_id = 10, operation = .Decision, decision = .TypeSafe}
  _, reason := resolve(d, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Unsupported_Decision)
  f := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, workspace_id = 10, operation = .Subscription_Fetch}
  _, reason = resolve(f, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Unsupported_Fetch)
 }
 for op in ([3]Operation{.Turn, .Subscription_Fetch, .Decision}) {
  r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "bogus-vendor", workspace_id = 10, operation = op}
  if op == .Turn { r.model = "model-1"; r.prompt = "hello"; r.output = .Text; r.permission = .Deny_All }
  if op == .Decision { r.decision = .OpenRouter }
  _, reason := resolve(r, {}, {}, {}, {})
  testing.expect_value(t, reason, Reason.Unknown_Vendor)
 }
}

// Single-field flips of every authority flag, revision, ID and ceiling, plus
// Turn-only feature/tool rejection, each against an otherwise valid base.
@(test)
admission_single_field_authority_flips :: proc(t: ^testing.T) {
 caps := Limits{10000, 4096, 1024, 20}
 make_base := proc(caps: Limits) -> (Request, Policy, Launcher, Workspace) {
  r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
  l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
  w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
  p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
  return r, p, l, w
 }
 r, p, l, w := make_base(caps)
 _, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 // Launcher/workspace trust flags and zero revisions/IDs.
 for i in 0..<9 {
  rr, pp, ll, ww := make_base(caps)
  switch i {
  case 0: ll.restricted_profile = false
  case 1: ww.isolated = false
  case 2: ww.allow_launch = false
  case 3: ww.allow_read = false
  case 4: pp.revision = 0
  case 5: ll.id = 0
  case 6: ll.revision = 0
  case 7: ww.id = 0
  case 8: ww.revision = 0
  }
  _, reason = resolve(rr, pp, ll, ww, caps)
  testing.expect_value(t, reason, Reason.Denied)
 }
 // Each ceiling independently: below the requested limits, above the
 // absolute maximum, and zero are all Invalid_Input.
 for auth in 0..<3 {
  for bad in 0..<3 {
   rr, pp, ll, ww := make_base(caps)
   bad_limits := caps
   switch bad {
   case 0: bad_limits.events = caps.events - 1
   case 1: bad_limits.deadline_ms = 300001
   case 2: bad_limits.stream_bytes = 0
   }
   switch auth {
   case 0: pp.ceilings = bad_limits
   case 1: ll.ceilings = bad_limits
   case 2: ww.ceilings = bad_limits
   }
   _, reason = resolve(rr, pp, ll, ww, caps)
   testing.expect_value(t, reason, Reason.Invalid_Input)
  }
 }
 // Requested features and non-NoTools policies on Turn are unsupported
 // features even when the host policy copies the same request.
 for i in 0..<3 {
  rr, pp, ll, ww := make_base(caps)
  switch i {
  case 0: rr.features = 1
  case 1: rr.tools = .ShellReadonly
  case 2: rr.tools = .WebSearch
  }
  pp.request = rr
  _, reason = resolve(rr, pp, ll, ww, caps)
  testing.expect_value(t, reason, Reason.Unsupported_Feature)
 }
 // Claude forbids CODEX_HOME even when policy and workspace agree on it.
 {
  rr := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
  ll := Launcher{id = 20, revision = 3, vendor = rr.vendor, model = rr.model, executable = "/bin/claude", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
  ww := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
  pp := Policy{consent = true, revision = 1, request = rr, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = ll.executable, cwd = ww.cwd, home = ww.home, codex_home = ww.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
  _, reason = resolve(rr, pp, ll, ww, caps)
  testing.expect_value(t, reason, Reason.Invalid_Input)
 }
 // Blank prompt is invalid input when every authority copies it.
 {
  rr, pp, ll, ww := make_base(caps)
  rr.prompt = "   "
  pp.request = rr
  _, reason = resolve(rr, pp, ll, ww, caps)
  testing.expect_value(t, reason, Reason.Invalid_Input)
 }
}
