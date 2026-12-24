package adapter

// Pure admission (design.md section 5) and the fixed plan handed to Miko.
//
// Nothing here allocates, performs I/O, calls a driver or touches a sink. The
// only callback is the host cancel poll of check 18. Checks 1 and 2 (single use
// of the authorization) belong to machine_admit.

import "core:strings"
import "core:unicode/utf8"
import agent "../../vendor/miko/agent"

// Limits after defaults. Valid only when resolve_limits returned ok.
Resolved_Limits :: struct {
	deadline_ms:      u64,
	max_result_bytes: u64,
	max_stream_bytes: u64,
	max_events:       u32,
}

resolve_limits :: proc(l: Limits) -> (r: Resolved_Limits, ok: bool) {
	r = Resolved_Limits{l.deadline_ms, l.max_result_bytes, l.max_stream_bytes, l.max_events}
	if r.deadline_ms == 0 {
		r.deadline_ms = DEFAULT_DEADLINE_MS
	}
	if r.max_result_bytes == 0 {
		r.max_result_bytes = DEFAULT_RESULT_BYTES
	}
	if r.max_stream_bytes == 0 {
		r.max_stream_bytes = DEFAULT_STREAM_BYTES
	}
	if r.max_events == 0 {
		r.max_events = DEFAULT_EVENTS
	}
	if r.deadline_ms > MAX_DEADLINE_MS ||
	   r.max_result_bytes > MAX_RESULT_BYTES ||
	   r.max_stream_bytes > MAX_STREAM_BYTES ||
	   r.max_events > MAX_EVENTS {
		return r, false
	}
	// Review R4: the final ResponseSnapshot is charged again, so a result within
	// its own cap must never be refused by double counting alone.
	if r.max_stream_bytes < 2 * r.max_result_bytes {
		return r, false
	}
	return r, true
}

@(private)
has_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

@(private)
identity_text_valid :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_IDENTITY_BYTES || !utf8.valid_string(s) {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7F {
			return false
		}
	}
	return true
}

identity_valid :: proc(id: Step_Identity) -> bool {
	if id.execution_index < 1 {
		return false
	}
	if !identity_text_valid(id.workflow_execution_id) || !identity_text_valid(id.step_id) {
		return false
	}
	return identity_text_valid(id.node_id)
}

// Prompt nonblank under Miko's ASCII is_blank and the Claude driver's Unicode
// trim_space (both allocation free), valid UTF-8, no NUL, bounded size.
prompt_valid :: proc(prompt, system_prompt: string) -> bool {
	if len(prompt) > MAX_PROMPT_BYTES || len(system_prompt) > MAX_PROMPT_BYTES - len(prompt) {
		return false
	}
	if !utf8.valid_string(prompt) || !utf8.valid_string(system_prompt) {
		return false
	}
	if has_nul(prompt) || has_nul(system_prompt) {
		return false
	}
	return len(strings.trim_space(prompt)) > 0
}

model_valid :: proc(s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	if len(s) > MAX_MODEL_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		alnum := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		if i == 0 {
			if !alnum {
				return false
			}
		} else if !(alnum || ch == '.' || ch == '_' || ch == ':' || ch == '-') {
			return false
		}
	}
	return true
}

// Codex requires an explicit model; Claude continues to allow the empty default.
codex_model_valid :: proc(s: string) -> bool {
	return len(s) > 0 && model_valid(s)
}

// Model grammar of the five protocol routes: nonempty, at most MAX_MODEL_BYTES,
// components that start with an ASCII alphanumeric and continue with
// alphanumerics or . _ - :, joined by slashes. Pi needs exactly one slash, an
// ACP profile at most one. The defaults "pi", "muse" and "opencode" are refused
// everywhere, so a concrete choice is always required.
protocol_model_valid :: proc(route: Route, s: string) -> bool {
	if !is_protocol_route(route) || len(s) == 0 || len(s) > MAX_MODEL_BYTES {
		return false
	}
	if s == "pi" || s == "muse" || s == "opencode" {
		return false
	}
	slashes := 0
	component_start := true
	for i in 0 ..< len(s) {
		ch := s[i]
		alnum := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		if ch == '/' {
			if component_start {
				return false
			}
			slashes += 1
			component_start = true
			continue
		}
		if component_start {
			if !alnum {
				return false
			}
			component_start = false
		} else if !(alnum || ch == '.' || ch == '_' || ch == '-' || ch == ':') {
			return false
		}
	}
	if component_start {
		return false
	}
	if route == .Pi_Rpc {
		return slashes == 1
	}
	return slashes <= 1
}

