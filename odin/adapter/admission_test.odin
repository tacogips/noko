#+test
package adapter

// Admission (design.md section 5): one case per row, each otherwise valid, plus
// boundary lengths, out-of-range enum bytes, and the run-level consequences
// (zero driver calls, authorization state).

import "core:testing"
import agent "../../vendor/miko/agent"

expect_reason :: proc(t: ^testing.T, r: ^Req, want: Reason, what: string) {
	got := req_reason(r)
	testing.expectf(t, got == want, "%s: got %v, want %v", what, got, want)
}

filled :: proc(n: int, c: u8) -> []u8 {
	buf := make([]u8, n)
	for i in 0 ..< n {
		buf[i] = c
	}
	return buf
}

@(test)
test_admission_valid_request :: proc(t: ^testing.T) {
	r := valid_req()
	expect_reason(t, &r, .None, "valid request")
}

@(test)
test_admission_driver_callbacks :: proc(t: ^testing.T) {
	r := valid_req()
	r.driver.open = nil
	expect_reason(t, &r, .Invalid_Driver, "nil open")
	r = valid_req()
	r.driver.prompt = nil
	expect_reason(t, &r, .Invalid_Driver, "nil prompt")
	r = valid_req()
	r.driver.close = nil
	expect_reason(t, &r, .Invalid_Driver, "nil close")
}

@(test)
test_admission_identity :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.identity.step_id = ""
	expect_reason(t, &r, .Invalid_Identity, "empty id")
	r = valid_req()
	r.step.identity.execution_index = 0
	expect_reason(t, &r, .Invalid_Identity, "execution index 0")
	r = valid_req()
	r.step.identity.node_id = "a\nb"
	expect_reason(t, &r, .Invalid_Identity, "control byte")
	r = valid_req()
	r.step.identity.node_id = "a\x7fb"
	expect_reason(t, &r, .Invalid_Identity, "DEL byte")
	r = valid_req()
	r.step.identity.node_id = "\xff"
	expect_reason(t, &r, .Invalid_Identity, "invalid UTF-8")

	long := filled(MAX_IDENTITY_BYTES, 'a')
	defer delete(long)
	r = valid_req()
	r.step.identity.step_id = string(long)
	r.auth.identity.step_id = string(long)
	expect_reason(t, &r, .None, "identity of exactly the limit")
	longer := filled(MAX_IDENTITY_BYTES + 1, 'a')
	defer delete(longer)
	r = valid_req()
	r.step.identity.step_id = string(longer)
	r.auth.identity.step_id = string(longer)
	expect_reason(t, &r, .Invalid_Identity, "identity of limit + 1")
}

@(test)
test_admission_authorization_match :: proc(t: ^testing.T) {
	r := valid_req()
	r.auth.identity.step_id = "other"
	expect_reason(t, &r, .Authorization_Mismatch, "different identity")
	r = valid_req()
	r.auth.identity.execution_index = 2
	expect_reason(t, &r, .Authorization_Mismatch, "different execution index")
	r = valid_req()
	r.auth.route = .Unspecified
	expect_reason(t, &r, .Authorization_Mismatch, "different route")
}

@(test)
test_admission_route :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.route = .Unspecified
	r.auth.route = .Unspecified
	expect_reason(t, &r, .Unsupported_Route, "unspecified route")
	r = valid_req()
	r.step.route = Route(7)
	r.auth.route = Route(7)
	expect_reason(t, &r, .Unsupported_Route, "out of range route")
}

@(test)
test_admission_permission :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.permission = .Unspecified
	expect_reason(t, &r, .Permission_Required, "step permission unstated")
	r = valid_req()
	r.auth.permission = .Unspecified
	expect_reason(t, &r, .Permission_Required, "grant unstated")
	// Every permission byte other than Deny_All is refused, and never admitted.
	for b in 0 ..= 255 {
		r = valid_req()
		r.step.permission = Permission(u8(b))
		got := req_reason(&r)
		if b == 1 {
			testing.expect_value(t, got, Reason.None)
		} else if b == 0 {
			testing.expect_value(t, got, Reason.Permission_Required)
		} else {
			testing.expect_value(t, got, Reason.Permission_Escalation)
		}
	}
	// A request above the grant is an escalation (grants are bytes too).
	r = valid_req()
	r.auth.permission = Permission(u8(2))
	testing.expect_value(t, req_reason(&r), Reason.Permission_Escalation)
}

