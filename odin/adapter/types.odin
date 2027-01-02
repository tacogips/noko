package adapter

// Public contract of the Noko worker-step adapter (design.md section 4).
//
// Ownership. The caller owns the allocator `a`, the step, launch, limits,
// authorization, driver context, sink and cancel contexts through every call.
// The adapter allocates nothing itself. The only memory a Step_Outcome owns is
// `result_text`, moved out of the Miko outcome. Pair every run_step with
// free_step_outcome using the same allocator.

import pm "../profilemodels"
import "core:mem"
import agent "../../vendor/miko/agent"

Route :: enum u8 {
	Unspecified,
	Claude_Code,
	Codex,
	Antigravity,
	// Local protocol routes. Appended: no earlier value is renumbered.
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	OpenCode_Acp,
	Muse_Acp,
	// The standalone local Cursor CLI driver. Appended: values 0 to 8 are frozen
	// and the Cursor ACP profile above keeps its own value.
	Cursor,
	// Explicitly granted HTTP provider routes. Appended: no earlier value is renumbered.
	Cursor_Api,
	OpenAi,
	Anthropic,
	Gemini,
	OpenRouter,
}

// True exactly for the five HTTP provider routes.
is_http_route :: proc "contextless" (r: Route) -> bool {
	#partial switch r {
	case .Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter:
		return true
	}
	return false
}

// The operator-visible provider ID of each HTTP route; "" for the others.
// The same strings are the Miko vendor identifiers of the HTTP catalog rows.
http_provider_name :: proc "contextless" (r: Route) -> string {
	#partial switch r {
	case .Cursor_Api: return "cursor-api"
	case .OpenAi:     return "openai"
	case .Anthropic:  return "anthropic"
	case .Gemini:     return "gemini"
	case .OpenRouter: return "openrouter"
	}
	return ""
}

// Exact byte match of a provider ID. No alias, case folding or trimming.
parse_http_provider :: proc "contextless" (id: string) -> (Route, bool) {
	for r in ([5]Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}) {
		if http_provider_name(r) == id {
			return r, true
		}
	}
	return .Unspecified, false
}

// The Miko vendor that carries an HTTP route.
http_vendor :: proc "contextless" (r: Route) -> (agent.Vendor, bool) {
	#partial switch r {
	case .Cursor_Api: return .CursorApi, true
	case .OpenAi:     return .OpenAi, true
	case .Anthropic:  return .Anthropic, true
	case .Gemini:     return .Gemini, true
	case .OpenRouter: return .OpenRouter, true
	}
	return .ClaudeCode, false
}

// True exactly for the five local protocol routes.
is_protocol_route :: proc "contextless" (r: Route) -> bool {
	#partial switch r {
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		return true
	}
	return false
}

// The operator-visible profile name of each protocol route; "" for the others.
protocol_profile_name :: proc "contextless" (r: Route) -> string {
	#partial switch r {
	case .Pi_Rpc:       return "pi-rpc"
	case .Cursor_Acp:   return "cursor-acp"
	case .Kiro_Acp:     return "kiro-acp"
	case .OpenCode_Acp: return "opencode-acp"
	case .Muse_Acp:     return "muse-acp"
	}
	return ""
}

// Exact byte match of a profile name. No alias, case folding or trimming.
parse_protocol_profile :: proc "contextless" (id: string) -> (Route, bool) {
	for r in ([5]Route{.Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}) {
		if protocol_profile_name(r) == id {
			return r, true
		}
	}
	return .Unspecified, false
}

Permission :: enum u8 {
	Unspecified,
	Deny_All,
	// The step runs tools at exactly Step.access. Appended.
	Node_Access,
}

Feature :: enum u8 {
	Mcp,
	Web_Search,
	Session_Resume,
	Session_Reuse,
	Output_Schema,
	Images,
	Effort,
	Extra_Arguments,
	Provider_Override,
	Authored_Environment,
}

Auth_State :: enum u8 {
	Fresh,
	In_Flight,
	Spent,
}

