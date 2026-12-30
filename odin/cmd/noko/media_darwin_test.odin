#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"
import rh "../../runhost"
import speech "../../speechstep"
import transport "../../connectors/transport"
import http "../../../vendor/odin-http-client/odin/http"

@(private)
MEDIA_TEST_WAVE :: "RIFF\x26\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x02\x00\x00\x00\x00\x00"

@(private)
MEDIA_TEST_SECOND :: MEDIA_TEST_WAVE[:len(MEDIA_TEST_WAVE) - 1] + "\x01"

@(private)
Media_Test_Transport :: struct {
	calls: int, // worker writes; parent reads after join
	valid, saw_product, saw_staged: bool,
	fields: [1]http.Field,
	changed_input: string,
	changed: bool,
}

@(private)
media_test_http :: proc(ctx: rawptr, client: ^transport.Client, request: transport.Request) -> (transport.Response, transport.Failure) {
	fixture := (^Media_Test_Transport)(ctx)
	fixture.calls += 1
	bytes, has_body := request.body.([]u8)
	fixture.valid = fixture.valid && has_body && request.method == .POST &&
	                request.limits.attempts == 1 && request.limits.redirects == 0 &&
	                request.admission.allowed(request.admission.ctx)
	text: string
	switch request.url {
	case speech.PROVIDER_ORIGIN + speech.SYNTHESIZE_PATH:
		fixture.valid = fixture.valid && fixture.calls == 1 && strings.contains(string(bytes), "\"input\":\"fixture text\"")
		text = MEDIA_TEST_WAVE
		fixture.fields[0] = {"Content-Type", "audio/wav"}
	case speech.PROVIDER_ORIGIN + speech.TRANSCRIBE_PATH:
		fixture.saw_product |= strings.contains(string(bytes), MEDIA_TEST_WAVE)
		fixture.saw_staged |= strings.contains(string(bytes), MEDIA_TEST_SECOND)
		fixture.valid = fixture.valid && strings.contains(request.headers[0].value, "multipart/form-data; boundary=")
		text = `{"text":"fixture transcript"}`
		fixture.fields[0] = {"Content-Type", "application/json"}
	case:
		fixture.valid = false
		return {}, {code = .Invalid_Request}
	}
	return {status = 200, body = transmute([]u8)text, inner = {head = {status = 200, fields = fixture.fields[:]}}}, {}
}