// Model grammar of the Cursor CLI route: 1 to 128 ASCII bytes, alphanumeric
// first, then alphanumerics or . _ -. No colon, slash, space or default.
cursor_model_valid :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_MODEL_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		alnum := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		if i == 0 {
			if !alnum {
				return false
			}
		} else if !(alnum || ch == '.' || ch == '_' || ch == '-') {
			return false
		}
	}
	return true
}

// Pure path rule of a Cursor grant: four clean absolute paths under 1024 bytes,
// the three directories pairwise disjoint and the launcher outside all of them.
cursor_paths_clean :: proc(executable, working_dir, home, tmp_dir: string) -> bool {
	if !clean_abs(executable, MAX_WORKING_DIR_BYTES) || !clean_abs(working_dir, MAX_WORKING_DIR_BYTES) ||
	   !clean_abs(home, MAX_WORKING_DIR_BYTES) || !clean_abs(tmp_dir, MAX_WORKING_DIR_BYTES) {
		return false
	}
	if !paths_disjoint(working_dir, home) || !paths_disjoint(working_dir, tmp_dir) || !paths_disjoint(home, tmp_dir) {
		return false
	}
	for dir in ([3]string{working_dir, home, tmp_dir}) {
		if executable == dir || path_within(executable, dir) {
			return false
		}
	}
	return true
}

// The entry point that owns one run. Its wrapper selects exactly one value. The
// Route is only the requested target and never supplies entry authority.
@(private)
Entry :: enum u8 {
	Plain,
	Antigravity,
	Protocol,
	Cursor,
	HTTP,
}

// Claude and Codex keep their rules on every known entry. Every other route needs
// its own entry. An unknown entry or route is never eligible.
@(private)
entry_eligible :: proc "contextless" (entry: Entry, route: Route) -> bool {
	switch entry {
	case .Plain, .Antigravity, .Protocol, .Cursor, .HTTP:
	case:
		return false
	}
	if route == .Claude_Code || route == .Codex {
		return true
	}
	if route == .Antigravity {
		return entry == .Antigravity
	}
	if is_protocol_route(route) {
		return entry == .Protocol
	}
	if route == .Cursor {
		return entry == .Cursor
	}
	if is_http_route(route) {
		return entry == .HTTP
	}
	return false
}

// The permission and tool checks shared by every route, in this order.
@(private)
permission_reason :: proc(step: Step, auth: ^Authorization) -> Reason {
	if step.permission == .Unspecified || auth.permission == .Unspecified {
		return .Permission_Required
	}
	// Permission and level agree on both sides, and Deny_All means Locked.
	if step.permission != auth.permission || step.access != auth.access ||
	   (step.permission == .Deny_All) != (step.access == .Locked) ||
	   (step.permission != .Deny_All && step.permission != .Node_Access) {
		return .Permission_Escalation
	}
	if !access_supported(step.route, step.access) && step.access != .Locked {
		return .Access_Unsupported
	}
	if step.tools != .NoTools {
		return .Tools_Unavailable
	}
	return .None
}

// The last checks of every route. Invalid limits win over cancellation, and the
// caller's cancel poll runs only when everything else passed.
@(private)
final_reason :: proc(limits: Limits, cancel: agent.Cancel) -> Reason {
	if _, limits_ok := resolve_limits(limits); !limits_ok {
		return .Invalid_Limits
	}
	if cancel.requested != nil && cancel.requested(cancel.ctx) {
		return .Cancelled
	}
	return .None
}

// Admission of the Cursor CLI route. Pure, first failure decides. Everything the
// child may see comes from the grant. The Step must agree with it byte for byte.
@(private)
cursor_reason :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
) -> Reason {
	g := auth.cursor
	if !g.owned || auth.model_grant != "" || auth.protocol != (Protocol_Grant{}) || auth.http != (Http_Grant{}) {
		return .Authorization_Mismatch
	}
	if reason := permission_reason(step, auth); reason != .None {
		return reason
	}
	if step.requested != {} || step.effort != .Unset || step.system_prompt != "" || !launch.trusted_profile ||
	   launch.scratch_root != "" {
		return .Unsupported_Feature
	}
	if !prompt_valid(step.prompt, "") {
		return .Invalid_Prompt
	}
	if !cursor_model_valid(step.model) || !cursor_model_valid(g.model) {
		return .Invalid_Model
	}
	if step.model != g.model {
		return .Authorization_Mismatch
	}
	if launch.executable != g.executable || launch.working_dir != g.working_dir || launch.home != g.home ||
	   launch.tmp_dir != g.tmp_dir {
		return .Authorization_Mismatch
	}
	if len(launch.env) != 0 {
		return .Environment_Not_Allowed
	}
	if !cursor_paths_clean(g.executable, g.working_dir, g.home, g.tmp_dir) {
		return .Invalid_Working_Dir
	}
	return final_reason(limits, cancel)
}

