#+test
package homeassistant

import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import secret "../secret"
import transport "../transport"
import fp "../../flowplan"

@(private)
FIXTURE_POLICY :: string(`{"version":1,"generation":7,"snapshot":"0123456789abcdef0123456789abcdef/fixture/3","revision":"2020202020202020202020202020202020202020202020202020202020202020","origin":"https://assistant.fixture.test","credentialRef":"NOKO_HOME_ASSISTANT_TOKEN","entities":["light.desk","light.kitchen","light_strip.desk"],"services":["light.turn_on"],"allowConfig":false,"timeoutSeconds":8}`)

@(private)
fixture_view :: proc(grant: ^Grant, operation: fp.Home_Operation) -> fp.Home_View {
	view := fp.Home_View{
		operation = operation, authority = {0 = 1}, workflow_id = "fixture", sequence = 3,
		revision = grant.revision, grant_digest = grant.digest, instance = {0 = 1}, timeout_seconds = 10,
	}
	return view
}

@(test)
strict_policy_and_named_origin :: proc(t: ^testing.T) {
	mem_buf: [65536]u8
	arena: mem.Arena
	mem.arena_init(&arena, mem_buf[:])
	a := mem.arena_allocator(&arena)
	g, valid := decode_grant(transmute([]u8)FIXTURE_POLICY, a)
	testing.expect(t, valid && g.digest != {} && g.host == "assistant.fixture.test" && g.service_count == 1)
	for text in ([8]string{
		`{"version":1,"vers\u0069on":1}`, `{"extra":0,` + FIXTURE_POLICY[1:],
		`{"generation":0,` + FIXTURE_POLICY[1:], FIXTURE_POLICY[:len(FIXTURE_POLICY)-1] + ",}",
		`{"version":18446744073709551617}`, `{"version":"\ud800"}`,
		`{"version":1e999}`, FIXTURE_POLICY + "true",
	}) {
		mem.arena_free_all(&arena)
		bad, accepted := decode_grant(transmute([]u8)text, a)
		testing.expect(t, !accepted && bad.digest == {})
	}
	for origin in ([10]string{
		"http://assistant.fixture.test", "https://user@assistant.fixture.test", "https://127.0.0.1",
		"https://assistant.fixture.test:443", "https://assistant.fixture.test/api",
		"https://assistant.fixture.test?query", "https://assistant.fixture.test#frag",
		"https://Assistant.fixture.test", "https://assistant.fixture.test.", "https://assistant.local",
	}) {
		_, ok := origin_host(origin)
		testing.expectf(t, !ok, "accepted origin %s", origin)
	}
}

@(test)
complete_service_membership_and_target_syntax :: proc(t: ^testing.T) {
	buf: [65536]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	a := mem.arena_allocator(&arena)
	g, valid := decode_grant(transmute([]u8)FIXTURE_POLICY, a)
	testing.expect(t, valid)
	bound := fixture_view(&g, .Service)
	bound.domain, bound.service = "light", "turn_on"
	bound.target = `{"entity_id":["light.desk"," light.kitchen "]}`
	bound.data = `{"z":2,"a":{"z":3,"a":1}}`
	testing.expect(t, authorize(bound, &g, a))
	for row in ([8]struct{target, data, service: string}{
		{`{"entity_id":"light.desk"}`, `{"entity_\u0069d":"light.desk"}`, "turn_on"},
		{`{"device_id":"peers","entity_id":"light.desk"}`, "", "turn_on"},
		{`{"entity_id":["light.desk","light.other"]}`, "", "turn_on"},
		{`{"entity_id":"all"}`, "", "turn_on"},
		{`{"entity_id":"light.desk"}`, `{"options":{"area_id":"upstairs"}}`, "turn_on"},
		{`{"entity_id":"light.desk"}`, `{"brightness":2,"brightnes\u0073":3}`, "turn_on"},
		{`{"entity_id":"light.desk"}`, "", "turn_off"},
		{"null", `{"entity_id":[]}`, "turn_on"},
	}) {
		view := bound
		view.target, view.data, view.service = row.target, row.data, row.service
		testing.expect(t, !authorize(view, &g, a))
	}
	wrong := bound
	wrong.revision[0] ~= 1
	testing.expect(t, !authorize(wrong, &g, a))
	testing.expect(t, !authorize(fixture_view(&g, .Config), &g, a))
}

@(test)
filter_before_limit_and_redact_decoded_keys_values_and_labels :: proc(t: ^testing.T) {
	buf: [131072]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	a := mem.arena_allocator(&arena)
	g, valid := decode_grant(transmute([]u8)FIXTURE_POLICY, a)
	testing.expect(t, valid)
	view := fixture_view(&g, .States)
	view.limit, view.domain, view.context_json = 1, "light", `{"echo":"sec\u0072et-xyz"}`
	req, allowed := prepare(view, &g, a)
	testing.expect(t, allowed)
	text := `[null,{},{"entity_id":"light.other"},{"entity_id":"light_strip.desk"},` +
		`{"entity_id":"light.desk","sec\u0072et-xyz":"prefix-secret-xyz"},{"entity_id":"light.kitchen"}]`
	parsed, ok := parse_json(text, a)
	testing.expect(t, ok)
	out: [4096]u8
	n, good := result_json(parsed, view, &req, &g, "secret-xyz", out[:], a)
	testing.expect(t, good && !strings.contains(string(out[:n]), "secret-xyz"))
	testing.expect_value(t, string(out[:n]),
		`{"payload":{"context":{"echo":"[REDACTED]"},"homeAssistant":{"count":1,"matched":2,"operation":"states","states":[{"[REDACTED]":"prefix-[REDACTED]","entity_id":"light.desk"}],"truncated":true}},"when":{"always":true}}`)
	view = fixture_view(&g, .State)
	view.entity_id = "light.desk"
	req, allowed = prepare(view, &g, a)
	testing.expect(t, allowed)
	parsed, ok = parse_json(`{"entity_id":"light.desk","state":"secret-xyz"}`, a)
	testing.expect(t, ok)
	n, good = result_json(parsed, view, &req, &g, "secret-xyz", out[:], a)
	testing.expect(t, good && strings.contains(string(out[:n]), "state__redacted_"))
	parsed, ok = parse_json(`{"entity_id":"light.desk","secret-xyz":1,"[REDACTED]":2}`, a)
	testing.expect(t, ok)
	n, good = result_json(parsed, view, &req, &g, "secret-xyz", out[:], a)
	testing.expect(t, !good && n == 0)
	_, ok = parse_json(`{"a":1,"\u0061":2}`, a)
	testing.expect(t, !ok)
}

