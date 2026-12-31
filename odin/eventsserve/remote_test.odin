#+test
package eventsserve

import "core:testing"

@(test)
remote_switches_are_single_use_and_require_stdin :: proc(t: ^testing.T) {
	for args in ([][]string{
		{"emit", "inbox", "--remote-sources"}, {"serve", "--chat-replies"},
		{"serve", "--source-grants", "--remote-sources"},
		{"serve", "--source-grants", "--remote-sources", "--remote-sources", "--runtime-environment-channel", "stdin"},
		{"serve", "--source-grants", "--remote-sources", "--runtime-environment-channel", "stdin", "--mock-scenario", "fixture"},
	}) {
		_, fault := parse_args(args)
		testing.expect(t, fault.reason != "")
	}
	opts, fault := parse_args({"serve", "--source-grants", "--remote-sources", "--runtime-environment-channel", "stdin", "--dry-run"})
	testing.expect(t, fault.reason == "" && opts.remote_sources && opts.read_only)
}

@(test)
remote_frame_values_visit_only_after_full_validation :: proc(t: ^testing.T) {
	State :: struct { calls: int, name_ok, null_ok: bool }
	receive :: proc(user: rawptr, generation: u64, values: []Environment_Value) -> bool {
		state := (^State)(user)
		state.calls += 1
		state.name_ok = generation == 2 && len(values) == 2 && values[0].name == "SLOT" &&
			values[0].value == "12:fixture" && !values[0].is_null
		state.null_ok = len(values) == 2 && values[1].name == "REVOKED" && values[1].is_null
		return true
	}
	state: State
	generation: u64 = 1
	a := context.allocator
	bad := `{"generation":2,"values":{"SLOT":"12:fixture","REVOKED":true}}`
	testing.expect(t, !apply_environment_values(transmute([]u8)bad, &generation, a, receive, &state))
	testing.expect(t, generation == 1 && state.calls == 0)
	exact := `{"generation":2,"values":{"SLOT":"12:fixture","REVOKED":null}}`
	testing.expect(t, apply_environment_values(transmute([]u8)exact, &generation, a, receive, &state))
	testing.expect(t, generation == 2 && state.calls == 1 && state.name_ok && state.null_ok)
	testing.expect(t, !apply_environment_values(transmute([]u8)exact, &generation, a, receive, &state))
	testing.expect_value(t, state.calls, 1)
}

@(test)
remote_checkpoints_require_contiguous_typed_positions :: proc(t: ^testing.T) {
	testing.expect(t, remote_advances(.Telegram_Updates, {}, {1, "0"}))
	testing.expect(t, remote_advances(.Telegram_Updates, {1, "9"}, {2, "10"}))
	testing.expect(t, !remote_advances(.Telegram_Updates, {1, "9"}, {3, "11"}))
	testing.expect(t, !remote_advances(.Telegram_Updates, {1, "9"}, {2, "09"}))
	testing.expect(t, !remote_advances(.Discord_Messages, {1, "9"}, {2, "18446744073709551616"}))
	testing.expect(t, !remote_advances(.Slack_History, {5, "10.01"}, {6, "10.010"}))
	testing.expect(t, remote_advances(.Slack_History, {5, "10.09999"}, {6, "10.1"}))
	testing.expect(t, !remote_advances(.Matrix_Sync, {1, "opaque"}, {2, "opaque"}))
	testing.expect(t, remote_frame_authority("127.0.0.1:8443"))
	for value in ([]string{"127.00.0.1:8443", "256.0.0.1:8443", "127.0.0.1:0", "127.0.0.1:65536", "localhost:8443"}) {
		testing.expect(t, !remote_frame_authority(value))
	}
}

@(test)
remote_relay_checkpoints_bind_the_settled_event_identity :: proc(t: ^testing.T) {
	digest :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	next_digest :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdee"
	first := Remote_Position{1, "relay:" + digest}
	second := Remote_Position{2, "relay:" + next_digest}
	for op in ([?]Remote_Operation{.Relay_Stream, .Relay_Verify}) {
		testing.expect(t, remote_position_valid(op, {1, digest}, "relay"))
		testing.expect(t, remote_advances(op, {}, first, "relay"))
		testing.expect(t, remote_advances(op, first, second, "relay"))
		testing.expect(t, !remote_position_valid(op, {1, ":" + digest}, "relay"))
		testing.expect(t, !remote_position_valid(op, {1, "relay:" + digest + "a"}, "relay"))
		testing.expect(t, !remote_position_valid(op, first, "other"))
		testing.expect(t, !remote_advances(op, first, {2, first.token}, "relay"))
		testing.expect(t, !remote_advances(op, first, {3, second.token}, "relay"))
	}
}
