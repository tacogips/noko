#+test
package runhost

import "core:testing"
import sg "../stepgrant"

@(test)
plugin_flags_leave_a_grant_for_the_next_parser :: proc(t: ^testing.T) {
	Row :: struct {
		rest, out: []string,
		dir:       string,
		found, ok: bool,
	}
	rows := [?]Row {
		{rest = {}, out = {}, ok = true},
		{rest = {"--authorize-launch"}, out = {"--authorize-launch"}, ok = true},
		{rest = {"--plugins", "/p", "--authorize-launch"}, out = {}, dir = "/p", found = true, ok = true},
		{rest = {"--authorize-launch", "--x", "--plugins", "/p"}, out = {"--x"}, dir = "/p", found = true, ok = true},
		// Another grant keeps the authorization for its own parser.
		{rest = {"--plugins", "/p", "--commands", "/c", "--authorize-launch"}, out = {"--commands", "/c", "--authorize-launch"}, dir = "/p", found = true, ok = true},
		{rest = {"--claude", "/c", "--plugins", "/p", "--authorize-launch"}, out = {"--claude", "/c", "--authorize-launch"}, dir = "/p", found = true, ok = true},
		{rest = {"--plugins", "/p"}},
		{rest = {"--plugins", "/p", "--authorize-launch", "--authorize-launch"}},
		{rest = {"--authorize-launch", "--plugins"}},
		{rest = {"--plugins", "relative", "--authorize-launch"}},
		{rest = {"--plugins", "/p", "--plugins", "/q", "--authorize-launch"}},
	}
	for row, i in rows {
		buf: [32]string
		out, dir, found, ok := strip_plugins(row.rest, &buf)
		testing.expectf(t, ok == row.ok, "row %d ok", i)
		if !row.ok {continue}
		testing.expectf(t, found == row.found && dir == row.dir && len(out) == len(row.out), "row %d: %v %q %v", i, found, dir, out)
		if len(out) != len(row.out) {continue}
		for token, j in out {testing.expectf(t, token == row.out[j], "row %d token %d", i, j)}
	}
}

@(test)
the_plugin_fingerprint_covers_base_directory_and_targets :: proc(t: ^testing.T) {
	targets: [2][32]u8
	for &b in targets[0] {b = 0x11}
	for &b in targets[1] {b = 0x22}
	// Computed outside this code from section 4.1 of noko-step-union.md.
	want := [32]u8 {
		0xed, 0xb3, 0x34, 0x8a, 0x1a, 0x8b, 0x2b, 0xd4, 0x1e, 0x10, 0x88, 0x1b, 0x98, 0xe6, 0x04, 0xf5,
		0x93, 0x0b, 0xff, 0x38, 0xee, 0x02, 0xaf, 0x94, 0xa0, 0xb0, 0xe7, 0xf5, 0x04, 0xeb, 0xef, 0xe8,
	}
	req := Request{plugins = true, plugin_dir = "/p"}
	testing.expect_value(t, seal_of_request(req, "", targets[:]), want)

	// The other grants of the run are part of the same value.
	with_agent := req
	with_agent.has_grant, with_agent.grant = true, {model = "m"}
	testing.expect(t, seal_of_request(with_agent, "", targets[:]) != want)
	moved := req
	moved.plugin_dir = "/q"
	testing.expect(t, seal_of_request(moved, "", targets[:]) != want)
	testing.expect(t, seal_of_request(req, "", targets[:1]) != want)
	other := targets
	other[1][0] ~= 1
	testing.expect(t, seal_of_request(req, "", other[:]) != want)
	// An unsorted list is not canonical, so it seals to nothing.
	swapped := [2][32]u8{targets[1], targets[0]}
	scratch: Grant_Scratch
	grant := request_grant(&req, {.Plugin}, "", swapped[:], &scratch)
	_, sealed := sg.seal(&grant)
	testing.expect(t, !sealed)
}

@(test)
plugin_requests_refuse_other_run_modes :: proc(t: ^testing.T) {
	good := Request{op = .Run, plugins = true, plugin_dir = "/p"}
	testing.expect(t, plugin_request_ok(good))
	resume := good
	resume.op = .Resume
	testing.expect(t, plugin_request_ok(resume))
	both := good
	both.commands, both.command_dir = true, "/c"
	testing.expect(t, plugin_request_ok(both))
	testing.expect(t, plugin_request_ok({}))
	testing.expect(t, !plugin_request_ok({plugin_dir = "/p"}))

	bad: [14]Request
	for &r in bad {r = good}
	bad[0].op = .Status
	bad[1].pause_uncertain = true
	bad[2].profile_mode = true
	bad[3].progress.enabled = true
	bad[4].has_snapshot = true
	bad[5].inputs.n_pairs = 1
	bad[6].inputs.n_dependencies = 1
	bad[7].durable_window = true
	bad[8].prompt.has_limit = true
	bad[9].allow_model = "m"
	bad[10].plugin_dir = ""
	bad[11].plugin_dir = "relative"
	bad[12].op = .Cancel
	bad[13].op = .Model_Set
	for r, i in bad {testing.expectf(t, !plugin_request_ok(r), "row %d accepted", i)}
}

@(test)
the_longest_plugin_failure_fits :: proc(t: ^testing.T) {
	plugin := "p23456789012345678901234567890123456789012345678901234567890123"
	action := "a23456789012345678901234567890123456789012345678901234567890123"
	testing.expect(t, len(plugin) == 63 && len(action) == 63)
	row: [COMMAND_METADATA_BYTES]u8
	n := plugin_failure_text(row[:], plugin, action, .Exit, 255)
	testing.expect_value(t, n, 189)
	testing.expect_value(t, string(row[:n]),
		`{"status":"failed","plugin":"p23456789012345678901234567890123456789012345678901234567890123/a23456789012345678901234567890123456789012345678901234567890123","reason":"exit","exitCode":255}`)

	for reason in Plugin_Reason {
		n = plugin_failure_text(row[:], plugin, action, reason, 15)
		testing.expectf(t, n > 0, "%v does not fit", reason)
	}
	n = plugin_failure_text(row[:], "mail", "send", .Signal, 9)
	testing.expect_value(t, string(row[:n]), `{"status":"failed","plugin":"mail/send","reason":"signal","signal":9}`)
	n = plugin_failure_text(row[:], "mail", "send", .Changed, 9)
	testing.expect_value(t, string(row[:n]), `{"status":"failed","plugin":"mail/send","reason":"changed"}`)
	testing.expect_value(t, plugin_failure_text(row[:10], "mail", "send", .Exit, 1), 0)
}

@(test)
a_plugin_start_needs_its_grant :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	testing.expect(t, !step_authority(s, .Plugin, 0, true))
	// The command grant is not a plugin grant.
	s.authority = {.Command}
	testing.expect(t, !step_authority(s, .Plugin, 0, true))
	s.authority = {.Plugin}
	testing.expect(t, step_authority(s, .Plugin, 0, false))
	testing.expect(t, !step_authority(s, .Command, 0, true))
}
