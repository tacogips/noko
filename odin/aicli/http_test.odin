#+test
package aicli

// Argv decisions, refusal rows and the effect shell of the five HTTP provider
// routes. Nothing here opens a socket, reads a descriptor or starts a process.
// The host is a probe, so the same `execute` that ships is driven end to end.

import "core:math"
import "core:mem"
import "core:testing"
import "../adapter"
import "../cliargs"
import agent "../../vendor/miko/agent"

@(private = "file")
decide_http_args :: proc(args: []string) -> Decision {
	items: [RUN_ITEMS]cliargs.Item
	return decide(args, items[:])
}

@(private = "file")
PROVIDERS := [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}

// First field of the probe, so one pointer serves the shared and the HTTP host procs.
@(private = "file")
Http_Probe :: struct {
	base:      Probe,
	check:     Http_Check,
	validates: int,
	runs:      int,
	req:       Request,
	limits:    adapter.Limits,
	prompt_n:  int,
	prompt:    [64]u8,
	outcome:   adapter.Step_Outcome,
	facts:     Http_Facts,
}

@(private = "file")
http_validate :: proc(ctx: rawptr, req: Request) -> Http_Check {
	p := (^Http_Probe)(ctx)
	p.validates += 1
	p.req = req
	return p.check
}

@(private = "file")
http_run :: proc(
	ctx: rawptr,
	req: Request,
	prompt: string,
	limits: adapter.Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> (adapter.Step_Outcome, Http_Facts) {
	p := (^Http_Probe)(ctx)
	p.runs += 1
	p.req = req
	p.limits = limits
	p.prompt_n = min(len(prompt), len(p.prompt))
	copy(p.prompt[:], prompt[:p.prompt_n])
	o := p.outcome
	if len(o.result_text) > 0 {
		owned := make([]u8, len(o.result_text), a)
		copy(owned, o.result_text)
		o.result_text = string(owned)
	}
	return o, p.facts
}

@(private = "file")
http_probe :: proc() -> Http_Probe {
	return Http_Probe{base = new_probe(), check = .Ok, outcome = adapter.Step_Outcome{
		stop           = .Completed,
		turn_completed = true,
		evidence       = adapter.ALL_EVIDENCE,
		result_text    = "answer",
	}}
}

@(private = "file")
http_host :: proc(p: ^Http_Probe) -> Host {
	h := host_of(&p.base)
	h.validate_http = http_validate
	h.run_http = http_run
	return h
}

@(private = "file")
loopback_args :: proc(provider: string, base: string, buf: ^[20]string) -> []string {
	buf^ = {
		"ai", "run", "--authorize-launch", "--http", provider, "--grant-provider", provider,
		"--model", "m-1", "--grant-model", "m-1", "--endpoint", base, "--grant-endpoint", base,
		"--test-loopback", "--usage", "--", "hi there", "",
	}
	return buf[:19]
}

@(test)
test_http_decisions_accept_each_provider :: proc(t: ^testing.T) {
	routes := [5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}
	for provider, i in PROVIDERS {
		buf: [20]string
		base := "http://127.0.0.1:8080/v1" // the decision compares bytes only
		d := decide_http_args(loopback_args(provider, base, &buf))
		testing.expectf(t, d.kind == .Run, "%s: %v %v", provider, d.kind, d.stop)
		testing.expect_value(t, d.request.route, routes[i])
		testing.expect_value(t, d.request.consent, Consent.Granted)
		testing.expect_value(t, d.request.model, "m-1")
		testing.expect_value(t, d.request.grant_model, "m-1")
		testing.expect_value(t, d.request.endpoint, base)
		testing.expect_value(t, d.request.grant_endpoint, base)
		testing.expect_value(t, d.request.grant_provider, provider)
		testing.expect(t, d.request.test_loopback && d.request.usage)
		testing.expect_value(t, d.request.credential_fd, i32(-1))
		testing.expect_value(t, d.request.revoke_fd, i32(-1))
		testing.expect_value(t, d.request.prompt, "hi there")
		testing.expect(t, d.request.executable == "" && d.request.home == "" && d.request.working_dir == "")
	}
}

@(test)
test_http_decisions_refuse_before_any_effect :: proc(t: ^testing.T) {
	Row :: struct {
		args: []string,
		want: Stop,
	}
	rows := []Row {
		{[]string{"ai", "run", "--authorize-launch", "--http", "nope", "--grant-provider", "nope", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Unknown},
		{[]string{"ai", "run", "--authorize-launch", "--http", "OpenAI", "--grant-provider", "OpenAI", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Unknown},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "anthropic", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Grant_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Grant_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Model_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "other", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Model_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "a b", "--grant-model", "a b", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Model_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "é", "--grant-model", "é", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Http_Model_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "f", "--test-loopback", "--", "p"}, .Http_Endpoint_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--test-loopback", "--", "p"}, .Http_Endpoint_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--", "p"}, .Http_Credential_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--credential-fd", "5", "--", "p"}, .Http_Credential_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--credential-fd", "2", "--", "p"}, .Http_Credential_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--credential-fd", "05", "--", "p"}, .Http_Credential_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--credential-fd", "5", "--revoke-fd", "5", "--", "p"}, .Http_Credential_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--revoke-fd", "-1", "--", "p"}, .Syntax},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--claude", "/c", "--", "p"}, .Http_Conflict},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--protocol", "pi-rpc", "--", "p"}, .Http_Conflict},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--home", "/h", "--", "p"}, .Http_Option_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--workdir", "/w", "--", "p"}, .Http_Option_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--effort", "low", "--", "p"}, .Http_Option_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback"}, .Prompt_Required},
		{[]string{"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--deadline-ms", "0", "--", "p"}, .Deadline_Invalid},
		{[]string{"ai", "run", "--http", "openai", "--grant-provider", "openai", "--model", "m", "--grant-model", "m", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p"}, .Consent_Required},
		// An HTTP option without --http is a mixed route and never ignored.
		{[]string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--endpoint", "e", "--", "p"}, .Http_Grant_Invalid},
		{[]string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--test-loopback", "--", "p"}, .Http_Grant_Invalid},
	}
	for row, i in rows {
		d := decide_http_args(row.args)
		testing.expectf(t, d.kind == .Usage && d.stop == row.want, "row %d: %v %v want %v", i, d.kind, d.stop, row.want)
	}
	// Gemini puts the model in the request path, so only it refuses a dot segment.
	for provider in PROVIDERS {
		args := []string{
			"ai", "run", "--authorize-launch", "--http", provider, "--grant-provider", provider,
			"--model", "..", "--grant-model", "..", "--endpoint", "e", "--grant-endpoint", "e", "--test-loopback", "--", "p",
		}
		d := decide_http_args(args)
		testing.expectf(t, (d.kind == .Run) == (provider != "gemini"), "%s: %v %v", provider, d.kind, d.stop)
	}
}

@(test)
test_http_execute_success_reports_usage_and_status :: proc(t: ^testing.T) {
	p := http_probe()
	p.outcome.usage = agent.Usage{present = {.Input, .Output}, input_tokens = 5, output_tokens = 7}
	p.facts = Http_Facts{status = 200, fault = "None", sends = 1, dials = 1, writes = 2, heads = 1, chunks = 3}
	buf: [20]string
	code := execute(loopback_args("openai", "http://127.0.0.1:8080/v1", &buf), http_host(&p), context.allocator)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out_of(&p.base), "answer\n")
	testing.expect_value(t, p.validates, 1)
	testing.expect_value(t, p.runs, 1)
	testing.expect_value(t, p.base.runs, 0) // the local launch host never ran
	testing.expect_value(t, p.base.reads, 0)
	testing.expect_value(t, p.req.route, adapter.Route.OpenAi)
	testing.expect_value(t, p.prompt_n, 8)
	testing.expect_value(t, string(p.prompt[:p.prompt_n]), "hi there")
	testing.expect(t, p.limits.absolute_deadline_ms > 0 && p.limits.clock.now_ms != nil)
	e := err_of(&p.base)
	testing.expect(t, contains(e, "noko: openai usage serial=1 input=5 output=7 cached=? total=? reasoning=? window=? cost_usd=?\n"))
	testing.expect(t, contains(e, "noko http status provider=openai stop=Completed publication=skipped"))
	testing.expect(t, contains(e, "http_status=200 fault=None"))
	testing.expect(t, contains(e, "sends=1 dials=1 writes=2 heads=1 chunks=3"))
	testing.expect(t, !contains(e, "http://") && !contains(e, "hi there") && !contains(e, "m-1"))
}

@(test)
test_http_execute_refuses_before_stdin_and_run :: proc(t: ^testing.T) {
	for check, i in ([2]Http_Check{.Invalid, .Blocked}) {
		p := http_probe()
		p.check = check
		args := []string{
			"ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai",
			"--model", "m", "--grant-model", "m", "--endpoint", "http://127.0.0.1:1/v1", "--grant-endpoint", "http://127.0.0.1:1/v1",
			"--test-loopback", "--prompt-stdin",
		}
		p.base.input = "unread"
		code := execute(args, http_host(&p), context.allocator)
		testing.expect_value(t, code, 2 if i == 0 else 3)
		testing.expect_value(t, p.validates, 1)
		testing.expect_value(t, p.runs, 0)
		testing.expect_value(t, p.base.reads, 0)
		testing.expect_value(t, p.base.arms, 0)
		testing.expect_value(t, out_of(&p.base), "")
		testing.expect(t, !contains(err_of(&p.base), "noko http status"))
	}
	// A host without HTTP procs refuses every HTTP run as invalid.
	p := new_probe()
	buf: [20]string
	code := execute(loopback_args("openai", "http://127.0.0.1:8080/v1", &buf), host_of(&p), context.allocator)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, p.runs, 0)
}

