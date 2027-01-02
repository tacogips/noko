#+test
package localweb

import "core:fmt"
import "core:testing"

@(test)
account_port_matches_lean_byte_vectors :: proc(t: ^testing.T) {
	Vector :: struct { raw: string, port: u16 }
	for vector in ([?]Vector{
		{"", 0}, {"0", 0}, {"00", 0}, {"01", 0}, {"080", 0},
		{"1", 1}, {"10", 10}, {"79", 79}, {"80", 0}, {"81", 81},
		{"65530", 65530}, {"65535", 65535}, {"65536", 0}, {"65540", 0},
		{"999999999999", 0}, {"+1", 0}, {" 1", 0}, {"1 ", 0},
		{"1\x002", 0}, {"1/", 0}, {"1:", 0}, {"1\x80", 0}, {"\xef\xbc\x91", 0},
		{"4100", 4100},
	}) {
		parsed, ok := account_parse_port(vector.raw)
		testing.expectf(t, parsed == vector.port && ok == (vector.port != 0), "parse %q yielded %v, %v", vector.raw, parsed, ok)
	}
	buf: [5]u8
	for value in 1 ..= 65535 {
		if value == 80 {continue}
		raw := fmt.bprintf(buf[:], "%d", value)
		parsed, ok := account_parse_port(raw)
		if !ok || int(parsed) != value {
			testing.expectf(t, false, "canonical port %d formatted as %q yielded %v, %v", value, raw, parsed, ok)
			return
		}
	}
}

@(private = "file")
account_test_elected :: proc(t: ^testing.T, preflight: Account_Preflight = .absent) -> Account_Guard {
	g := account_init()
	testing.expect_value(t, g.result, Account_Result.initialized)
	testing.expect_value(t, account_parse(&g, .candidate, "4100", "http://localhost:4100"), Account_Result.parsed)
	testing.expect_value(t, account_mount(&g, {}), Account_Result.mounted_public_only)
	testing.expect_value(t, account_preflight(&g, preflight), Account_Result.checked)
	testing.expect_value(t, g.effect, Account_Effect.read_only_preflight)
	testing.expect_value(t, account_bind(&g, .exact, 4100), Account_Result.bound)
	testing.expect_value(t, account_elect(&g, .acquired), Account_Result.elected)
	return g
}

@(private = "file")
account_test_live :: proc(t: ^testing.T) -> Account_Guard {
	g := account_test_elected(t)
	testing.expect(t, account_publish_allowed(g) && !account_announce_allowed(g))
	testing.expect_value(t, account_announce(&g, .sent), Account_Result.disabled)
	testing.expect_value(t, account_publish(&g, .commit), Account_Result.published)
	testing.expect(t, account_announce_allowed(g))
	testing.expect_value(t, account_announce(&g, .sent), Account_Result.ready_numeric)
	return g
}

@(private = "file")
account_test_close :: proc(t: ^testing.T, g: ^Account_Guard) {
	testing.expect_value(t, account_close_control(g), Account_Result.disabled)
	testing.expect_value(t, account_drain(g), Account_Result.drained)
	testing.expect_value(t, account_close_control(g), Account_Result.control_closed)
	testing.expect(t, !g.control && g.listener != .none)
	testing.expect_value(t, account_release(g), Account_Result.disabled)
}

