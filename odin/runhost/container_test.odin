#+test
#+build darwin
package runhost

import "core:crypto/sha2"
import "core:mem"
import "core:slice"
import "core:testing"
import crun "../containerrun"
import fr "../flowrun"
import rs "../runstate"

@(test)
container_flag_is_stripped_exactly :: proc(t: ^testing.T) {
	buf: [32]string
	Row :: struct {input, output: []string}
	rows := [?]Row{
		{{"--store", "/s", "--containers", "--authorize-launch", "f"}, {"--store", "/s", "f"}},
		{{"--containers", "--commands", "/w", "--authorize-launch"}, {"--commands", "/w", "--authorize-launch"}},
		{{"--claude", "/c", "--containers", "--authorize-launch"}, {"--claude", "/c", "--authorize-launch"}},
		// With an agent or commands the later parser judges the consent.
		{{"--containers", "--claude", "/c"}, {"--claude", "/c"}},
	}
	for row in rows {
		out, found, ok := strip_containers(row.input, &buf)
		testing.expectf(t, ok && found && slice.equal(out, row.output), "%v gave %v", row.input, out)
	}
	plain := []string{"--store", "/s", "--authorize-launch"}
	out, found, ok := strip_containers(plain, &buf)
	testing.expect(t, ok && !found && slice.equal(out, plain))
	for bad in ([?][]string{
		{"--containers"},
		{"--containers", "f"},
		{"--containers", "--authorize-launch", "--authorize-launch"},
		{"--containers", "--containers", "--authorize-launch"},
	}) {
		_, _, good := strip_containers(bad, &buf)
		testing.expectf(t, !good, "%v admitted", bad)
	}
}

// SHA-256 computed here, apart from the product.
@(private = "file")
digest_of :: proc(parts: ..string) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in parts {sha2.update(&ctx, transmute([]u8)part)}
	sha2.final(&ctx, out[:])
	return
}

@(test)
container_fingerprint_binds_every_part :: proc(t: ^testing.T) {
	ENDPOINT :: "unix:///a.sock" // 14 bytes
	testing.expect_value(t, len(ENDPOINT), 14)
	length := "\x0e\x00\x00\x00"
	grant := fr.Grant{model = "m"}

	// One section: kind byte 9, its payload length 18, then f(endpoint).
	alone := Request{containers = true}
	testing.expect_value(t, seal_of_request(alone, ENDPOINT),
		digest_of("noko-step-grant-1", "\x09", "\x12\x00\x00\x00", length, ENDPOINT))

	req := Request{containers = true, commands = true, command_dir = "/w", has_grant = true, grant = grant}
	base := seal_of_request(req, ENDPOINT)
	other := req
	other.grant.model = "n"
	testing.expect(t, base != seal_of_request(req, "unix:///b.sock"))
	moved := req
	moved.command_dir = "/x"
	testing.expect(t, base != seal_of_request(moved, ENDPOINT))
	no_commands := req
	no_commands.commands, no_commands.command_dir = false, ""
	testing.expect(t, base != seal_of_request(no_commands, ENDPOINT))
	no_agent := req
	no_agent.has_grant = false
	testing.expect(t, base != seal_of_request(no_agent, ENDPOINT))
	testing.expect(t, base != seal_of_request(other, ENDPOINT))
}

@(test)
container_requests_exclude_other_modes :: proc(t: ^testing.T) {
	testing.expect(t, container_request_ok({op = .Run, containers = true}))
	testing.expect(t, container_request_ok({op = .Resume, containers = true, commands = true, command_dir = "/w"}))
	bad := [?]Request{
		{op = .Status},
		{op = .Continue},
		{op = .Cancel},
		{op = .Run, pause_uncertain = true},
		{op = .Run, profile_mode = true},
		{op = .Run, progress = {enabled = true}},
		{op = .Run, has_snapshot = true},
		{op = .Run, inputs = {n_pairs = 1}},
		{op = .Run, inputs = {n_dependencies = 1}},
		{op = .Run, durable_window = true},
		{op = .Run, allow_model = "m"},
	}
	for req, i in bad {
		testing.expectf(t, !container_request_ok(req), "request %d admitted", i)
	}
}

