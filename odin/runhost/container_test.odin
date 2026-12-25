#+test
#+build darwin
package runhost

import "core:crypto/sha2"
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

	agent := grant_fingerprint(false, {})
	testing.expect_value(t, container_fingerprint(ENDPOINT, "", false, false, {}),
		digest_of("noko-container-grant-1", length, ENDPOINT, string(agent[:])))
	commands := command_fingerprint("/w", true, grant)
	testing.expect_value(t, container_fingerprint(ENDPOINT, "/w", true, true, grant),
		digest_of("noko-container-grant-1", length, ENDPOINT, string(commands[:])))

	base := container_fingerprint(ENDPOINT, "/w", true, true, grant)
	other := grant
	other.model = "n"
	testing.expect(t, base != container_fingerprint("unix:///b.sock", "/w", true, true, grant))
	testing.expect(t, base != container_fingerprint(ENDPOINT, "/x", true, true, grant))
	testing.expect(t, base != container_fingerprint(ENDPOINT, "/w", false, true, grant))
	testing.expect(t, base != container_fingerprint(ENDPOINT, "/w", true, false, grant))
	testing.expect(t, base != container_fingerprint(ENDPOINT, "/w", true, true, other))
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