@(test)
account_launch_refusals_preserve_ownership :: proc(t: ^testing.T) {
	for entry in ([?]Account_Entry{.ordinary, .client, .quota, .nonleading}) {
		g := account_init()
		testing.expect_value(t, account_parse(&g, entry), Account_Result.handoff)
		testing.expect(t, g.phase == .outside && g.effect == .none)
		testing.expect_value(t, account_terminal(&g), Account_Result.handoff)
	}

	g := account_init()
	testing.expect_value(t, account_parse(&g, .help), Account_Result.help)
	testing.expect(t, g.phase == .done && g.effect == .none)
	g = account_init()
	testing.expect_value(t, account_parse(&g, .refused), Account_Result.exit_2)
	for origin in ([?]string{
		"http://127.0.0.1:4100", "http://LOCALHOST:4100", "https://localhost:4100", "http://localhost",
		"http://localhost:4101", "http://localhost:04100", "http://localhost:4100/", "http://localhost:4100\x00",
	}) {
		g = account_init()
		testing.expect_value(t, account_parse(&g, .candidate, "4100", origin), Account_Result.exit_2)
		testing.expect(t, g.port == 0 && g.phase == .done && g.origin == .none)
	}

	for conflict in ([?]Account_Mount{
		.store, .grant, .writer, .workers, .settings, .configuration, .editor, .ordinary_console,
		.ordinary_auth, .device, .graphql, .process_read,
	}) {
		g = account_init()
		testing.expect_value(t, account_parse(&g, .candidate, "4100", "http://localhost:4100"), Account_Result.parsed)
		testing.expect_value(t, account_mount(&g, {conflict}), Account_Result.exit_2)
		testing.expect_value(t, account_preflight(&g, .existing), Account_Result.disabled)
		testing.expect(t, g.phase == .done && !g.mixed && g.effect == .none)
	}

	g = account_init()
	account_parse(&g, .candidate, "4100", "http://localhost:4100")
	account_mount(&g, {})
	mounted := g
	testing.expect_value(t, account_preflight(&g, .refused), Account_Result.exit_1)
	testing.expect(t, g.phase == .done && g.effect == .none)

	g = mounted
	account_preflight(&g, .home_initially_absent)
	preflight := g
	for outcome in ([?]Account_Listener{.conflict, .listen_error}) {
		g = preflight
		testing.expect_value(t, account_bind(&g, outcome), Account_Result.exit_1)
		testing.expect(t, g.phase == .done && g.listener == .none && g.record == .absent && !g.control)
	}
	for outcome in ([?]Account_Listener{.exact, .wrong_address, .wrong_family, .endpoint_error, .nonblocking_error}) {
		g = preflight
		testing.expect_value(t, account_bind(&g, outcome, 4101), Account_Result.exit_1)
		want: Account_Listener = .wrong_port if outcome == .exact else outcome
		testing.expect(t, g.phase == .drain && g.listener == want && g.failed && !g.control)
		account_test_close(t, &g)
		testing.expect_value(t, account_unpublish(&g, .checked), Account_Result.left_intact)
		testing.expect_value(t, account_release(&g), Account_Result.exit_1)
	}
	g = preflight
	account_bind(&g, .exact, 4100)
	testing.expect_value(t, account_elect(&g, .refused), Account_Result.exit_1)
	testing.expect(t, g.phase == .drain && !g.control && g.listener == .exact)

	g = account_test_elected(t)
	testing.expect_value(t, account_record_observed(&g, .other), Account_Result.changed)
	testing.expect(t, !account_publish_allowed(g))
	testing.expect_value(t, account_publish(&g, .commit), Account_Result.exit_1)
	account_test_close(t, &g)
	testing.expect(t, !account_cleanup_lock_needed(g) && !account_unlink_allowed(g))
	testing.expect_value(t, account_unpublish(&g, .lock_error), Account_Result.left_intact)
	testing.expect(t, g.record == .foreign_record)
	testing.expect_value(t, account_release(&g), Account_Result.exit_1)
}

@(private = "file")
account_test_navigation :: proc() -> [4]Header {
	return {
		{"Host", "127.0.0.1:4100"}, {"Sec-Fetch-Mode", "navigate"},
		{"Sec-Fetch-Dest", "document"}, {"Sec-Fetch-Site", "none"},
	}
}

