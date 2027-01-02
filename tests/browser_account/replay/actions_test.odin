package main

import "core:testing"
import lw "noko:localweb"

drive :: proc(t: ^testing.T, g: ^lw.Account_Guard, input: Input, expected: lw.Account_Result) {
	result, known := apply(g, input)
	testing.expectf(t, known && result == expected, "%v: got %v, expected %v", input, result, expected)
}

live_guard :: proc(t: ^testing.T) -> lw.Account_Guard {
	g := lw.account_init()
	drive(t, &g, {"parse", "valid", "none"}, .parsed)
	drive(t, &g, {"mount", "isolated", "none"}, .mounted_public_only)
	drive(t, &g, {"preflight", "absent", "none"}, .checked)
	drive(t, &g, {"bind", "exact", "none"}, .bound)
	drive(t, &g, {"elect", "acquired", "none"}, .elected)
	drive(t, &g, {"publish", "commit", "none"}, .published)
	drive(t, &g, {"announce", "sent", "none"}, .ready_numeric)
	return g
}

disabled_observer :: proc(t: ^testing.T, g: ^lw.Account_Guard, observer: string) {
	before := g^
	drive(t, g, {observer, "busy", "none"}, .disabled)
	testing.expect_value(t, g^, before)
}

@(test)
account_replay_disabled_lock_cuts_preserve_guard :: proc(t: ^testing.T) {
	g := live_guard(t)
	disabled_observer(t, &g, "frame_lock")
	disabled_observer(t, &g, "send_lock")
	drive(t, &g, {"route", "health", "numeric"}, .selected_health)
	disabled_observer(t, &g, "send_lock")
	drive(t, &g, {"frame", "complete_zero", "none"}, .queued)
	disabled_observer(t, &g, "route_lock")
	disabled_observer(t, &g, "frame_lock")
}

@(test)
account_replay_restored_pin_cannot_resume_a_partial_send :: proc(t: ^testing.T) {
	g := live_guard(t)
	drive(t, &g, {"route", "root_matching_origin", "numeric"}, .selected_numeric_document)
	drive(t, &g, {"frame", "complete_empty_chunked", "none"}, .queued)
	testing.expect_value(t, lw.account_send_permission(g), lw.Account_Effect.numeric_document_bytes)
	drive(t, &g, {"send", "partial", "none"}, .partial)
	testing.expect_value(t, lw.account_send_permission(g), lw.Account_Effect.numeric_document_bytes)
	drive(t, &g, {"replace", "replaced", "none"}, .changed)
	testing.expect_value(t, lw.account_send_permission(g), lw.Account_Effect.none)
	drive(t, &g, {"send", "complete", "none"}, .authority_lost)
	drive(t, &g, {"restore", "record", "none"}, .restored)
	testing.expect(t, g.lost && g.phase == .drain && g.slot == .empty && g.effect == .none)
	testing.expect_value(t, lw.account_send_permission(g), lw.Account_Effect.none)
	before := g
	drive(t, &g, {"send", "complete", "none"}, .disabled)
	testing.expect_value(t, g, before)
}

@(test)
account_replay_refuses_unknown_operands_without_applying_them :: proc(t: ^testing.T) {
	g := live_guard(t)
	for input in ([?]Input{
		{"init", "none", "none"}, {"route", "health", "loopback"}, {"route", "unknown_route", "numeric"},
		{"pins", "unknown_pin", "none"}, {"control", "checked", "numeric"},
		{"stop", "unknown", "none"}, {"send", "write_error", "none"},
	}) {
		before := g
		_, known := apply(&g, input)
		testing.expectf(t, !known && g == before, "applied malformed input %v", input)
	}
}

@(test)
account_replay_head_errors_remain_distinct_on_both_host_spellings :: proc(t: ^testing.T) {
	Case :: struct { arg: string, result: lw.Account_Result }
	cases := [?]Case{
		{"invalid_head", .invalid_head}, {"too_many_headers", .too_many_headers},
		{"invalid_host", .invalid_host}, {"invalid_path", .invalid_path},
		{"invalid_origin", .invalid_origin}, {"invalid_csrf", .invalid_csrf},
		{"invalid_profile", .invalid_profile}, {"invalid_bearer", .invalid_bearer},
		{"media_type", .media_type}, {"body_too_large", .body_too_large},
		{"method_not_allowed", .method_not_allowed},
	}
	g := live_guard(t)
	for host in ([?]string{"numeric", "localhost"}) {
		for test_case in cases {
			drive(t, &g, {"route", test_case.arg, host}, test_case.result)
			testing.expect(t, g.phase == .live && g.slot == .empty && g.effect == .none)
		}
	}
}
