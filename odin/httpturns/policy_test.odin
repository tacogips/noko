#+test
package httpturns

import "core:testing"
import "../adapter"
import "../turnprofile"

@(test)
test_loopback_base_grammar :: proc(t: ^testing.T) {
	good := []string{"http://127.0.0.1:1/v1", "http://127.0.0.1:8080/v1", "http://127.0.0.1:65535/v1"}
	for base in good {
		testing.expectf(t, loopback_base_valid(base, "/v1"), "%s", base)
	}
	bad := []string {
		"", "http://127.0.0.1", "http://127.0.0.1:/v1", "http://127.0.0.1:0/v1", "http://127.0.0.1:65536/v1",
		"http://127.0.0.1:08080/v1", "http://127.0.0.1:+80/v1", "http://127.0.0.1:80a/v1", "http://127.0.0.1:123456/v1",
		"http://localhost:8080/v1", "http://[::1]:8080/v1", "http://127.0.0.2:8080/v1", "https://127.0.0.1:8080/v1",
		"http://127.0.0.1:8080", "http://127.0.0.1:8080/", "http://127.0.0.1:8080/v1/", "http://127.0.0.1:8080/v2",
		"http://127.0.0.1:8080/v1?x=1", "http://127.0.0.1:8080/x/v1", "http://u@127.0.0.1:8080/v1", "HTTP://127.0.0.1:8080/v1",
	}
	for base in bad {
		testing.expectf(t, !loopback_base_valid(base, "/v1"), "%s", base)
	}
	testing.expect(t, loopback_base_valid("http://127.0.0.1:80/api/v1", "/api/v1"))
	testing.expect(t, !loopback_base_valid("http://127.0.0.1:80/v1", "/api/v1"))
}

@(test)
test_binding_accepts_each_row_in_loopback :: proc(t: ^testing.T) {
	routes := [5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}
	for route in routes {
		row, ok := endpoint_of(route)
		testing.expect(t, ok)
		name := adapter.http_provider_name(route)
		base_buf: [96]u8
		base := join3(base_buf[:], "http://127.0.0.1:4242", row.path)
		testing.expect_value(t, check_binding(route, name, name, "m-1", "m-1", base, base, .Loopback), Verdict.Ok)
		// Every public row is valid input that this build refuses as unavailable.
		testing.expect_value(t, check_binding(route, name, name, "m-1", "m-1", row.public_base, row.public_base, .Public), Verdict.Public_Unavailable)
		// A public base is never valid for a loopback run, nor a loopback base for a public one.
		testing.expect_value(t, check_binding(route, name, name, "m-1", "m-1", row.public_base, row.public_base, .Loopback), Verdict.Endpoint_Invalid)
		testing.expect_value(t, check_binding(route, name, name, "m-1", "m-1", base, base, .Public), Verdict.Endpoint_Invalid)
	}
}

@(private = "file")
join3 :: proc(dst: []u8, a, b: string) -> string {
	n := copy(dst, a)
	n += copy(dst[n:], b)
	return string(dst[:n])
}

@(test)
test_binding_denials :: proc(t: ^testing.T) {
	r := adapter.Route.OpenAi
	b := "http://127.0.0.1:4242/v1"
	testing.expect_value(t, check_binding(.Unspecified, "", "", "m", "m", b, b, .Loopback), Verdict.Unknown_Provider)
	testing.expect_value(t, check_binding(.Claude_Code, "claude", "claude", "m", "m", b, b, .Loopback), Verdict.Unknown_Provider)
	testing.expect_value(t, check_binding(.Cursor_Acp, "cursor-acp", "cursor-acp", "m", "m", b, b, .Loopback), Verdict.Unknown_Provider)
	testing.expect_value(t, check_binding(r, "anthropic", "anthropic", "m", "m", b, b, .Loopback), Verdict.Provider_Mismatch)
	testing.expect_value(t, check_binding(r, "openai", "anthropic", "m", "m", b, b, .Loopback), Verdict.Provider_Mismatch)
	testing.expect_value(t, check_binding(r, "OpenAI", "OpenAI", "m", "m", b, b, .Loopback), Verdict.Provider_Mismatch)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "n", b, b, .Loopback), Verdict.Model_Mismatch)
	testing.expect_value(t, check_binding(r, "openai", "openai", "", "", b, b, .Loopback), Verdict.Model_Invalid)
	testing.expect_value(t, check_binding(r, "openai", "openai", "a b", "a b", b, b, .Loopback), Verdict.Model_Invalid)
	testing.expect_value(t, check_binding(.Gemini, "gemini", "gemini", "..", "..", "http://127.0.0.1:4242/v1beta", "http://127.0.0.1:4242/v1beta", .Loopback), Verdict.Model_Invalid)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "m", b, "http://127.0.0.1:4243/v1", .Loopback), Verdict.Endpoint_Mismatch)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "m", "", "", .Loopback), Verdict.Endpoint_Invalid)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "m", "https://api.openai.com/v1/", "https://api.openai.com/v1/", .Public), Verdict.Endpoint_Invalid)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "m", "https://api.openai.com", "https://api.openai.com", .Public), Verdict.Endpoint_Invalid)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "m", "https://evil.example/v1", "https://evil.example/v1", .Public), Verdict.Endpoint_Invalid)
	// Only OpenRouter accepts a slash in a model.
	testing.expect_value(t, check_binding(.OpenRouter, "openrouter", "openrouter", "a/b", "a/b", "http://127.0.0.1:1/api/v1", "http://127.0.0.1:1/api/v1", .Loopback), Verdict.Ok)
	// The request side is never trusted over the grant: a mismatch in either order is denied.
	testing.expect_value(t, check_binding(r, "openai", "openai", "n", "m", b, b, .Loopback), Verdict.Model_Mismatch)
}