@(test)
account_routes_and_frames_are_closed :: proc(t: ^testing.T) {
	g := account_test_live(t)
	scratch: [256]u8
	headers := account_test_navigation()
	head := Account_Head{status = .parsed, method = "GET", target = "/", headers = headers[:], peer_loopback = true}
	for host in ([?]string{"127.0.0.1:4100", "localhost:4100"}) {
		headers[0].value = host
		for target in ([?]string{
			"/?", "/%3f", "/overview", "/api/v1/bootstrap", "/api/v1/runs", "/api/v1/auth/status",
			"/api/v1/auth/device/info", "/api/v1/account/instances", "/api/v1/account/environment",
			"/api/v1/account/other", "/api/v1/settings", "/api/v1/workers",
			"/api/v1/workflow-editor/generations", "/api/v2/reserved", "/unknown",
		}) {
			head.target = target
			testing.expectf(t, account_route(&g, head, true, scratch[:]) == .route_refused, "%s %s", host, target)
			testing.expect(t, g.slot == .empty && g.effect == .none)
		}
		head.method = "POST"
		for target in ([?]string{"/graphql", "/api/v1/auth/login/options", "/api/v1/runs", "/api/v1/account/instances"}) {
			head.target = target
			testing.expectf(t, account_route(&g, head, true, scratch[:]) == .route_refused, "%s POST %s", host, target)
			testing.expect(t, g.slot == .empty && g.effect == .none)
		}
		head.method, head.target = "GET", "/healthz"
		testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.selected_health)
		testing.expect_value(t, account_send_permission(g), Account_Effect.none)
		testing.expect_value(t, account_frame(&g, .complete_zero), Account_Result.queued)
		testing.expect_value(t, account_send_permission(g), Account_Effect.health_bytes)
		testing.expect_value(t, account_send(&g, .complete), Account_Result.complete)
		testing.expect(t, g.slot == .empty && g.effect == .health_bytes)
	}

	head.target = "/"
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.route_refused)
	headers[0].value = "127.0.0.1:4100"
	testing.expect_value(t, account_route(&g, head, false, scratch[:]), Account_Result.route_refused)

	extra: [5]Header
	copy(extra[:], headers[:])
	head.headers = extra[:]
	extra[4] = {"Origin", "http://localhost:4100"}
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.route_refused)
	extra[4].value = "http://127.0.0.1:4100"
	Frame_Case :: struct { input: Account_Frame, result: Account_Result }
	for frame in ([?]Frame_Case{
		{.invalid_frame, .invalid_frame}, {.body_too_large, .body_too_large}, {.surplus, .surplus},
		{.timeout, .timeout}, {.interrupted, .interrupted},
	}) {
		testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.selected_numeric_document)
		testing.expect_value(t, account_frame(&g, frame.input), frame.result)
		testing.expect(t, g.slot == .empty && g.effect == .none)
	}
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.selected_numeric_document)
	testing.expect_value(t, account_frame(&g, .complete_empty_chunked), Account_Result.queued)
	testing.expect_value(t, account_send_permission(g), Account_Effect.numeric_document_bytes)
	testing.expect_value(t, account_send(&g, .partial), Account_Result.partial)
	testing.expect(t, g.slot == .continue_document && g.effect == .numeric_document_bytes)
	testing.expect_value(t, account_send(&g, .complete), Account_Result.complete)

	head.announced = 1
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.body_too_large)
	head.announced = 0
	head.status = .too_many_headers
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.too_many_headers)
	head.status = .invalid_head
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.invalid_head)
	head.status = .parsed
	extra[4] = {"Host", "127.0.0.1:4100"}
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.invalid_host)
	extra[4] = {"Authorization", "Basic x"}
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.invalid_bearer)
}