// Admission of a protocol route, checks in order, first failure decides. Pure:
// no allocation, no I/O, no driver call. Everything the child may see or do
// comes from the grant; the Step only has to agree with it byte for byte.
@(private)
protocol_reason :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
) -> Reason {
	g := auth.protocol
	if !g.owned || g.route != step.route || auth.model_grant != "" || auth.cursor != (Cursor_Grant{}) ||
	   auth.http != (Http_Grant{}) {
		return .Authorization_Mismatch
	}
	if reason := permission_reason(step, auth); reason != .None {
		return reason
	}
	// No effort of any kind (none included), system prompt, trust attestation or
	// feature request exists on these routes.
	if step.requested != {} || step.effort != .Unset || step.system_prompt != "" || launch.trusted_profile ||
	   launch.home != "" || launch.tmp_dir != "" {
		return .Unsupported_Feature
	}
	if !prompt_valid(step.prompt, "") {
		return .Invalid_Prompt
	}
	if !protocol_model_valid(step.route, step.model) || !protocol_model_valid(step.route, g.model) {
		return .Invalid_Model
	}
	if step.model != g.model {
		return .Authorization_Mismatch
	}
	if launch.executable != g.executable || launch.working_dir != g.working_dir || launch.scratch_root != g.scratch_root {
		return .Authorization_Mismatch
	}
	if len(launch.env) != 0 {
		return .Environment_Not_Allowed
	}
	if !clean_abs(g.executable, MAX_WORKING_DIR_BYTES) || g.executable == g.working_dir || g.executable == g.scratch_root ||
	   path_within(g.executable, g.working_dir) || path_within(g.executable, g.scratch_root) {
		return .Invalid_Executable
	}
	if !clean_abs(g.working_dir, MAX_WORKING_DIR_BYTES) || !clean_abs(g.scratch_root, MAX_WORKING_DIR_BYTES) ||
	   !paths_disjoint(g.scratch_root, g.working_dir) {
		return .Invalid_Working_Dir
	}
	return final_reason(limits, cancel)
}

// Pure path rule of a protocol grant: three clean bounded absolute paths, the
// two directories disjoint and the launcher outside both.
protocol_paths_clean :: proc(executable, working_dir, scratch_root: string) -> bool {
	return clean_abs(executable, MAX_WORKING_DIR_BYTES) && clean_abs(working_dir, MAX_WORKING_DIR_BYTES) &&
	       clean_abs(scratch_root, MAX_WORKING_DIR_BYTES) && paths_disjoint(working_dir, scratch_root) &&
	       executable != working_dir && executable != scratch_root &&
	       !path_within(executable, working_dir) && !path_within(executable, scratch_root)
}

// Model grammar of the five HTTP routes: nonempty, at most MAX_MODEL_BYTES,
// segments of ASCII letters, digits, dot, underscore or hyphen, never empty and
// never "." or "..". Slash separates segments on OpenRouter only. The segment
// rule matches the one Miko applies before it builds a request target.
http_model_valid :: proc "contextless" (route: Route, s: string) -> bool {
	if !is_http_route(route) || len(s) == 0 || len(s) > MAX_MODEL_BYTES {
		return false
	}
	seg_start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			if i < len(s) && route != .OpenRouter {
				return false
			}
			seg := s[seg_start:i]
			if len(seg) == 0 || seg == "." || seg == ".." {
				return false
			}
			seg_start = i + 1
			continue
		}
		ch := s[i]
		ok := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '.' || ch == '_' || ch == '-'
		if !ok {
			return false
		}
	}
	return true
}

