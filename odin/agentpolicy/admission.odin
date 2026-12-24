package agentpolicy

import "core:strings"
import "core:unicode/utf8"
import agent "../../vendor/miko/agent"
import "../turnprofile"

// Route borrows its inputs. Selection alone confers no authority to run.
Decision_Provider :: enum u8 { Unspecified, TypeSafe, OpenRouter }
Permission :: enum u8 { Invalid, Deny_All, Node_Access }
Limits :: struct { deadline_ms, stream_bytes, result_bytes: u64, events: u32 }
// Explicit network permission of one authority. A local launch or read bit never
// stands in for it. The zero value grants nothing.
Http_Permit :: struct { allow: bool, endpoint: string }
Request :: struct {
 attempt: Attempt,
 vendor, model, prompt: string,
 workspace_id: u64,
 operation: Operation,
 output: Output_Mode,
 decision: Decision_Provider,
 tools: agent.Tool_Policy,
 permission: Permission,
 features: u64,
 // Exact public base of an HTTP Turn profile. Empty for every local request.
 endpoint: string,
 // The node's tool level. Zero is Locked. Bound into the policy by p.request == r.
 access: agent.Access_Level,
}
Policy :: struct {
 consent: bool,
 revision: u64,
 request: Request,
 launcher_id, launcher_revision, workspace_revision: u64,
 executable, cwd, home, codex_home: string,
 operations: Operations,
 outputs: Outputs,
 ceilings: Limits,
 http: Http_Permit,
}
Launcher :: struct {
 id, revision: u64,
 vendor, model, executable: string,
 restricted_profile: bool,
 operations: Operations,
 outputs: Outputs,
 ceilings: Limits,
 http: Http_Permit,
}
Workspace :: struct {
 id, revision, launcher_id: u64,
 cwd, home, codex_home: string,
 isolated, allow_launch, allow_read: bool,
 operations: Operations,
 outputs: Outputs,
 ceilings: Limits,
 http: Http_Permit,
}
Route :: struct { request: Request, policy: Policy, launcher: Launcher, workspace: Workspace, limits: Limits, vendor: agent.Vendor }

// The longest deadline of one admitted turn.
TURN_DEADLINE_MS :: 300000

@(private)
valid_limits :: proc(x: Limits) -> bool {
 return x.deadline_ms > 0 && x.deadline_ms <= TURN_DEADLINE_MS && x.stream_bytes > 0 && x.stream_bytes <= 1048576 && x.result_bytes > 0 && x.result_bytes <= 65536 && x.result_bytes <= x.stream_bytes && x.events > 0 && x.events <= 4096
}
@(private)
within :: proc(x, ceiling: Limits) -> bool {
 return x.deadline_ms <= ceiling.deadline_ms && x.stream_bytes <= ceiling.stream_bytes && x.result_bytes <= ceiling.result_bytes && x.events <= ceiling.events
}
@(private)
valid_model :: proc(s: string) -> bool {
 if len(s) < 1 || len(s) > 128 { return false }
 // The grammar is byte-defined ASCII. Inspect bytes directly so malformed
 // UTF-8 and multibyte characters cannot be interpreted as model syntax.
 for i in 0..<len(s) {
  c := s[i]
  alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
  if !alnum && (i == 0 || (c != '.' && c != '_' && c != ':' && c != '-')) { return false }
 }
 return true
}
@(private)
valid_path :: proc(s: string) -> bool {
 if len(s) < 2 || len(s) > 1023 || s[0] != '/' || s[len(s)-1] == '/' || !utf8.valid_string(s) { return false }
 start := 1
 for i in 1 ..< len(s) {
  if s[i] == 0 { return false }
  if s[i] == '/' {
   if i == start || s[start:i] == "." || s[start:i] == ".." { return false }
   start = i + 1
  }
 }
 return s[start:] != "." && s[start:] != ".."
}
@(private)
below :: proc(child, parent: string) -> bool {
 return len(child) > len(parent) + 1 && child[:len(parent)] == parent && child[len(parent)] == '/'
}

// The launch path, home placement and model rule of resolve. A host applies it
// before it opens or creates anything, so the two can never disagree.
launch_inputs_ok :: proc(executable, cwd, home, model: string) -> bool {
 return valid_model(model) && valid_path(executable) && valid_path(cwd) && valid_path(home) && below(home, cwd)
}