@(test)
account_lock_stages_and_loss_are_absorbing :: proc(t: ^testing.T) {
	g := account_test_live(t)
	scratch: [256]u8
	headers := account_test_navigation()
	head := Account_Head{status = .parsed, method = "GET", target = "/", headers = headers[:], peer_loopback = true}

	testing.expect_value(t, account_observe(&g, .frame_lock, .busy), Account_Result.disabled)
	testing.expect_value(t, account_observe(&g, .send_lock, .busy), Account_Result.disabled)
	account_record_observed(&g, .missing)
	testing.expect_value(t, account_observe(&g, .route_lock, .busy), Account_Result.busy)
	testing.expect(t, !g.lost && g.record == .removed && g.effect == .none)
	testing.expect_value(t, account_record_observed(&g, .exact), Account_Result.restored)
	testing.expect_value(t, account_observe(&g, .poll, .checked), Account_Result.current)

	public := g
	for route in ([?]string{"/healthz", "/"}) {
		g = public
		head.target = route
		selected: Account_Result = .selected_health if route == "/healthz" else .selected_numeric_document
		testing.expect_value(t, account_route(&g, head, true, scratch[:]), selected)
		testing.expect_value(t, account_observe(&g, .send_lock, .busy), Account_Result.disabled)
		testing.expect_value(t, account_observe(&g, .frame_lock, .busy), Account_Result.busy)
		testing.expect(t, g.phase == .live && g.slot == .empty && g.effect == .none)
		account_route(&g, head, true, scratch[:])
		account_frame(&g, .complete_zero)
		testing.expect_value(t, account_observe(&g, .route_lock, .busy), Account_Result.disabled)
		testing.expect_value(t, account_observe(&g, .frame_lock, .busy), Account_Result.disabled)
		testing.expect_value(t, account_observe(&g, .send_lock, .busy), Account_Result.busy)
		testing.expect(t, g.phase == .live && g.slot == .empty && g.effect == .none)
		account_route(&g, head, true, scratch[:])
		account_frame(&g, .complete_zero)
		account_send(&g, .partial)
		testing.expect_value(t, account_observe(&g, .send_lock, .busy), Account_Result.busy)
		testing.expect(t, g.phase == .live && g.slot == .empty && g.effect == .none)
	}

	head.target = "/"
	for continuation in ([?]bool{false, true}) {
		g = public
		account_route(&g, head, true, scratch[:])
		account_frame(&g, .complete_zero)
		if continuation {account_send(&g, .partial)}
		account_record_observed(&g, .other)
		testing.expect_value(t, account_send_permission(g), Account_Effect.none)
		testing.expect_value(t, account_send(&g, .complete), Account_Result.authority_lost)
		testing.expect(t, g.lost && g.phase == .drain && g.slot == .empty && g.effect == .none)
		testing.expect_value(t, account_record_observed(&g, .exact), Account_Result.restored)
		testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.disabled)
		testing.expect_value(t, account_send_permission(g), Account_Effect.none)
		testing.expect(t, g.lost && g.phase == .drain)
	}

	g = public
	account_route(&g, head, true, scratch[:])
	account_frame(&g, .complete_zero)
	account_pins(&g, {.control_socket})
	testing.expect_value(t, account_observe(&g, .control, .busy), Account_Result.authority_lost)
	testing.expect(t, g.lost && g.slot == .empty && g.effect == .none)
	account_pins(&g, {})
	testing.expect(t, g.phase == .drain && g.lost)
}

@(test)
account_readiness_and_cleanup_recheck_exact_record :: proc(t: ^testing.T) {
	g := account_test_elected(t, .existing)
	account_publish(&g, .commit)
	account_record_observed(&g, .other)
	testing.expect(t, !account_announce_allowed(g))
	testing.expect_value(t, account_announce(&g, .sent), Account_Result.exit_1)
	testing.expect(t, g.lost && g.failed && g.effect == .none)
	account_test_close(t, &g)
	testing.expect(t, account_cleanup_lock_needed(g) && !account_unlink_allowed(g))
	testing.expect_value(t, account_unpublish(&g, .checked), Account_Result.left_intact)
	testing.expect(t, g.record == .replaced)
	testing.expect_value(t, account_release(&g), Account_Result.exit_1)

	g = account_test_live(t)
	testing.expect_value(t, account_stop(&g), Account_Result.stopping)
	account_test_close(t, &g)
	closed := g
	for pin in ([?]Account_Pin{.published_file, .publication_lock, .state_directory}) {
		g = closed
		account_pins(&g, {pin, .control_authority})
		testing.expect(t, g.pins == .cleanup_pin && !account_unlink_allowed(g))
		testing.expect_value(t, account_unpublish(&g, .checked), Account_Result.left_intact)
		testing.expect(t, g.record == .ours)
		testing.expect_value(t, account_release(&g), Account_Result.exit_0)
	}

	for error in ([?]Account_Unpublish{.lock_error, .unlink_error}) {
		g = closed
		testing.expect_value(t, account_unpublish(&g, error), Account_Result.cleanup_error)
		testing.expect(t, g.record == .ours && g.listener == .exact)
		testing.expect_value(t, account_release(&g), Account_Result.exit_1)
	}

	g = closed
	account_pins(&g, {.control_authority})
	testing.expect(t, account_cleanup_lock_needed(g) && account_unlink_allowed(g))
	testing.expect_value(t, account_unpublish(&g, .checked), Account_Result.removed_ours)
	testing.expect(t, g.record == .absent && g.listener == .exact)
	testing.expect_value(t, account_release(&g), Account_Result.exit_0)
	testing.expect(t, g.phase == .done && g.listener == .none)
}