@(test)
container_names_differ_by_ticket_and_binding :: proc(t: ^testing.T) {
	binding: [BINDING_BYTES]u8
	for &b, i in binding {b = u8(i)}
	key := rs.Key{ticket = {run_id = 7, serial = 2, step = 1, wave = 0, item = 0}, attempt = 1}
	name_of :: proc(binding: []u8, key: rs.Key) -> [crun.NAME_BYTES]u8 {
		name: [crun.NAME_BYTES]u8
		container_name(&name, binding, key)
		return name
	}
	base := name_of(binding[:], key)
	// The first 16 bytes of the digest of the stated bytes, as hexadecimal.
	want := digest_of("noko-container-name-1", string(binding[:]),
		"\x02\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00")
	hex := "0123456789abcdef"
	testing.expect_value(t, string(base[:5]), "noko-")
	for i in 0 ..< 16 {
		testing.expect(t, base[5 + 2 * i] == hex[want[i] >> 4] && base[6 + 2 * i] == hex[want[i] & 15])
	}
	retry := key
	retry.attempt = 2
	testing.expect(t, name_of(binding[:], retry) == base)
	changed := [?]rs.Key{key, key, key, key}
	changed[0].ticket.serial = 3
	changed[1].ticket.step = 2
	changed[2].ticket.wave = 1
	changed[3].ticket.item = 1
	for other, i in changed {
		testing.expectf(t, name_of(binding[:], other) != base, "part %d is not bound", i)
	}
	sealed := binding
	sealed[0] ~= 1
	testing.expect(t, name_of(sealed[:], key) != base)
}

@(private = "file")
failure_of :: proc(evidence: string, dst: []u8) -> (string, bool) {
	text := evidence
	n, ok := container_failure_text(transmute([]u8)text, dst)
	return string(dst[:n]), ok
}

@(test)
container_failures_hold_no_output :: proc(t: ^testing.T) {
	dst: [COMMAND_METADATA_BYTES + 1]u8
	got, ok := failure_of(`{"status":"exited","code":3,"stdoutBytes":6,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":"canary"}`, dst[:])
	testing.expect(t, ok)
	testing.expect_value(t, got, `{"status":"exited","code":3,"stdoutBytes":6,"stdoutTruncated":false,"stdoutReplaced":false}`)
	got, ok = failure_of(`{"status":"engine_failed","stage":"run"}`, dst[:])
	testing.expect(t, ok)
	testing.expect_value(t, got, `{"status":"engine_failed","stage":"run"}`)
	_, ok = failure_of("canary", dst[:])
	testing.expect(t, !ok)
}

@(private = "file")
refuse_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		(^int)(data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

// The preflight stops here, before any engine probe, so the reported reason is
// the one of the pin. The fixture is the system shell, a root-owned program.
@(test)
a_failed_runner_copy_is_out_of_memory_and_pins_nothing :: proc(t: ^testing.T) {
	s, serr := new(Session)
	if !testing.expect(t, serr == nil) {return}
	defer free(s)
	attempts := 0
	s.a = mem.Allocator{procedure = refuse_memory, data = &attempts}
	out: Report
	testing.expect(t, !container_pin_runner(s, &out, 0, "/bin/sh"))
	testing.expect_value(t, string(out.code[:out.code_len]), "out_of_memory")
	testing.expect(t, attempts == 1 && !out.container.set && s.container.pins[0].runner == "")

	// An untrusted path keeps its own reason.
	out = {}
	attempts = 0
	testing.expect(t, !container_pin_runner(s, &out, 0, "relative"))
	testing.expect_value(t, string(out.code[:out.code_len]), "container_unavailable")
	testing.expect(t, out.container.set && out.container.reason == "runner_untrusted" && attempts == 0)

	// A healthy pin owns its copy.
	s.a = context.allocator
	out = {}
	testing.expect(t, container_pin_runner(s, &out, 0, "/bin/sh") && out.code_len == 0)
	testing.expect_value(t, s.container.pins[0].runner, "/bin/sh")
	delete(s.container.pins[0].runner, s.a)
	s.container.pins[0].runner = ""
}