// Admission of an HTTP route, checks in order, first failure decides. Pure: no
// allocation, no I/O, no driver call. The provider, model and endpoint come from
// the grant. The Step only has to agree with it byte for byte, and an HTTP turn
// carries no launcher, directory, environment, tool, effort or feature.
@(private)
http_reason :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
) -> Reason {
	g := auth.http
	if !g.owned || g.route != step.route || auth.model_grant != "" || auth.protocol != (Protocol_Grant{}) ||
	   auth.cursor != (Cursor_Grant{}) || g.provider != http_provider_name(step.route) || len(g.base) == 0 {
		return .Authorization_Mismatch
	}
	if reason := permission_reason(step, auth); reason != .None {
		return reason
	}
	if step.requested != {} || step.effort != .Unset || step.system_prompt != "" || launch.trusted_profile ||
	   launch.executable != "" || launch.working_dir != "" || launch.scratch_root != "" ||
	   launch.home != "" || launch.tmp_dir != "" {
		return .Unsupported_Feature
	}
	if len(launch.env) != 0 {
		return .Environment_Not_Allowed
	}
	if !prompt_valid(step.prompt, "") {
		return .Invalid_Prompt
	}
	if !http_model_valid(step.route, step.model) || !http_model_valid(step.route, g.model) {
		return .Invalid_Model
	}
	if step.model != g.model {
		return .Authorization_Mismatch
	}
	return final_reason(limits, cancel)
}

// Which Miko driver carries a protocol route.
Protocol_Driver :: enum u8 {
	None,
	Pi_Rpc,
	Acp,
}

// The pure decision the real entry acts on: admission plus the one dispatch it
// selects. A refusal carries no vendor, no driver and no model, so a refused
// plan can never launch anything.
Protocol_Plan :: struct {
	reason: Reason,
	vendor: agent.Vendor,
	driver: Protocol_Driver,
	model:  string, // the exact grant model, "" when refused
}

// Exhaustive over the five protocol routes; every other value is ok == false.
protocol_vendor :: proc "contextless" (r: Route) -> (agent.Vendor, Protocol_Driver, bool) {
	#partial switch r {
	case .Pi_Rpc:       return .PiRpc, .Pi_Rpc, true
	case .Cursor_Acp:   return .CursorAcp, .Acp, true
	case .Kiro_Acp:     return .KiroAcp, .Acp, true
	case .OpenCode_Acp: return .OpenCodeAcp, .Acp, true
	case .Muse_Acp:     return .MuseAcp, .Acp, true
	}
	return .ClaudeCode, .None, false
}

plan_protocol :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
) -> Protocol_Plan {
	reason := protocol_reason(step, auth, launch, limits, cancel)
	vendor, driver, ok := protocol_vendor(step.route)
	if reason == .None && !ok {
		reason = .Unsupported_Route
	}
	if reason != .None {
		return Protocol_Plan{reason = reason}
	}
	return Protocol_Plan{vendor = vendor, driver = driver, model = auth.protocol.model}
}

@(private)
path_valid :: proc(s: string, limit: int) -> bool {
	if len(s) < 1 || len(s) > limit || s[0] != '/' {
		return false
	}
	return utf8.valid_string(s) && !has_nul(s)
}

// Clean absolute path: no empty, "." or ".." segment, no trailing slash, no control byte.
@(private)
clean_abs :: proc(s: string, limit: int) -> bool {
	if !path_valid(s, limit) || len(s) < 2 {
		return false
	}
	start := 1
	for i in 1 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			seg := s[start:i]
			if seg == "" || seg == "." || seg == ".." {
				return false
			}
			start = i + 1
		}
		if i < len(s) && (s[i] < 0x20 || s[i] == 0x7F) {
			return false
		}
	}
	return true
}

@(private)
path_within :: proc(inner, outer: string) -> bool {
	return len(inner) > len(outer) && inner[:len(outer)] == outer && inner[len(outer)] == '/'
}

@(private)
paths_disjoint :: proc(a, b: string) -> bool {
	return a != b && !path_within(a, b) && !path_within(b, a)
}

@(private)
exe_named_agy :: proc(s: string) -> bool {
	return len(s) >= 5 && s[len(s) - 4:] == "/agy"
}

@(private)
env_name_allowed :: proc(name: string) -> bool {
	switch name {
	case "PATH", "HOME", "TMPDIR", "LANG", "LC_ALL":
		return true
	}
	return false
}