@(private)
Failure_Probe :: struct {
	backing: mem.Allocator,
	attempts, fail_at: int,
}

@(private)
fail_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr,
	old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	probe := (^Failure_Probe)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		probe.attempts += 1
		if probe.attempts == probe.fail_at {return nil, .Out_Of_Memory}
	}
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
grant_and_request_refuse_on_every_failed_allocation :: proc(t: ^testing.T) {
	buf: [65536]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	probe := Failure_Probe{backing = mem.arena_allocator(&arena)}
	a := mem.Allocator{fail_allocator, &probe}
	grant, ok := decode_grant(transmute([]u8)FIXTURE_POLICY, a)
	testing.expect(t, ok)
	grant_allocs := probe.attempts
	for failure in 1..=grant_allocs {
		mem.arena_free_all(&arena)
		probe.attempts, probe.fail_at = 0, failure
		rejected, accepted := decode_grant(transmute([]u8)FIXTURE_POLICY, a)
		testing.expectf(t, !accepted && rejected.digest == {}, "grant accepted after allocation %d failed", failure)
	}
	mem.arena_free_all(&arena)
	probe.attempts, probe.fail_at = 0, 0
	grant, ok = decode_grant(transmute([]u8)FIXTURE_POLICY, a)
	testing.expect(t, ok)
	view := fixture_view(&grant, .Service)
	view.domain, view.service, view.target = "light", "turn_on", `{"entity_id":["light.desk","light.kitchen"]}`
	view.data, view.context_json = `{"brightness":1}`, `{"x":[1,true,null]}`
	cut := mem.begin_arena_temp_memory(&arena)
	probe.attempts = 0
	testing.expect(t, authorize(view, &grant, a))
	allocations := probe.attempts
	mem.end_arena_temp_memory(cut)
	for failure in 1..=allocations {
		cycle := mem.begin_arena_temp_memory(&arena)
		probe.attempts, probe.fail_at = 0, failure
		testing.expectf(t, !authorize(view, &grant, a), "request accepted after allocation %d failed", failure)
		mem.end_arena_temp_memory(cycle)
	}
}


@(private)
Boundary_Probe :: struct {
	checks, reads: int,
	deny_at: int,
}

@(private)
boundary_live :: proc(data: rawptr) -> bool {
	probe := (^Boundary_Probe)(data)
	probe.checks += 1
	return probe.checks < probe.deny_at
}

@(private)
boundary_secret :: proc(data: rawptr, a: mem.Allocator) -> secret.Secret {
	probe := (^Boundary_Probe)(data)
	probe.reads += 1
	token, _ := secret.make_secret("synthetic-boundary-token", a)
	return token
}

@(test)
invalid_or_revoked_dispatch_stops_before_effect :: proc(t: ^testing.T) {
	buf, err := make([]u8, 524288, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(buf)
	arena: mem.Arena
	mem.arena_init(&arena, buf)
	a := mem.arena_allocator(&arena)
	g, valid := decode_grant(transmute([]u8)FIXTURE_POLICY, a)
	if !testing.expect(t, valid) {return}
	view := fixture_view(&g, .Service)
	view.domain, view.service, view.target = "light", "turn_on", `{"entity_id":"light.desk"}`
	out := [4]u8{1, 2, 3, 4}
	boot := time.tick_now()
	stop: transport.Cancel
	for deny_at in ([3]int{1, 2, 3}) {
		cycle := mem.begin_arena_temp_memory(&arena)
		probe := Boundary_Probe{deny_at = deny_at}
		rights := Authority{{&probe, boundary_live}, &stop, boot, time.tick_add(boot, 30*time.Second)}
		_, result := execute(view, &g, rights, {&probe, boundary_secret}, out[:], a, context.allocator)
		testing.expect(t, result == .Stopped && probe.reads == (1 if deny_at == 3 else 0))
		testing.expect(t, out == ([4]u8{1, 2, 3, 4}))
		mem.end_arena_temp_memory(cycle)
	}
	probe := Boundary_Probe{deny_at = 100}
	rights := Authority{{&probe, boundary_live}, &stop, boot, time.tick_add(boot, 30*time.Second)}
	view.service = "turn_off"
	_, result := execute(view, &g, rights, {&probe, boundary_secret}, out[:], a, context.allocator)
	testing.expect(t, result == .Refused && probe.reads == 0 && probe.checks == 0)
}