Step_Identity :: struct {
	workflow_execution_id, step_id, node_id: string,
	execution_index:                         u32,
}

// Issued by the host for exactly one dispatch. The adapter alone changes `state`.
// Pass it only by pointer. A copy of a Fresh value is a second capability, and
// the adapter cannot detect it (design.md section 5, review R8).
Authorization :: struct {
	identity:   Step_Identity,
	route:      Route,
	permission: Permission, // ceiling granted by the host
	state:      Auth_State,
	// Trusted exact model grant, Antigravity only. Supplied by the host
	// independently of the authored Step.model; empty on every other route.
	model_grant: string,
	// Trusted protocol grant, protocol routes only. Zero on every other route.
	protocol: Protocol_Grant,
	// Trusted Cursor CLI grant, the Cursor route only. Zero on every other route.
	cursor: Cursor_Grant,
	// Trusted HTTP grant, HTTP routes only. Zero on every other route.
	http: Http_Grant,
	// The tool level granted by the host. Zero is Locked. Set only through
	// authorize_access.
	access: agent.Access_Level,
}

// One host grant for the standalone Cursor CLI route: the launcher, the three
// private directories and the single model. All five strings are copies owned by
// the allocator given to authorize_cursor and stay stable until
// free_cursor_authorization. Independent of the authored Step.
Cursor_Grant :: struct {
	executable:  string,
	working_dir: string,
	home:        string,
	tmp_dir:     string,
	model:       string,
	owned:       bool,
}

// Builds a Fresh authorization for one Cursor dispatch. The strings are copied
// with `a`. On failure nothing stays allocated and the value is already Spent.
authorize_cursor :: proc(
	identity: Step_Identity,
	executable, working_dir, home, tmp_dir, model: string,
	a: mem.Allocator,
) -> (
	auth: Authorization,
	ok: bool,
) {
	auth = Authorization{identity = identity, route = .Cursor, permission = .Deny_All, state = .Spent}
	g: Cursor_Grant
	ok_e, ok_w, ok_h, ok_t, ok_m: bool
	g.executable, ok_e = agent.dup_string(executable, a)
	g.working_dir, ok_w = agent.dup_string(working_dir, a)
	g.home, ok_h = agent.dup_string(home, a)
	g.tmp_dir, ok_t = agent.dup_string(tmp_dir, a)
	g.model, ok_m = agent.dup_string(model, a)
	if !(ok_e && ok_w && ok_h && ok_t && ok_m) {
		agent.free_string(g.executable, a)
		agent.free_string(g.working_dir, a)
		agent.free_string(g.home, a)
		agent.free_string(g.tmp_dir, a)
		agent.free_string(g.model, a)
		return auth, false
	}
	g.owned = true
	auth.cursor = g
	auth.state = .Fresh
	return auth, true
}

// Releases the copies of authorize_cursor with the same allocator and zeroes the
// grant. Safe on a value that owns nothing.
free_cursor_authorization :: proc(auth: ^Authorization, a: mem.Allocator) {
	if auth.cursor.owned {
		agent.free_string(auth.cursor.executable, a)
		agent.free_string(auth.cursor.working_dir, a)
		agent.free_string(auth.cursor.home, a)
		agent.free_string(auth.cursor.tmp_dir, a)
		agent.free_string(auth.cursor.model, a)
	}
	auth.cursor = {}
}

// One host grant for an HTTP provider route: the route, its provider ID, the one
// model and the one exact endpoint base it may use. The three strings are copies
// owned by the allocator given to authorize_http. The grant holds no credential.
Http_Grant :: struct {
	route:    Route,
	provider: string,
	model:    string,
	base:     string,
	owned:    bool,
}