// Check 16. Names are already known to be allowed (check 15).
@(private)
env_valid :: proc(env: []agent.Env_Entry) -> bool {
	if len(env) == 0 {
		return false
	}
	home_absolute := false
	for e, i in env {
		for j in 0 ..< i {
			if env[j].name == e.name {
				return false
			}
		}
		if len(e.value) > MAX_ENV_VALUE_BYTES || !utf8.valid_string(e.value) || has_nul(e.value) {
			return false
		}
		if e.name == "HOME" && len(e.value) > 0 && e.value[0] == '/' {
			home_absolute = true
		}
	}
	return home_absolute
}

// Checks 3 to 18, in order; the first failure decides. The authorization is
// only read. Returns .None when every check passes.
//
// This is a read-only shim for the named flags. The requested route picks the one
// flag that counts. A missing flag leaves the Plain entry, which refuses the
// route, and every other set flag stays inert. Execution never takes flags.
admission_reason :: proc(
	driver: agent.Driver,
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
	acp := false, // true only for the ACP entry point, which owns the driver
	protocol := false, // true only for run_protocol_step, which owns the driver and the grant
	cursor := false, // true only for run_cursor_step, which owns the driver and the grant
	http := false, // true only for run_http_step, which owns the driver and the grant
) -> Reason {
	entry := Entry.Plain
	switch {
	case step.route == .Antigravity && acp:
		entry = .Antigravity
	case is_protocol_route(step.route) && protocol:
		entry = .Protocol
	case step.route == .Cursor && cursor:
		entry = .Cursor
	case is_http_route(step.route) && http:
		entry = .HTTP
	}
	return entry_reason(entry, driver, step, auth, launch, limits, cancel)
}

// Admission for one owning entry. Driver, identity and route agreement come
// first, then entry eligibility, then the grant and the route checks.
@(private)
entry_reason :: proc(
	entry: Entry,
	driver: agent.Driver,
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
) -> Reason {
	if driver.open == nil || driver.prompt == nil || driver.close == nil {
		return .Invalid_Driver
	}
	if !identity_valid(step.identity) {
		return .Invalid_Identity
	}
	if step.identity != auth.identity || step.route != auth.route {
		return .Authorization_Mismatch
	}
	if !entry_eligible(entry, step.route) {
		return .Unsupported_Route
	}
	if is_protocol_route(step.route) {
		return protocol_reason(step, auth, launch, limits, cancel)
	}
	if step.route == .Cursor {
		return cursor_reason(step, auth, launch, limits, cancel)
	}
	if is_http_route(step.route) {
		return http_reason(step, auth, launch, limits, cancel)
	}
	return local_reason(step, auth, launch, limits, cancel)
}

// Claude Code, Codex and Antigravity. Entry eligibility already passed.
@(private)
local_reason :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
) -> Reason {
	if (step.route != .Antigravity && auth.model_grant != "") || auth.protocol != (Protocol_Grant{}) ||
	   auth.cursor != (Cursor_Grant{}) || auth.http != (Http_Grant{}) {
		return .Authorization_Mismatch
	}
	if launch.home != "" || launch.tmp_dir != "" {
		return .Unsupported_Feature
	}
	if reason := permission_reason(step, auth); reason != .None {
		return reason
	}
	if step.requested != {} || u8(step.effort) > u8(agent.Effort.Max) ||
	   (step.route == .Claude_Code && step.effort != .Unset && step.effort != .Medium) ||
	   (step.route == .Codex && !launch.trusted_profile) ||
	   (step.route == .Antigravity && (step.effort != .Unset || step.system_prompt != "" || launch.trusted_profile)) ||
	   (step.route != .Antigravity && launch.scratch_root != "") {
		return .Unsupported_Feature
	}
	if !prompt_valid(step.prompt, step.system_prompt) {
		return .Invalid_Prompt
	}
	if !model_valid(step.model) || (step.route == .Codex && !codex_model_valid(step.model)) ||
	   ((step.route == .Antigravity || step.effort == .Medium) && !codex_model_valid(step.model)) {
		return .Invalid_Model
	}
	if step.route == .Antigravity {
		// Two nonempty, valid, byte-identical IDs. No alias, trimming or default.
		if !codex_model_valid(auth.model_grant) || step.model != auth.model_grant {
			return .Authorization_Mismatch
		}
		if !clean_abs(launch.executable, MAX_WORKING_DIR_BYTES) || !exe_named_agy(launch.executable) {
			return .Invalid_Executable
		}
		if !clean_abs(launch.working_dir, MAX_WORKING_DIR_BYTES) ||
		   !clean_abs(launch.scratch_root, MAX_WORKING_DIR_BYTES) ||
		   !paths_disjoint(launch.scratch_root, launch.working_dir) {
			return .Invalid_Working_Dir
		}
		if len(launch.env) != 0 {
			return .Environment_Not_Allowed
		}
		return final_reason(limits, cancel)
	}
	if !path_valid(launch.executable, MAX_EXECUTABLE_BYTES) {
		return .Invalid_Executable
	}
	if !path_valid(launch.working_dir, MAX_WORKING_DIR_BYTES) {
		return .Invalid_Working_Dir
	}
	for e in launch.env {
		if !(env_name_allowed(e.name) || (step.route == .Codex && e.name == "CODEX_HOME")) {
			return .Environment_Not_Allowed
		}
	}
	if !env_valid(launch.env) {
		return .Invalid_Environment
	}
	if step.route == .Codex {
		if len(launch.env) != 2 {
			return .Invalid_Environment
		}
		home, codex_home: string
		for e in launch.env {
			if e.name == "HOME" { home = e.value }
			if e.name == "CODEX_HOME" { codex_home = e.value }
		}
		if home == "" || home != codex_home {
			return .Invalid_Environment
		}
	}
	return final_reason(limits, cancel)
}