@(test)
test_http_execute_maps_outcomes_to_exit_codes :: proc(t: ^testing.T) {
	Row :: struct {
		reason: adapter.Reason,
		code:   int,
	}
	rows := []Row {
		{.Timed_Out, 124}, {.Permission_Denied, 3}, {.Tool_Stop, 3}, {.Capability_Blocked, 3},
		{.Transport_Failed, 1}, {.Protocol_Failed, 1}, {.Refused, 1}, {.Truncated, 1}, {.Output_Exceeded, 1},
		{.Cancelled, 130}, {.Sink_Closed, 130}, {.Invalid_Prompt, 2}, {.Authorization_Mismatch, 3},
	}
	for row in rows {
		p := http_probe()
		p.outcome = adapter.Step_Outcome{reason = row.reason, category = adapter.reason_category(row.reason), unknown_outcome = true}
		buf: [20]string
		code := execute(loopback_args("anthropic", "http://127.0.0.1:8080/v1", &buf), http_host(&p), context.allocator)
		testing.expectf(t, code == row.code, "%v: %d want %d", row.reason, code, row.code)
		testing.expect_value(t, out_of(&p.base), "")
		testing.expect(t, !contains(err_of(&p.base), "usage serial"))
		testing.expect(t, contains(err_of(&p.base), "unknown_outcome=true"))
		testing.expect(t, contains(err_of(&p.base), "noko http status provider=anthropic"))
	}
}