// Pure, allocation-free admission. Trusted host storage must keep inputs immutable
// for the lifetime of a route and any grant subsequently bound to it.
resolve :: proc(r: Request, p: Policy, l: Launcher, w: Workspace, limits: Limits) -> (route: Route, reason: Reason) {
 a := r.attempt
 if a.run == 0 || a.generation == 0 || a.owner == 0 || a.execution == 0 || a.step == 0 || a.node == 0 || r.workspace_id == 0 || r.vendor == "" || r.operation < .Turn || r.operation > .Decision || r.decision > .OpenRouter || r.tools > .ShellReadonly || r.permission > .Node_Access || r.access > .DangerFullAccess { return {}, .Invalid_Request }
 if r.operation == .Turn {
  if r.output < .Text || r.output > .Approved || r.decision != .Unspecified || r.model == "" || r.prompt == "" || r.permission == .Invalid { return {}, .Invalid_Request }
 } else if r.endpoint != "" || r.output != .Invalid || r.model != "" || r.prompt != "" || r.permission != .Invalid || r.features != 0 || r.tools != .NoTools || r.access != .Locked || (r.operation == .Decision && r.decision == .Unspecified) || (r.operation == .Subscription_Fetch && r.decision != .Unspecified) { return {}, .Invalid_Request }
 c, why := capabilities(r.vendor)
 if why != .None { return {}, why }
 if r.operation == .Decision { return {}, .Unsupported_Decision }
 if r.operation == .Subscription_Fetch { return {}, .Unsupported_Fetch }
 // An explicit endpoint selects the HTTP branch, before any local executable
 // check. Local branches and HTTP vendors without an endpoint reject every
 // HTTP field, so old inputs keep their reasons.
 if c.transport == .HTTP && r.endpoint != "" { return resolve_http(r, p, l, w, limits, c.vendor) }
 if r.endpoint != "" || !permit_unset(p.http) || !permit_unset(l.http) || !permit_unset(w.http) { return {}, .Invalid_Request }
 if .Turn not_in c.operations { return {}, .Unsupported_Transport }
 // A tool level is admitted only as an exact pair and only for Claude Code.
 locked := r.permission == .Deny_All && r.access == .Locked
 tool_level := r.permission == .Node_Access && r.access != .Locked && c.vendor == .ClaudeCode
 if r.output not_in c.outputs || r.tools != .NoTools || !(locked || tool_level) || r.features != 0 { return {}, .Unsupported_Feature }
 // Bound every string equality before comparing its contents.  Authorities are
 // supplied independently, so a hostile equal-length value must not force an
 // unbounded comparison even when it will eventually be rejected.
 if len(p.request.vendor) != len(r.vendor) || len(p.request.model) != len(r.model) || len(p.request.prompt) != len(r.prompt) || len(l.vendor) != len(r.vendor) || len(l.model) != len(r.model) || len(p.executable) != len(l.executable) || len(p.cwd) != len(w.cwd) || len(p.home) != len(w.home) || len(p.codex_home) != len(w.codex_home) { return {}, .Denied }
 if len(r.model) > 128 || len(r.prompt) > 65536 || len(l.executable) > 1023 || len(w.cwd) > 1023 || len(w.home) > 1023 || len(w.codex_home) > 1023 { return {}, .Invalid_Input }
 // Authority masks are closed sets, including when the requested bit is set.
 valid_ops := Operations{.Turn, .Subscription_Fetch, .Decision}
 valid_outputs := Outputs{.Text, .Approved}
 if p.operations - valid_ops != {} || l.operations - valid_ops != {} || w.operations - valid_ops != {} || p.outputs - valid_outputs != {} || l.outputs - valid_outputs != {} || w.outputs - valid_outputs != {} { return {}, .Denied }
 if !p.consent || p.revision == 0 || l.id == 0 || l.revision == 0 || w.id == 0 || w.revision == 0 || p.request != r || p.launcher_id != l.id || p.launcher_revision != l.revision || p.workspace_revision != w.revision || w.id != r.workspace_id || w.launcher_id != l.id || l.vendor != r.vendor || l.model != r.model || !l.restricted_profile || !w.isolated || !w.allow_launch || !w.allow_read || r.operation not_in p.operations || r.operation not_in l.operations || r.operation not_in w.operations || r.output not_in p.outputs || r.output not_in l.outputs || r.output not_in w.outputs || p.executable != l.executable || p.cwd != w.cwd || p.home != w.home || p.codex_home != w.codex_home { return {}, .Denied }
 if len(r.prompt) < 1 || len(r.prompt) > 65536 || !utf8.valid_string(r.prompt) || strings.contains(r.prompt, "\x00") || len(strings.trim_space(r.prompt)) == 0 || !launch_inputs_ok(l.executable, w.cwd, w.home, r.model) || !valid_limits(limits) || !valid_limits(p.ceilings) || !valid_limits(l.ceilings) || !valid_limits(w.ceilings) || !within(limits, p.ceilings) || !within(limits, l.ceilings) || !within(limits, w.ceilings) { return {}, .Invalid_Input }
 if c.vendor == .Codex {
  if !valid_path(w.codex_home) || !below(w.codex_home, w.cwd) || w.codex_home == w.home || below(w.codex_home, w.home) || below(w.home, w.codex_home) { return {}, .Invalid_Input }
 } else if w.codex_home != "" { return {}, .Invalid_Input }
 return {r, p, l, w, limits, c.vendor}, .None
}