// The plan handed to Miko on admission (design.md section 5). Every field that
// widens authority is fixed here, whatever the request or the grant was, except
// the access level, which admission proved equal to the grant's: no tool policy
// (Miko selects tools from the level), no permission negotiation, no web search, no arguments, no provider
// overrides, no session resume or reuse and exactly one attempt.
make_session_config :: proc(step: Step, launch: Launch) -> agent.Session_Config {
	if step.route == .Cursor {
		ccfg := agent.default_config(.Cursor)
		ccfg.model = step.model
		ccfg.working_dir = launch.working_dir
		ccfg.executable = launch.executable
		ccfg.retry = agent.Retry_Policy{max_attempts = 1}
		ccfg.tool_policy = .NoTools
		ccfg.permissions = .None
		ccfg.access = step.access
		return ccfg // explicit Unset effort; no env, arguments, prompts, session or reuse
	}
	if vendor, ok := http_vendor(step.route); ok {
		// Provider and base come from the grant, applied by the HTTP entry. No
		// credential field, launch field, search, tool, override or second attempt.
		hcfg := agent.default_config(vendor)
		hcfg.model = step.model
		hcfg.retry = agent.Retry_Policy{max_attempts = 1}
		hcfg.tool_policy = .NoTools
		hcfg.permissions = .None
		hcfg.web_search = false
		hcfg.access = step.access
		return hcfg
	}
	if vendor, driver, ok := protocol_vendor(step.route); ok {
		pcfg := agent.default_config(vendor)
		pcfg.model = step.model
		pcfg.working_dir = launch.working_dir
		if driver == .Acp {
			pcfg.executable = launch.executable // Pi's launcher is host-pinned in its Options
		}
		pcfg.retry = agent.Retry_Policy{max_attempts = 1}
		pcfg.tool_policy = .NoTools
		pcfg.permissions = .None
		pcfg.access = step.access
		return pcfg // explicit Unset effort; no env, arguments, prompts, session or reuse
	}
	cfg := agent.default_config(.ClaudeCode)
	if step.route == .Claude_Code {
		cfg.effort = step.effort // Unset or Medium: admission refused every other value
	}
	if step.route == .Antigravity {
		cfg = agent.default_config(.Antigravity)
		cfg.model = step.model
		cfg.working_dir = launch.working_dir
		cfg.executable = launch.executable
		cfg.retry = agent.Retry_Policy{max_attempts = 1}
		cfg.tool_policy = .NoTools
		cfg.permissions = .None
		cfg.access = step.access
		return cfg // no env, system prompt, effort, arguments or session reuse
	}
	if step.route == .Codex {
		cfg = agent.default_config(.Codex)
		cfg.effort = step.effort
		if cfg.effort == .Unset { cfg.effort = .Medium }
	}
	cfg.model = step.model
	cfg.system_prompt = step.system_prompt
	cfg.working_dir = launch.working_dir
	cfg.executable = launch.executable
	cfg.env = launch.env
	cfg.retry = agent.Retry_Policy{max_attempts = 1}
	cfg.tool_policy = .NoTools
	cfg.permissions = .None
	cfg.web_search = false
	cfg.access = step.access
	return cfg
}

make_turn_input :: proc(step: Step) -> agent.Turn_Input {
	return agent.Turn_Input{prompt = step.prompt}
}