@(test)
test_denied_verdicts_map_to_existing_reasons :: proc(t: ^testing.T) {
	testing.expect_value(t, verdict_reason(.Ok), adapter.Reason.None)
	testing.expect_value(t, verdict_reason(.Public_Unavailable), adapter.Reason.Capability_Blocked)
	testing.expect_value(t, adapter.reason_category(verdict_reason(.Public_Unavailable)), adapter.Category.Policy_Blocked)
	for v in ([]Verdict{.Unknown_Provider, .Provider_Mismatch, .Model_Mismatch, .Model_Invalid, .Endpoint_Mismatch, .Endpoint_Invalid, .Public_Unavailable}) {
		testing.expect(t, verdict_reason(v) != .None)
	}
}

@(private = "file")
bytes_of :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(test)
test_credential_grammar :: proc(t: ^testing.T) {
	testing.expect(t, credential_valid(bytes_of("sk-AbC_123.~+/=")))
	testing.expect(t, !credential_valid(nil))
	testing.expect(t, !credential_valid(bytes_of("")))
	testing.expect(t, !credential_valid(bytes_of("a b")))
	testing.expect(t, !credential_valid(bytes_of("a\nb")))
	testing.expect(t, !credential_valid(bytes_of("a\r")))
	testing.expect(t, !credential_valid(bytes_of("a:b")))
	testing.expect(t, !credential_valid(bytes_of("a\x7fb")))
	testing.expect(t, !credential_valid(bytes_of("a\x80b")))
	big: [MAX_CREDENTIAL_BYTES + 1]u8
	for i in 0 ..< len(big) {
		big[i] = 'x'
	}
	testing.expect(t, credential_valid(big[:MAX_CREDENTIAL_BYTES]))
	testing.expect(t, !credential_valid(big[:]))
}

@(test)
test_settle_reason_rewrites_only_first_phase_or_revocation :: proc(t: ^testing.T) {
	teardown := []adapter.Reason{.Transport_Failed, .Driver_Internal, .Driver_Cancelled, .Protocol_Failed}
	for r in teardown {
		testing.expect_value(t, settle_reason(r, .Connect_Timeout), adapter.Reason.Timed_Out)
		testing.expect_value(t, settle_reason(r, .Head_Timeout), adapter.Reason.Timed_Out)
		testing.expect_value(t, settle_reason(r, .Idle_Timeout), adapter.Reason.Timed_Out)
		testing.expect_value(t, settle_reason(r, .Revoked), adapter.Reason.Permission_Denied)
		// A fault that came first is never replaced by a later teardown.
		for first in ([]Latch{.None, .Status, .Receiver, .Cancel, .Expired, .Other}) {
			testing.expect_value(t, settle_reason(r, first), r)
		}
	}
	// Reasons that carry their own meaning are never overridden.
	keep := []adapter.Reason {
		.None, .Cancelled, .Timed_Out, .Sink_Closed, .Output_Exceeded, .Tool_Stop, .Refused, .Truncated,
		.Permission_Denied, .Unverified, .Empty_Response, .Out_Of_Memory, .Cleanup_Failed,
	}
	for r in keep {
		for first in ([]Latch{.Connect_Timeout, .Head_Timeout, .Idle_Timeout, .Revoked}) {
			testing.expect_value(t, settle_reason(r, first), r)
		}
	}
}