@(private)
media_cli_speech_restart_fixture :: proc(t: ^testing.T) {
	home, fixture_home := os.lookup_env_alloc("NOKO_MEDIA_TEST_HOME", context.allocator)
	defer delete(home)
	if !testing.expect(t, fixture_home && home != "" && os.get_env("HOME", context.temp_allocator) == home) {return}
	root, rerr := strings.concatenate({home, "/runs"})
	if !testing.expect(t, rerr == nil) {return}
	defer delete(root)
	source, serr := strings.concatenate({home, "/plan.json"})
	if !testing.expect(t, serr == nil) {return}
	defer delete(source)
	platform := rh.review_native_platform()
	fixture := Media_Test_Transport{valid = true}
	composition := Media_CLI{exchange = media_test_http, exchange_ctx = &fixture}
	platform.media = media_cli_adapter(&composition)
	start := [7]string{"--store", root, "--run-id", "1", rh.MEDIA_OPTION, "fixture", source}
	start_req, parsed := rh.parse_request("run", start[:])
	if !testing.expect_value(t, parsed, rh.Parse_Kind.Ok) {return}
	out: rh.Report
	resume := [6]string{"--store", root, "--run-id", "1", rh.MEDIA_OPTION, "fixture"}
	resume_req, resumed := rh.parse_request("resume", resume[:])
	if !testing.expect_value(t, resumed, rh.Parse_Kind.Ok) {return}
	phase := os.get_env("NOKO_MEDIA_TEST_PHASE", context.temp_allocator)
	switch phase {
	case "deny-create":
		platform.before_create = proc(ctx: rawptr, device, inode: u64) -> bool {return false}
		testing.expect_value(t, rh.media_execute(start_req, platform, context.allocator, &out), 1)
		testing.expect_value(t, rh.report_code(&out), "denied")
		testing.expect_value(t, fixture.calls, 0)
		return
	case "changed-input":
		leaf, err := strings.concatenate({home, "/.config/noko/media-inputs/sample-1"})
		if !testing.expect(t, err == nil) {return}
		defer delete(leaf)
		fixture.changed_input = leaf
		platform.ctx = &fixture
		platform.after_create = proc(ctx: rawptr) {
			f := (^Media_Test_Transport)(ctx)
			f.changed = os.write_entire_file(f.changed_input, MEDIA_TEST_WAVE) == nil
		}
		testing.expect(t, rh.media_execute(start_req, platform, context.allocator, &out) != 0)
		testing.expect_value(t, rh.report_code(&out), "media_stage_failed")
		testing.expect(t, fixture.changed)
		testing.expect_value(t, fixture.calls, 0)
		return
	case "foreign-manifest", "changed-stage":
		req, parsed_status := rh.parse_request("status", resume[:4])
		if !testing.expect_value(t, parsed_status, rh.Parse_Kind.Ok) {return}
		testing.expect(t, rh.media_execute(req, platform, context.allocator, &out) != 0)
		testing.expect_value(t, rh.report_code(&out), "corrupt_validate")
		testing.expect_value(t, fixture.calls, 0)
		return
	case "wrong-selector":
		resume_req.media_grant = "absent"
		testing.expect(t, rh.media_execute(resume_req, platform, context.allocator, &out) != 0)
		testing.expect_value(t, rh.report_code(&out), "denied")
		testing.expect_value(t, fixture.calls, 0)
		return
	case "missing-selector":
		testing.expect(t, rh.process_main("resume", resume[:4]) != 0)
		return
	}
	if phase == "lost" {
		platform.ctx = &fixture
		platform.barrier = proc(ctx: rawptr, point: rh.Barrier_Point) {
			f := (^Media_Test_Transport)(ctx)
			if point == .After_Result_Sync && f.calls == 1 && f.valid {os.exit(48)}
		}
	} else if phase == "cut" {
		platform.ctx = &fixture
		platform.barrier = proc(ctx: rawptr, point: rh.Barrier_Point) {
			f := (^Media_Test_Transport)(ctx)
			if point == .After_Receipt_Commit && f.calls == 1 && f.valid {os.exit(47)}
		}
	}
	req := resume_req if phase == "resume" || phase == "resume-lost" else start_req
	run_exit := rh.media_execute(req, platform, context.allocator, &out)
	if phase == "resume-lost" {
		testing.expectf(t, run_exit != 0 && out.view.has_terminal && out.view.terminal.cause == .Ambiguous,
			"uncertain exit=%d code=%s terminal=%v", run_exit, rh.report_code(&out), out.view.terminal.cause)
		testing.expect_value(t, fixture.calls, 0)
		return
	}
	if !testing.expectf(t, run_exit == 0 && out.view.has_terminal && out.view.terminal.cause == .Succeeded,
		"run exit=%d code=%s terminal=%v", run_exit, rh.report_code(&out), out.view.terminal.cause) {return}
	testing.expect(t, fixture.valid && fixture.saw_product && fixture.saw_staged)
	want_calls := 2 if phase == "resume" else 3
	testing.expect_value(t, fixture.calls, want_calls)
	resume_exit := rh.media_execute(resume_req, platform, context.allocator, &out)
	testing.expectf(t, resume_exit == 0 && out.view.has_terminal && out.view.terminal.cause == .Succeeded,
		"resume exit=%d code=%s terminal=%v", resume_exit, rh.report_code(&out), out.view.terminal.cause)
	testing.expect_value(t, fixture.calls, want_calls)
	status_req, status_parsed := rh.parse_request("status", resume[:4])
	if !testing.expect_value(t, status_parsed, rh.Parse_Kind.Ok) {return}
	platform.media = {}
	status_exit := rh.media_execute(status_req, platform, context.allocator, &out)
	testing.expectf(t, status_exit == 0 && out.view.terminal.cause == .Succeeded, "status exit=%d code=%s", status_exit, rh.report_code(&out))
	testing.expect_value(t, fixture.calls, want_calls)
}

// The dedicated media harness provisions these process fixtures.
when #config(NOKO_MEDIA_PROCESS_FIXTURES, false) {
	@(test)
	media_cli_speech_restart :: proc(t: ^testing.T) {
		media_cli_speech_restart_fixture(t)
	}
}