@(test)
test_admission_tools_and_features :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.tools = .WebSearch
	expect_reason(t, &r, .Tools_Unavailable, "web search tool policy")
	r.step.tools = .ShellReadonly
	expect_reason(t, &r, .Tools_Unavailable, "shell tool policy")
	r.step.tools = agent.Tool_Policy(u8(9))
	expect_reason(t, &r, .Tools_Unavailable, "out of range tool policy")
	for feature in Feature {
		r = valid_req()
		r.step.requested = {feature}
		got := req_reason(&r)
		testing.expectf(t, got == .Unsupported_Feature, "feature %v: got %v", feature, got)
	}
}

@(test)
test_admission_prompt :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.prompt = ""
	expect_reason(t, &r, .Invalid_Prompt, "empty prompt")
	r.step.prompt = " \t\r\n\v\f"
	expect_reason(t, &r, .Invalid_Prompt, "ASCII blank prompt")
	r.step.prompt = " 　" // blank to the Claude driver, not to Miko
	expect_reason(t, &r, .Invalid_Prompt, "Unicode blank prompt")
	r.step.prompt = "a\x00b"
	expect_reason(t, &r, .Invalid_Prompt, "NUL in prompt")
	r.step.prompt = "\xc3\x28"
	expect_reason(t, &r, .Invalid_Prompt, "invalid UTF-8 prompt")
	r = valid_req()
	r.step.system_prompt = "\xff"
	expect_reason(t, &r, .Invalid_Prompt, "invalid UTF-8 system prompt")
	r.step.system_prompt = "x\x00"
	expect_reason(t, &r, .Invalid_Prompt, "NUL in system prompt")

	// Boundary: prompt plus system prompt of exactly 1 MiB, then one more byte.
	big := filled(MAX_PROMPT_BYTES, 'p')
	defer delete(big)
	r = valid_req()
	r.step.prompt = string(big)
	expect_reason(t, &r, .None, "prompt of exactly the limit")
	r.step.system_prompt = "s"
	expect_reason(t, &r, .Invalid_Prompt, "prompt plus system prompt over the limit")
	r.step.prompt = string(big[:MAX_PROMPT_BYTES - 1])
	expect_reason(t, &r, .None, "combined size exactly the limit")
}

@(test)
test_admission_model :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.model = "claude-test-1"
	expect_reason(t, &r, .None, "plain model")
	r.step.model = "opus:4.5_x-1"
	expect_reason(t, &r, .None, "model with allowed punctuation")
	bad := [?]string{"-x", "a b", "a\tb", "a\x7f", "a\x00", "é"}
	for m in bad {
		r.step.model = m
		expect_reason(t, &r, .Invalid_Model, "bad model")
	}
	name := filled(MAX_MODEL_BYTES, 'm')
	defer delete(name)
	r.step.model = string(name)
	expect_reason(t, &r, .None, "model of exactly the limit")
	longer := filled(MAX_MODEL_BYTES + 1, 'm')
	defer delete(longer)
	r.step.model = string(longer)
	expect_reason(t, &r, .Invalid_Model, "model of limit + 1")
}

@(test)
test_codex_model_required :: proc(t: ^testing.T) {
	testing.expect(t, model_valid(""))
	testing.expect(t, !codex_model_valid(""))
	testing.expect(t, codex_model_valid("gpt-test-1"))
	testing.expect(t, !codex_model_valid("bad model"))
	name := filled(MAX_MODEL_BYTES + 1, 'm')
	defer delete(name)
	testing.expect(t, codex_model_valid(string(name[:MAX_MODEL_BYTES])))
	testing.expect(t, !codex_model_valid(string(name)))
}

@(test)
test_admission_paths :: proc(t: ^testing.T) {
	r := valid_req()
	r.launch.executable = "claude"
	expect_reason(t, &r, .Invalid_Executable, "bare executable name")
	r.launch.executable = ""
	expect_reason(t, &r, .Invalid_Executable, "empty executable")
	r.launch.executable = "/bin/cl\x00aude"
	expect_reason(t, &r, .Invalid_Executable, "NUL in executable")
	long := filled(MAX_EXECUTABLE_BYTES, 'e')
	defer delete(long)
	long[0] = '/'
	r.launch.executable = string(long)
	expect_reason(t, &r, .None, "executable of exactly the limit")
	longer := filled(MAX_EXECUTABLE_BYTES + 1, 'e')
	defer delete(longer)
	longer[0] = '/'
	r.launch.executable = string(longer)
	expect_reason(t, &r, .Invalid_Executable, "executable of limit + 1")

	r = valid_req()
	r.launch.working_dir = "tmp"
	expect_reason(t, &r, .Invalid_Working_Dir, "relative working directory")
	dir := filled(MAX_WORKING_DIR_BYTES, 'd')
	defer delete(dir)
	dir[0] = '/'
	r.launch.working_dir = string(dir)
	expect_reason(t, &r, .None, "working directory of 1023 bytes")
	dir_longer := filled(MAX_WORKING_DIR_BYTES + 1, 'd')
	defer delete(dir_longer)
	dir_longer[0] = '/'
	r.launch.working_dir = string(dir_longer)
	expect_reason(t, &r, .Invalid_Working_Dir, "working directory of 1024 bytes")
}