// Builds a Fresh authorization for one HTTP dispatch. The grant strings are
// copied with `a`. On any failure nothing stays allocated and the returned value
// is already Spent, so it can never be dispatched.
authorize_http :: proc(
	identity: Step_Identity,
	route: Route,
	provider, model, base: string,
	a: mem.Allocator,
) -> (
	auth: Authorization,
	ok: bool,
) {
	auth = Authorization{identity = identity, route = route, permission = .Deny_All, state = .Spent}
	if !is_http_route(route) {
		return auth, false
	}
	g := Http_Grant{route = route}
	p_ok, m_ok, b_ok: bool
	g.provider, p_ok = agent.dup_string(provider, a)
	g.model, m_ok = agent.dup_string(model, a)
	g.base, b_ok = agent.dup_string(base, a)
	if !(p_ok && m_ok && b_ok) {
		agent.free_string(g.provider, a)
		agent.free_string(g.model, a)
		agent.free_string(g.base, a)
		return auth, false
	}
	g.owned = true
	auth.http = g
	auth.state = .Fresh
	return auth, true
}

// Releases the copies made by authorize_http with the same allocator and zeroes
// the grant. Safe on a value that owns nothing.
free_http_authorization :: proc(auth: ^Authorization, a: mem.Allocator) {
	if auth.http.owned {
		agent.free_string(auth.http.provider, a)
		agent.free_string(auth.http.model, a)
		agent.free_string(auth.http.base, a)
	}
	auth.http = {}
}

// One host grant for a local protocol route: the vendor, the launcher and its
// two private directories, and the single model it may select. All four strings
// are copies owned by the allocator given to authorize_protocol and stay stable
// until free_protocol_authorization. It is independent of Step.route and
// Step.model, which are authored and untrusted.
Protocol_Grant :: struct {
	route:        Route,
	executable:   string,
	working_dir:  string,
	scratch_root: string,
	model:        string,
	owned:        bool,
}

// Builds a Fresh authorization for one protocol dispatch. The grant strings are
// copied with `a`, so later changes to the caller's buffers cannot alter it. On
// any failure nothing stays allocated and the returned value is already Spent,
// so it can never be dispatched.
authorize_protocol :: proc(
	identity: Step_Identity,
	route: Route,
	executable, working_dir, scratch_root, model: string,
	a: mem.Allocator,
) -> (
	auth: Authorization,
	ok: bool,
) {
	auth = Authorization{identity = identity, route = route, permission = .Deny_All, state = .Spent}
	if !is_protocol_route(route) {
		return auth, false
	}
	g := Protocol_Grant{route = route}
	exec_ok, work_ok, scratch_ok, model_ok: bool
	g.executable, exec_ok = agent.dup_string(executable, a)
	g.working_dir, work_ok = agent.dup_string(working_dir, a)
	g.scratch_root, scratch_ok = agent.dup_string(scratch_root, a)
	g.model, model_ok = agent.dup_string(model, a)
	if !(exec_ok && work_ok && scratch_ok && model_ok) {
		agent.free_string(g.executable, a)
		agent.free_string(g.working_dir, a)
		agent.free_string(g.scratch_root, a)
		agent.free_string(g.model, a)
		return auth, false
	}
	g.owned = true
	auth.protocol = g
	auth.state = .Fresh
	return auth, true
}

// Releases the copies made by authorize_protocol with the same allocator and
// zeroes the grant. Safe on a value that owns nothing.
free_protocol_authorization :: proc(auth: ^Authorization, a: mem.Allocator) {
	if auth.protocol.owned {
		agent.free_string(auth.protocol.executable, a)
		agent.free_string(auth.protocol.working_dir, a)
		agent.free_string(auth.protocol.scratch_root, a)
		agent.free_string(auth.protocol.model, a)
	}
	auth.protocol = {}
}

authorize :: proc(identity: Step_Identity, route: Route, permission: Permission) -> Authorization {
	return Authorization{identity = identity, route = route, permission = permission, state = .Fresh}
}

// The Antigravity grant: one exact model ID, Deny_All, one dispatch. The string is
// borrowed and must stay stable until run_antigravity_step returns.
authorize_antigravity :: proc(identity: Step_Identity, model_grant: string) -> Authorization {
	return Authorization{identity = identity, route = .Antigravity, permission = .Deny_All, state = .Fresh, model_grant = model_grant}
}