@(test)
account_startup_and_request_cuts_check_fresh_authority :: proc(t: ^testing.T) {
	elected := account_test_elected(t)
	g := elected
	account_record_observed(&g, .other)
	testing.expect_value(t, account_record_observed(&g, .missing), Account_Result.changed)
	testing.expect(t, account_publish_allowed(g))
	account_pins(&g, {.control_directory})
	testing.expect(t, !account_publish_allowed(g))
	testing.expect_value(t, account_publish(&g, .commit), Account_Result.exit_1)
	testing.expect(t, g.lost && g.failed && g.phase == .drain && g.record == .absent)
	for outcome in ([?]Account_Publish{.lock_error, .write_error}) {
		g = elected
		testing.expect_value(t, account_publish(&g, outcome), Account_Result.exit_1)
		testing.expect(t, !g.lost && g.failed && g.phase == .drain && g.record == .absent)
	}
	g = elected
	account_publish(&g, .commit)
	testing.expect_value(t, account_announce(&g, .write_error), Account_Result.exit_1)
	testing.expect(t, !g.lost && g.failed && g.phase == .drain && g.record == .ours)

	live := account_test_live(t)
	headers := account_test_navigation()
	head := Account_Head{status = .parsed, method = "GET", target = "/", headers = headers[:], peer_loopback = true}
	scratch: [256]u8
	g = live
	account_record_observed(&g, .other)
	account_record_observed(&g, .exact)
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.selected_numeric_document)
	testing.expect(t, !g.lost)
	account_record_observed(&g, .missing)
	testing.expect_value(t, account_frame(&g, .complete_zero), Account_Result.authority_lost)
	testing.expect(t, g.lost && g.slot == .empty && g.effect == .none)

	g = live
	account_pins(&g, {.control_lock})
	head.status = .invalid_head
	testing.expect_value(t, account_route(&g, head, true, scratch[:]), Account_Result.authority_lost)
	testing.expect(t, g.lost && g.phase == .drain && g.effect == .none)

	g = live
	head.status = .parsed
	account_route(&g, head, true, scratch[:])
	account_frame(&g, .complete_zero)
	account_record_observed(&g, .other)
	testing.expect_value(t, account_observe(&g, .control, .checked), Account_Result.authority_lost)
	testing.expect(t, g.slot == .empty && g.lost && !g.failed)
	account_record_observed(&g, .exact)
	account_test_close(t, &g)
	testing.expect_value(t, account_unpublish(&g, .checked), Account_Result.removed_ours)
	testing.expect_value(t, account_release(&g), Account_Result.exit_0)
	testing.expect(t, g.lost && g.phase == .done && g.slot == .empty)

	Send_Case :: struct { input: Account_Send, result: Account_Result }
	for outcome in ([?]Send_Case{{.timeout, .timeout}, {.send_error, .send_error}}) {
		g = live
		account_route(&g, head, true, scratch[:])
		account_frame(&g, .complete_zero)
		testing.expect_value(t, account_send(&g, outcome.input), outcome.result)
		testing.expect(t, !g.lost && g.slot == .empty && g.effect == .none)
	}
}