@(test)
test_admission_environment :: proc(t: ^testing.T) {
	r := valid_req()
	disallowed := [?]agent.Env_Entry{{"HOME", "/h"}, {"ANTHROPIC_API_KEY", "x"}}
	r.launch.env = disallowed[:]
	expect_reason(t, &r, .Environment_Not_Allowed, "credential variable")
	only_name := [?]agent.Env_Entry{{"path", "/bin"}, {"HOME", "/h"}}
	r.launch.env = only_name[:]
	expect_reason(t, &r, .Environment_Not_Allowed, "names are case sensitive")

	r = valid_req()
	r.launch.env = nil
	expect_reason(t, &r, .Invalid_Environment, "empty environment")
	dup := [?]agent.Env_Entry{{"HOME", "/h"}, {"HOME", "/g"}}
	r.launch.env = dup[:]
	expect_reason(t, &r, .Invalid_Environment, "duplicate name")
	no_home := [?]agent.Env_Entry{{"PATH", "/bin"}}
	r.launch.env = no_home[:]
	expect_reason(t, &r, .Invalid_Environment, "HOME missing")
	rel_home := [?]agent.Env_Entry{{"HOME", "home"}}
	r.launch.env = rel_home[:]
	expect_reason(t, &r, .Invalid_Environment, "HOME not absolute")
	nul := [?]agent.Env_Entry{{"HOME", "/h\x00"}}
	r.launch.env = nul[:]
	expect_reason(t, &r, .Invalid_Environment, "NUL in value")
	bad_utf8 := [?]agent.Env_Entry{{"HOME", "/h"}, {"LANG", "\xff"}}
	r.launch.env = bad_utf8[:]
	expect_reason(t, &r, .Invalid_Environment, "invalid UTF-8 in value")

	value := filled(MAX_ENV_VALUE_BYTES, 'v')
	defer delete(value)
	value[0] = '/'
	at_limit := [?]agent.Env_Entry{{"HOME", string(value)}}
	r.launch.env = at_limit[:]
	expect_reason(t, &r, .None, "value of exactly the limit")
	over := filled(MAX_ENV_VALUE_BYTES + 1, 'v')
	defer delete(over)
	over[0] = '/'
	over_limit := [?]agent.Env_Entry{{"HOME", string(over)}}
	r.launch.env = over_limit[:]
	expect_reason(t, &r, .Invalid_Environment, "value of limit + 1")
}

@(test)
test_admission_limits :: proc(t: ^testing.T) {
	r := valid_req()
	expect_reason(t, &r, .None, "all defaults")
	r.limits = Limits{deadline_ms = MAX_DEADLINE_MS}
	expect_reason(t, &r, .None, "deadline at the maximum")
	r.limits = Limits{deadline_ms = MAX_DEADLINE_MS + 1}
	expect_reason(t, &r, .Invalid_Limits, "deadline over the maximum")
	r.limits = Limits{max_result_bytes = MAX_RESULT_BYTES, max_stream_bytes = MAX_STREAM_BYTES}
	expect_reason(t, &r, .None, "result and stream at the maximum")
	r.limits = Limits{max_result_bytes = MAX_RESULT_BYTES + 1, max_stream_bytes = MAX_STREAM_BYTES}
	expect_reason(t, &r, .Invalid_Limits, "result over the maximum")
	r.limits = Limits{max_stream_bytes = MAX_STREAM_BYTES + 1}
	expect_reason(t, &r, .Invalid_Limits, "stream over the maximum")
	r.limits = Limits{max_events = MAX_EVENTS}
	expect_reason(t, &r, .None, "events at the maximum")
	r.limits = Limits{max_events = MAX_EVENTS + 1}
	expect_reason(t, &r, .Invalid_Limits, "events over the maximum")
	// Review R4: the stream cap must cover the answer twice.
	r.limits = Limits{max_result_bytes = 10, max_stream_bytes = 20}
	expect_reason(t, &r, .None, "stream = 2 * result")
	r.limits = Limits{max_result_bytes = 10, max_stream_bytes = 19}
	expect_reason(t, &r, .Invalid_Limits, "stream = 2 * result - 1")
	// The default stream cap does not scale with a larger result cap.
	r.limits = Limits{max_result_bytes = MAX_RESULT_BYTES}
	expect_reason(t, &r, .Invalid_Limits, "default stream below twice a large result cap")
}