// Authored, untrusted. Borrowed through return.
Step :: struct {
	identity:      Step_Identity,
	route:         Route,
	permission:    Permission, // must be stated; the zero value is rejected
	effort:        agent.Effort,
	model:         string, // optional
	prompt:        string,
	system_prompt: string, // optional
	tools:         agent.Tool_Policy, // only the zero value .NoTools is accepted
	requested:     bit_set[Feature;u16], // set by the host decoder; must be empty
	// Zero is Locked. permission is Deny_All exactly when this is Locked.
	access:        agent.Access_Level,
}

// Optional one-shot callback. The adapter calls it once, from the stepping
// thread, at the first driver event the machine accepts. That event proves the
// child process runs and the request was accepted. Admission and dispatch never
// call it. A nil proc means no callback.
Start_Sink :: struct {
	ctx:     rawptr,
	started: proc(ctx: rawptr),
}

// Host-owned, trusted. Borrowed through return.
Launch :: struct {
	on_start: Start_Sink,
	trusted_profile: bool, // host acknowledges the Codex workspace and profile
	executable:  string, // absolute path, never a bare name
	working_dir: string, // absolute path
	env:         []agent.Env_Entry, // explicit, nonempty; empty for Antigravity
	// Antigravity only: trusted private directory for Miko's per-turn scratch.
	// Clean absolute, disjoint from working_dir, never defaulted from TMPDIR.
	// Must be empty on every other route.
	scratch_root: string,
	// Cursor CLI only: private HOME and TMPDIR. Empty on every other route.
	home:    string,
	tmp_dir: string,
}

Limits :: struct {
	absolute_deadline_ms: u64, // 0 selects a relative deadline
	clock: Clock,
	deadline_ms:      u64, // 0 selects 1 800 000; valid 1 ..= 86 399 000
	max_result_bytes: u64, // 0 selects 8 388 608; valid 1 ..= 33 554 432
	max_stream_bytes: u64, // 0 selects 33 554 432; valid 1 ..= 67 108 864 and >= 2 * max_result_bytes
	max_events:       u32, // 0 selects 262 144; valid 1 ..= 16 777 216
}

// Monotonic milliseconds. A nil `now_ms` selects the core:time tick clock.
Clock :: struct {
	ctx:    rawptr,
	now_ms: proc(ctx: rawptr) -> u64,
}

DEFAULT_DEADLINE_MS :: 1_800_000
MAX_DEADLINE_MS :: 86_399_000
DEFAULT_RESULT_BYTES :: 8_388_608
MAX_RESULT_BYTES :: 33_554_432
DEFAULT_STREAM_BYTES :: 33_554_432
MAX_STREAM_BYTES :: 67_108_864
DEFAULT_EVENTS :: 262_144
MAX_EVENTS :: 16_777_216

MAX_PROMPT_BYTES :: 1_048_576
MAX_IDENTITY_BYTES :: 256
MAX_MODEL_BYTES :: pm.MAX_BYTES
#assert(MAX_MODEL_BYTES == agent.MODEL_LIMIT)
MAX_EXECUTABLE_BYTES :: 4096
MAX_WORKING_DIR_BYTES :: 1023
MAX_ENV_VALUE_BYTES :: 4096

// Reasons, in the order of design.md section 6. None means completed.
Reason :: enum u8 {
	None,
	Duplicate_Dispatch,
	Authorization_Mismatch,
	Unsupported_Route,
	Permission_Required,
	Permission_Escalation,
	Tools_Unavailable,
	Unsupported_Feature,
	Environment_Not_Allowed,
	Invalid_Driver,
	Invalid_Identity,
	Invalid_Prompt,
	Invalid_Model,
	Invalid_Executable,
	Invalid_Working_Dir,
	Invalid_Environment,
	Invalid_Limits,
	Cancelled,
	Sink_Closed,
	Timed_Out,
	Output_Exceeded,
	Permission_Denied,
	Driver_Rejected,
	Capability_Blocked,
	Process_Failed,
	Transport_Failed,
	Driver_Cancelled,
	Driver_Internal,
	Protocol_Failed,
	Empty_Response,
	Out_Of_Memory,
	Cleanup_Failed,
	Truncated,
	Refused,
	Tool_Stop,
	Unverified,
	Invalid_Result,
	Contract_Violation,
	// The route cannot express the stated access level. Appended.
	Access_Unsupported,
}