@(test)
test_http_execute_fails_closed_on_invalid_usage :: proc(t: ^testing.T) {
	p := http_probe()
	// A non-finite cost cannot be published, even without --usage.
	p.outcome.usage = agent.Usage{present = {.Cost_USD}, cost_usd = math.inf_f64(1)}
	buf: [20]string
	code := execute(loopback_args("gemini", "http://127.0.0.1:8080/v1beta", &buf), http_host(&p), context.allocator)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, out_of(&p.base), "")
}

// A valid Cursor CLI request, with the prompt on stdin so a stray read is visible.
@(private = "file")
CURSOR_BASE := [?]string {
	"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work",
	"--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--grant-model", "m", "--prompt-stdin",
}

@(private = "file")
HTTP_ONLY := [?][2]string {
	{"--grant-provider", "openai"},
	{"--endpoint", "http://127.0.0.1:1/v1"},
	{"--grant-endpoint", "http://127.0.0.1:1/v1"},
	{"--credential-fd", "5"},
	{"--revoke-fd", "6"},
	{"--test-loopback", ""},
}

@(test)
test_http_options_on_cursor_refuse_before_any_effect :: proc(t: ^testing.T) {
	// The unmodified Cursor request is a run, so each refusal is due to the HTTP option alone.
	ok := decide_http_args(CURSOR_BASE[:])
	testing.expectf(t, ok.kind == .Run && ok.request.route == .Cursor, "%v %v", ok.kind, ok.stop)
	for opt in HTTP_ONLY {
		args: [32]string
		n := copy(args[:], CURSOR_BASE[:])
		args[n] = opt[0]
		n += 1
		if opt[1] != "" {
			args[n] = opt[1]
			n += 1
		}
		d := decide_http_args(args[:n])
		testing.expectf(t, d.kind == .Usage && d.stop == .Http_Grant_Invalid, "%s: %v %v", opt[0], d.kind, d.stop)

		// The same refusal through execute: no stdin read, no arm, no host call, no output.
		p := http_probe()
		p.base.input = "unread"
		code := execute(args[:n], http_host(&p), context.allocator)
		testing.expectf(t, code == 2, "%s: exit %d", opt[0], code)
		testing.expect_value(t, p.base.reads, 0)
		testing.expect_value(t, p.base.arms, 0)
		testing.expect_value(t, p.base.runs, 0)
		testing.expect_value(t, p.validates, 0)
		testing.expect_value(t, p.runs, 0)
		testing.expect_value(t, out_of(&p.base), "")
		testing.expect(t, !contains(err_of(&p.base), "noko http status"))
	}
	// Every HTTP-only option together is still a mixed route.
	all: [32]string
	n := copy(all[:], CURSOR_BASE[:])
	for opt in HTTP_ONLY {
		all[n] = opt[0]
		n += 1
		if opt[1] != "" {
			all[n] = opt[1]
			n += 1
		}
	}
	d := decide_http_args(all[:n])
	testing.expect_value(t, d.stop, Stop.Http_Grant_Invalid)
	// --http beside --cursor is a conflict of routes.
	mixed: [20]string
	m := copy(mixed[:], CURSOR_BASE[:])
	mixed[m] = "--http"
	mixed[m + 1] = "openai"
	d = decide_http_args(mixed[:m + 2])
	testing.expect_value(t, d.stop, Stop.Cursor_Conflict)
}