@(private)
permit_unset :: proc(h: Http_Permit) -> bool {
 return !h.allow && len(h.endpoint) == 0
}
@(private)
profile_limits :: proc(x: Limits) -> turnprofile.Limits {
 return {x.deadline_ms, x.stream_bytes, x.result_bytes, x.events}
}
@(private)
permit_matches :: proc(h: Http_Permit, endpoint: string) -> bool {
 return h.allow && h.endpoint == endpoint
}

// The HTTP Turn profile branch. Callers hold a known HTTP vendor and an explicit
// endpoint. The shape checks mirror the local branch order. Every string is
// length bounded before its contents are compared. All values of this branch are
// pure data, so no executable, home, cwd or credential is ever read.
@(private)
resolve_http :: proc(r: Request, p: Policy, l: Launcher, w: Workspace, limits: Limits, vendor: agent.Vendor) -> (route: Route, reason: Reason) {
 profile := turnprofile.profile_of(r.vendor)
 if profile == .None { return {}, .Unsupported_Transport }
 if r.output != .Text || r.tools != .NoTools || r.permission != .Deny_All || r.access != .Locked || r.features != 0 { return {}, .Unsupported_Feature }
 if len(p.request.vendor) != len(r.vendor) || len(p.request.model) != len(r.model) || len(p.request.prompt) != len(r.prompt) || len(p.request.endpoint) != len(r.endpoint) || len(l.vendor) != len(r.vendor) || len(l.model) != len(r.model) || len(p.http.endpoint) != len(r.endpoint) || len(l.http.endpoint) != len(r.endpoint) || len(w.http.endpoint) != len(r.endpoint) { return {}, .Denied }
 if len(r.model) > turnprofile.MAX_MODEL_BYTES || len(r.prompt) > turnprofile.MAX_PROMPT_BYTES || len(r.endpoint) > turnprofile.MAX_ENDPOINT_BYTES { return {}, .Invalid_Input }
 valid_ops := Operations{.Turn, .Subscription_Fetch, .Decision}
 valid_outputs := Outputs{.Text, .Approved}
 if p.operations - valid_ops != {} || l.operations - valid_ops != {} || w.operations - valid_ops != {} || p.outputs - valid_outputs != {} || l.outputs - valid_outputs != {} || w.outputs - valid_outputs != {} { return {}, .Denied }
 if !p.consent || p.revision == 0 || l.id == 0 || l.revision == 0 || w.id == 0 || w.revision == 0 || p.request != r || p.launcher_id != l.id || p.launcher_revision != l.revision || p.workspace_revision != w.revision || w.id != r.workspace_id || w.launcher_id != l.id || l.vendor != r.vendor || l.model != r.model || !l.restricted_profile || !w.isolated { return {}, .Denied }
 // Network permission is explicit and per authority. Launch and read bits are
 // not consulted.
 if !permit_matches(p.http, r.endpoint) || !permit_matches(l.http, r.endpoint) || !permit_matches(w.http, r.endpoint) { return {}, .Denied }
 if r.operation not_in p.operations || r.operation not_in l.operations || r.operation not_in w.operations || r.output not_in p.outputs || r.output not_in l.outputs || r.output not_in w.outputs { return {}, .Denied }
 if len(p.executable) != 0 || len(p.cwd) != 0 || len(p.home) != 0 || len(p.codex_home) != 0 || len(l.executable) != 0 || len(w.cwd) != 0 || len(w.home) != 0 || len(w.codex_home) != 0 { return {}, .Invalid_Input }
 if r.endpoint != turnprofile.base_of(profile) || !turnprofile.model_valid(profile, r.model) || !turnprofile.prompt_shape_valid(r.prompt) || !utf8.valid_string(r.prompt) || len(strings.trim_space(r.prompt)) == 0 { return {}, .Invalid_Input }
 lim := profile_limits(limits)
 if !turnprofile.http_limits_valid(lim) || !turnprofile.limits_valid(profile_limits(p.ceilings)) || !turnprofile.limits_valid(profile_limits(l.ceilings)) || !turnprofile.limits_valid(profile_limits(w.ceilings)) || !turnprofile.within(lim, profile_limits(p.ceilings)) || !turnprofile.within(lim, profile_limits(l.ceilings)) || !turnprofile.within(lim, profile_limits(w.ceilings)) { return {}, .Invalid_Input }
 return {r, p, l, w, limits, vendor}, .None
}