Category :: enum u8 {
	None,
	Invalid_Input,
	Policy_Blocked,
	Cancelled,
	Timeout,
	Provider_Error,
	Invalid_Output,
	Internal,
}

Stop_Class :: enum u8 {
	Absent,
	Completed,
	Truncated,
	Refused,
	Tool,
	Unrecognized,
}

Evidence :: enum u8 {
	Admitted,
	Opened,
	Prompt_Ok,
	Closed_Ok,
	Core_Ok,
	Stop_Ok,
	Result_Ok,
	No_Violation,
	No_Cause,
}

ALL_EVIDENCE :: bit_set[Evidence;u16]{
	.Admitted, .Opened, .Prompt_Ok, .Closed_Ok, .Core_Ok, .Stop_Ok, .Result_Ok, .No_Violation, .No_Cause,
}

// late_events and delivered saturate at max(u32) and never wrap (review R7).
Counts :: struct {
	opens, prompts, closes, events: u32,
	late_events, delivered:         u32,
	stream_bytes:                   u64,
}

Cleanup_State :: enum u8 {
	Unnecessary,
	Unobserved,
	Succeeded,
	Failed,
}

// Actual facts of the Miko turn, copied from agent.Outcome before it is freed.
// `captured` is set only by run_step_core after agent.run_turn returned. A zero
// value means no Miko result was observed, so nothing may be read as complete.
// Only codes, counts and flags live here, never text, message or session data.
Miko_Facts :: struct {
	captured:        bool,
	attempts:        u32, // out.attempts as reported by agent.run_turn
	primary:         agent.Error_Kind, // out.err.kind
	close:           agent.Error_Kind, // out.close_error.kind
	primary_unknown: bool, // out.err.unknown_outcome
	close_unknown:   bool, // out.close_error.unknown_outcome
	stop:            Stop_Class, // classified from Miko's own stop reason
	cause:           Stop_Cause, // adapter stop cause, None when no stop was recorded
	published:       bool, // result text and usage were moved into the outcome
}

Stop_Cause :: enum u8 {
	None,
	Host_Cancel,
	Sink_Closed,
	Deadline,
	Output_Limit,
	Event_Limit,
	Permission_Denied,
}

Step_Outcome :: struct {
	miko:            Miko_Facts,
	cleanup:         Cleanup_State,
	cleanup_kind:    agent.Error_Kind,
	cleanup_code:    i64,
	turn_ran:        bool,
	turn_kind:       agent.Error_Kind,
	reason:          Reason, // .None means completed
	category:        Category,
	miko_kind:       agent.Error_Kind, // first Miko error observed, else .None
	code:            i64, // that error's numeric code, else 0
	stop:            Stop_Class,
	unknown_outcome: bool,
	retry_safe:      bool,
	cleanup_failed:  bool,
	turn_completed:  bool,
	result_text:     string, // owned by `a`; empty unless reason == .None
	usage:           agent.Usage, // zero unless reason == .None
	evidence:        bit_set[Evidence;u16],
	counts:          Counts,
	// A tool started during the turn, or may have at a tool level. Such a turn
	// that did not succeed has an unknown outcome.
	tools_ran:       bool,
}

// Releases result_text with the allocator that was given to run_step and zeroes
// the value. A zero value is a no-op.
free_step_outcome :: proc(outcome: ^Step_Outcome, a: mem.Allocator) {
	if len(outcome.result_text) > 0 {
		delete(outcome.result_text, a)
	}
	outcome^ = {}
}