cancelled_true :: proc(ctx: rawptr) -> bool {
	return true
}

@(test)
test_admission_host_cancel :: proc(t: ^testing.T) {
	r := valid_req()
	r.cancel = agent.Cancel{requested = cancelled_true}
	expect_reason(t, &r, .Cancelled, "cancel already requested")
}

@(test)
test_admission_order_is_first_failure :: proc(t: ^testing.T) {
	// Several defects at once: the earliest row decides.
	r := valid_req()
	r.cancel = agent.Cancel{requested = cancelled_true}
	r.limits = Limits{deadline_ms = MAX_DEADLINE_MS + 1}
	r.launch.working_dir = "x"
	r.step.prompt = ""
	r.step.tools = .WebSearch
	r.step.permission = .Unspecified
	expect_reason(t, &r, .Permission_Required, "permission before tools, prompt, paths, limits, cancel")
	r.step.permission = .Deny_All
	expect_reason(t, &r, .Tools_Unavailable, "tools before prompt")
	r.step.tools = .NoTools
	expect_reason(t, &r, .Invalid_Prompt, "prompt before paths")
	r.step.prompt = "hello"
	expect_reason(t, &r, .Invalid_Working_Dir, "paths before limits")
	r.launch.working_dir = "/tmp"
	expect_reason(t, &r, .Invalid_Limits, "limits before cancel")
	r.limits = {}
	expect_reason(t, &r, .Cancelled, "cancel last")
}

// --- run level: what a refusal costs -----------------------------------------------------

@(test)
test_refusal_makes_no_driver_or_sink_calls_and_spends :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.tools = .WebSearch
	p := Probe{now = 5}
	c := Collector{}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Tools_Unavailable)
	testing.expect_value(t, out.category, Category.Policy_Blocked)
	testing.expect_value(t, p.opens + p.prompts + p.closes, 0)
	testing.expect_value(t, c.events, 0)
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
	testing.expect_value(t, out.counts, Counts{})
	testing.expect(t, out.result_text == "", "no result on refusal")
	testing.expect(t, !out.turn_completed && !out.unknown_outcome && !out.retry_safe && !out.cleanup_failed, "flags clear")
	testing.expect_value(t, p.clock_reads, 1) // the clock is read once, before admission
	// Admission itself made no driver or sink call, so the spent value is also refused.
	p2 := Probe{}
	out2 := run_probe(&p2, &r, collector_sink(&c))
	defer free_step_outcome(&out2, context.allocator)
	testing.expect_value(t, out2.reason, Reason.Duplicate_Dispatch)
	testing.expect_value(t, p2.opens, 0)
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
}

@(test)
test_plan_never_widens_authority :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.model = "claude-test-1"
	r.step.system_prompt = "be brief"
	cfg := make_session_config(r.step, r.launch)
	testing.expect_value(t, cfg.vendor, agent.Vendor.ClaudeCode)
	testing.expect_value(t, cfg.protocol_version, agent.AGENT_PROTOCOL_VERSION)
	testing.expect_value(t, cfg.tool_policy, agent.Tool_Policy.NoTools)
	testing.expect_value(t, cfg.permissions, agent.Permission_Mode.None)
	testing.expect(t, !cfg.web_search, "no web search")
	testing.expect(t, cfg.arguments == nil && cfg.extra_env == nil, "no arguments or extra environment")
	testing.expect(t, cfg.base_url == "" && cfg.provider_name == "" && cfg.api_key_env == "", "no provider overrides")
	testing.expect(t, cfg.vendor_session_id == "" && !cfg.session_reuse, "no resume or reuse")
	testing.expect_value(t, cfg.effort, agent.Effort.Unset)
	testing.expect_value(t, cfg.retry, agent.Retry_Policy{max_attempts = 1})
	testing.expect_value(t, cfg.model, "claude-test-1")
	testing.expect_value(t, cfg.system_prompt, "be brief")
	testing.expect_value(t, cfg.working_dir, "/tmp")
	testing.expect_value(t, cfg.executable, "/bin/claude")
	testing.expect_value(t, len(cfg.env), 2)
	input := make_turn_input(r.step)
	testing.expect_value(t, input.prompt, "hello")
	testing.expect(t, input.images == nil && input.output_schema_json == "" && input.model_override == "", "prompt only")
	testing.expect_value(t, input.effort_override, agent.Effort.Unset)
}