@(test)
test_http_valid_request_unchanged_and_refuses_cursor_paths :: proc(t: ^testing.T) {
	buf: [20]string
	good := decide_http_args(loopback_args("openai", "http://127.0.0.1:8080/v1", &buf))
	testing.expect(t, good.kind == .Run && good.request.route == .OpenAi)
	// Cursor-only home and tmp-dir on an HTTP request are refused, never ignored.
	for extra in ([2][2]string{{"--tmp-dir", "/x/tmp"}, {"--home", "/x/home"}}) {
		args: [22]string
		n := copy(args[:], buf[:17]) // up to and including --usage
		args[n] = extra[0]
		args[n + 1] = extra[1]
		args[n + 2] = "--"
		args[n + 3] = "p"
		d := decide_http_args(args[:n + 4])
		testing.expectf(t, d.kind == .Usage && d.stop == .Http_Option_Invalid, "%s: %v %v", extra[0], d.kind, d.stop)
	}
}

@(private = "file")
policy_open :: proc(ctx: rawptr, c: agent.Session_Config, cancel: agent.Cancel, s: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	return nil, {}
}

@(private = "file")
policy_prompt :: proc(h: rawptr, i: agent.Turn_Input, n: u32, sink: agent.Event_Sink, c: agent.Cancel, s: mem.Allocator) -> (agent.Turn_Result, agent.Agent_Error) {
	return {}, {}
}

@(private = "file")
policy_close :: proc(h: rawptr, s: mem.Allocator) -> agent.Agent_Error {
	return {}
}

// The adapter's HTTP admission itself, not only the argv decision: a Cursor-only
// home or tmp dir on an authorized HTTP step is refused as Unsupported_Feature.
@(test)
test_http_adapter_policy_refuses_foreign_home_and_tmp_dir :: proc(t: ^testing.T) {
	driver := agent.Driver{open = policy_open, prompt = policy_prompt, close = policy_close}
	id := adapter.Step_Identity{"run", "step", "node", 1}
	step := adapter.Step{identity = id, route = .OpenAi, permission = .Deny_All, model = "m", prompt = "hello"}
	auth, ok := adapter.authorize_http(id, .OpenAi, "openai", "m", "http://127.0.0.1:8080/v1", context.allocator)
	testing.expect(t, ok)
	defer adapter.free_http_authorization(&auth, context.allocator)

	r := adapter.admission_reason(driver, step, &auth, adapter.Launch{}, {}, {}, http = true)
	testing.expect_value(t, r, adapter.Reason.None)
	r = adapter.admission_reason(driver, step, &auth, adapter.Launch{home = "/x/home"}, {}, {}, http = true)
	testing.expect_value(t, r, adapter.Reason.Unsupported_Feature)
	r = adapter.admission_reason(driver, step, &auth, adapter.Launch{tmp_dir = "/x/tmp"}, {}, {}, http = true)
	testing.expect_value(t, r, adapter.Reason.Unsupported_Feature)
}