// Exactly "claude-code-agent" selects the Claude Code route.
parse_route :: proc(id: string) -> (Route, bool) {
	if id == "claude-code-agent" {
		return .Claude_Code, true
	}
	if id == "codex-agent" {
		return .Codex, true
	}
	if id == "antigravity-agent" {
		return .Antigravity, true
	}
	return .Unspecified, false
}

reason_category :: proc(r: Reason) -> Category {
	switch r {
	case .None:
		return .None
	case .Duplicate_Dispatch, .Authorization_Mismatch, .Unsupported_Route, .Permission_Required,
	     .Permission_Escalation, .Tools_Unavailable, .Unsupported_Feature, .Environment_Not_Allowed,
	     .Permission_Denied, .Capability_Blocked, .Tool_Stop, .Access_Unsupported:
		return .Policy_Blocked
	case .Invalid_Driver, .Invalid_Identity, .Invalid_Prompt, .Invalid_Model, .Invalid_Executable,
	     .Invalid_Working_Dir, .Invalid_Environment, .Invalid_Limits, .Driver_Rejected:
		return .Invalid_Input
	case .Cancelled, .Sink_Closed:
		return .Cancelled
	case .Timed_Out:
		return .Timeout
	case .Output_Exceeded, .Protocol_Failed, .Empty_Response, .Truncated, .Unverified, .Invalid_Result:
		return .Invalid_Output
	case .Process_Failed, .Transport_Failed, .Driver_Cancelled, .Driver_Internal, .Cleanup_Failed, .Refused:
		return .Provider_Error
	case .Out_Of_Memory, .Contract_Violation:
		return .Internal
	}
	return .Internal
}

// Static literal per reason. No driver message, prompt, environment value, path,
// model name or session id is ever copied into an outcome or a diagnostic.
reason_message :: proc(r: Reason) -> string {
	switch r {
	case .None:                    return "completed"
	case .Duplicate_Dispatch:      return "authorization already used"
	case .Authorization_Mismatch:  return "step does not match its authorization"
	case .Unsupported_Route:       return "route is not supported"
	case .Permission_Required:     return "permission must be stated"
	case .Permission_Escalation:   return "permission exceeds the grant"
	case .Tools_Unavailable:       return "tools are not available"
	case .Unsupported_Feature:     return "requested feature is not supported"
	case .Environment_Not_Allowed: return "environment name is not allowed"
	case .Invalid_Driver:          return "driver callbacks are missing"
	case .Invalid_Identity:        return "step identity is invalid"
	case .Invalid_Prompt:          return "prompt is invalid"
	case .Invalid_Model:           return "model is invalid"
	case .Invalid_Executable:      return "executable is invalid"
	case .Invalid_Working_Dir:     return "working directory is invalid"
	case .Invalid_Environment:     return "environment is invalid"
	case .Invalid_Limits:          return "limits are invalid"
	case .Cancelled:               return "cancelled by the host"
	case .Sink_Closed:             return "event sink closed"
	case .Timed_Out:               return "deadline expired"
	case .Output_Exceeded:         return "output limit exceeded"
	case .Permission_Denied:       return "driver requested a permission"
	case .Driver_Rejected:         return "driver rejected the request"
	case .Capability_Blocked:      return "driver capability blocked"
	case .Process_Failed:          return "agent process failed"
	case .Transport_Failed:        return "agent transport failed"
	case .Driver_Cancelled:        return "driver reported cancellation"
	case .Driver_Internal:         return "driver internal error"
	case .Protocol_Failed:         return "agent protocol failure"
	case .Empty_Response:          return "agent returned no text"
	case .Out_Of_Memory:           return "out of memory"
	case .Cleanup_Failed:          return "session cleanup failed"
	case .Truncated:               return "answer was truncated"
	case .Refused:                 return "agent refused the request"
	case .Tool_Stop:               return "agent stopped for a tool"
	case .Unverified:              return "stop reason is missing or unknown"
	case .Invalid_Result:          return "result text is not valid UTF-8"
	case .Contract_Violation:      return "call order contract violated"
	case .Access_Unsupported:      return "route cannot express the access level"
	}
	return "unknown reason"
}
