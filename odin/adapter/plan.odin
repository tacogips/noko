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
admission_reason :: proc(
	driver: agent.Driver,
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
	acp := false, // true only for the ACP entry point, which owns the driver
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
	if step.route != .Claude_Code && step.route != .Codex && !(step.route == .Antigravity && acp) {
		return .Unsupported_Route
	}
	if step.route != .Antigravity && auth.model_grant != "" {
		return .Authorization_Mismatch
	}
	if step.permission == .Unspecified || auth.permission == .Unspecified {
		return .Permission_Required
	}
	if step.permission != .Deny_All || auth.permission != .Deny_All {
		return .Permission_Escalation
	}
	if step.tools != .NoTools {
		return .Tools_Unavailable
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
		if _, limits_ok := resolve_limits(limits); !limits_ok {
			return .Invalid_Limits
		}
		if cancel.requested != nil && cancel.requested(cancel.ctx) {
			return .Cancelled
		}
		return .None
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
	if _, limits_ok := resolve_limits(limits); !limits_ok {
		return .Invalid_Limits
	}
	if cancel.requested != nil && cancel.requested(cancel.ctx) {
		return .Cancelled
	}
	return .None
}

// The plan handed to Miko on admission (design.md section 5). Every field that
// widens authority is fixed here, whatever the request or the grant was: no
// tools, no permission negotiation, no web search, no arguments, no provider
// overrides, no session resume or reuse and exactly one attempt.
make_session_config :: proc(step: Step, launch: Launch) -> agent.Session_Config {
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
	return cfg
}

make_turn_input :: proc(step: Step) -> agent.Turn_Input {
	return agent.Turn_Input{prompt = step.prompt}
}