@(test)
test_settle_http_preserves_uncertainty_and_cleanup :: proc(t: ^testing.T) {
	o := adapter.Step_Outcome {
		reason          = .Transport_Failed,
		category        = .Provider_Error,
		unknown_outcome = true,
		cleanup         = .Succeeded,
		retry_safe      = false,
		turn_ran        = true,
	}
	settle_http(&o, .Idle_Timeout)
	testing.expect_value(t, o.reason, adapter.Reason.Timed_Out)
	testing.expect_value(t, o.category, adapter.Category.Timeout)
	testing.expect(t, o.unknown_outcome && !o.retry_safe && o.turn_ran)
	testing.expect_value(t, o.cleanup, adapter.Cleanup_State.Succeeded)

	o2 := adapter.Step_Outcome{reason = .Transport_Failed, category = .Provider_Error, unknown_outcome = true}
	settle_http(&o2, .Revoked)
	testing.expect_value(t, o2.reason, adapter.Reason.Permission_Denied)
	testing.expect_value(t, adapter.reason_category(o2.reason), adapter.Category.Policy_Blocked)
	testing.expect(t, o2.unknown_outcome)

	o3 := adapter.Step_Outcome{reason = .Transport_Failed, category = .Provider_Error}
	settle_http(&o3, .Status)
	testing.expect_value(t, o3.reason, adapter.Reason.Transport_Failed)
}

// The reason rewrite never touches or clears the real Miko facts.
@(test)
test_settle_http_preserves_miko_facts :: proc(t: ^testing.T) {
	m := adapter.Miko_Facts {
		captured        = true,
		attempts        = 1,
		primary         = .Transport,
		close           = .CloseTimeout,
		primary_unknown = true,
		close_unknown   = true,
		stop            = .Absent,
		cause           = .Deadline,
	}
	o := adapter.Step_Outcome{reason = .Transport_Failed, category = .Provider_Error, miko = m}
	settle_http(&o, .Idle_Timeout)
	testing.expect_value(t, o.reason, adapter.Reason.Timed_Out)
	testing.expect_value(t, o.miko, m)
	settle_http(&o, .Revoked)
	testing.expect_value(t, o.miko, m)
}

@(test)
test_public_table_is_exact :: proc(t: ^testing.T) {
	want := [5]struct {
		route: adapter.Route,
		base:  string,
	} {
		{.Cursor_Api, "https://api.cursor.com/v0"},
		{.OpenAi, "https://api.openai.com/v1"},
		{.Anthropic, "https://api.anthropic.com/v1"},
		{.Gemini, "https://generativelanguage.googleapis.com/v1beta"},
		{.OpenRouter, "https://openrouter.ai/api/v1"},
	}
	for w in want {
		row, ok := endpoint_of(w.route)
		testing.expect(t, ok)
		testing.expect_value(t, row.public_base, w.base)
		testing.expect_value(t, row.route, w.route)
	}
	for r in ([]adapter.Route{.Unspecified, .Claude_Code, .Codex, .Antigravity, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}) {
		_, ok := endpoint_of(r)
		testing.expect(t, !ok)
	}
	// The public transport is not implemented, so nothing can enable it by data alone.
	testing.expect(t, !PUBLIC_TRANSPORT_READY)
}

// The shared profile package must agree with the adapter predicate and the
// endpoint table for every route and every probe, including non-HTTP routes.
@(test)
test_turnprofile_agrees_with_adapter_and_table :: proc(t: ^testing.T) {
	probes := []string {
		"", "m", "m-1", "gpt-4.1_mini", "a/b", "a/b/c", "/a", "a/", "a//b", "a/./b", "a/../b", ".", "..", ".x", "x.",
		"m:1", "m 1", "m\x00", "m\n", "m\xc3\xa9", "m\\n", "A-Z_0.9", "vendor/model-1.2",
	}
	all := []adapter.Route{.Unspecified, .Claude_Code, .Codex, .Antigravity, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp, .Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}
	for route in all {
		p := profile_of_route(route)
		row, known := endpoint_of(route)
		testing.expect_value(t, p != .None, known)
		if known {
			testing.expect_value(t, turnprofile.base_of(p), row.public_base)
		} else {
			testing.expect_value(t, turnprofile.base_of(p), "")
		}
		for s in probes {
			testing.expectf(t, turnprofile.model_valid(p, s) == adapter.http_model_valid(route, s), "%v %q", route, s)
		}
		long: [129]u8
		for i in 0 ..< len(long) {
			long[i] = 'a'
		}
		for n in ([]int{127, 128, 129}) {
			s := string(long[:n])
			testing.expect_value(t, turnprofile.model_valid(p, s), adapter.http_model_valid(route, s))
		}
	}
}
