#+test
package runhost

// Pure checks for the sealed model manifest, the persisted history image and
// the model verbs' argv grammar. Process behaviour (argv of real children,
// races, restarts) lives in tests/model_check.py.

import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import "core:testing"

@(private = "file")
test_grant :: proc(model: string) -> fr.Grant {
	return {executable = "/bin/claude", working_dir = "/work", home = "/home", model = model}
}

@(private = "file")
test_identity :: proc() -> rs.Identity {
	return {run_id = 9, definition = arr32(3), policy = arr32(4)}
}

@(private = "file")
agents :: proc(steps: ..u32) -> ms.Mask {
	m: ms.Mask
	for s in steps {
		ms.mask_set(&m, s)
	}
	return m
}

@(test)
manifest_round_trip_and_commitment :: proc(t: ^testing.T) {
	m, ok := manifest_for(test_grant("fixture-switch"), "fixture-switch-alt")
	testing.expect(t, ok)
	buf: [MANIFEST_MAX]u8
	n := manifest_encode(m, buf[:])
	testing.expect(t, n > 0)
	got, dok := manifest_decode(buf[:n])
	testing.expect(t, dok)
	testing.expect_value(t, manifest_base(&got), "fixture-switch")
	testing.expect_value(t, manifest_alt(&got), "fixture-switch-alt")
	// Each fingerprint varies only the model and equals the ordinary one.
	testing.expect(t, got.base_fp == grant_fingerprint(true, test_grant("fixture-switch")))
	testing.expect(t, got.alt_fp == grant_fingerprint(true, test_grant("fixture-switch-alt")))
	testing.expect(t, got.base_fp != got.alt_fp)
	c := manifest_commitment(buf[:n])
	// Any byte of the manifest changes the commitment or fails decoding.
	for i in 0 ..< n {
		bad := buf
		bad[i] ~= 1
		_, bok := manifest_decode(bad[:n])
		testing.expect(t, !bok || manifest_commitment(bad[:n]) != c)
	}
	_, tok := manifest_decode(buf[:n - 1])
	testing.expect(t, !tok)
}

@(test)
manifest_refuses_bad_alternates :: proc(t: ^testing.T) {
	_, ok := manifest_for(test_grant("fixture-switch"), "fixture-switch")
	testing.expect(t, !ok)
	_, ok = manifest_for(test_grant(""), "fixture-switch")
	testing.expect(t, !ok)
	_, ok = manifest_for(test_grant("fixture-switch"), "bad model")
	testing.expect(t, !ok)
	_, ok = manifest_for(test_grant("fixture-switch"), "--flag")
	testing.expect(t, !ok)
}

@(test)
fresh_authority_must_match_every_field :: proc(t: ^testing.T) {
	m, _ := manifest_for(test_grant("a1"), "a2")
	testing.expect(t, manifest_authorizes(&m, test_grant("a1"), "a2"))
	testing.expect(t, !manifest_authorizes(&m, test_grant("a1"), "a3"))
	testing.expect(t, !manifest_authorizes(&m, test_grant("a1"), ""))
	testing.expect(t, !manifest_authorizes(&m, test_grant("a2"), "a1"))
	g := test_grant("a1")
	g.working_dir = "/other"
	testing.expect(t, !manifest_authorizes(&m, g, "a2"))
	g = test_grant("a1")
	g.home = "/other"
	testing.expect(t, !manifest_authorizes(&m, g, "a2"))
	g = test_grant("a1")
	g.executable = "/bin/other"
	testing.expect(t, !manifest_authorizes(&m, g, "a2"))
}

@(test)
history_round_trip_and_corruption :: proc(t: ^testing.T) {
	id := test_identity()
	plan := agents(0, 2, 5)
	h, r := ms.propose({}, 0, agents(2), .Alternate, 4, arr32(7), plan, false)
	testing.expect_value(t, r.outcome, ms.Outcome.Appended)
	h, r = ms.propose(h, 1, agents(0, 5), .Alternate, 9, arr32(8), plan, false)
	testing.expect_value(t, r.outcome, ms.Outcome.Appended)
	buf: [HISTORY_MAX]u8
	n := history_encode(id, h, buf[:])
	testing.expect_value(t, n, HISTORY_HEAD + 2 * HISTORY_ROW + 32)
	got, ok := history_decode(buf[:n], id, plan)
	testing.expect(t, ok)
	testing.expect(t, got == h)
	// Empty history is valid and canonical.
	en := history_encode(id, ms.History{}, buf[:])
	_, eok := history_decode(buf[:en], id, plan)
	testing.expect(t, eok)
	// Every single-byte corruption, truncation and trailing byte is refused.
	n = history_encode(id, h, buf[:])
	for i in 0 ..< n {
		bad := buf
		bad[i] ~= 0x80
		_, bok := history_decode(bad[:n], id, plan)
		testing.expect(t, !bok)
	}
	_, ok = history_decode(buf[:n - 1], id, plan)
	testing.expect(t, !ok)
	extra := buf
	_, ok = history_decode(extra[:n + 1], id, plan)
	testing.expect(t, !ok)
	// Another identity or a plan that lacks a selected step is refused.
	other := id
	other.run_id = 10
	_, ok = history_decode(buf[:n], other, plan)
	testing.expect(t, !ok)
	_, ok = history_decode(buf[:n], id, agents(0, 2))
	testing.expect(t, !ok)
}

@(test)
parse_model_set_grammar :: proc(t: ^testing.T) {
	good := []string{
		"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0",
		"--step", "review", "--step", "revision", "--model", "fixture-switch-alt",
	}
	req, kind := parse_model_request("set", good)
	testing.expect(t, kind == .Ok && req.op == .Model_Set)
	testing.expect_value(t, req.step_count, 2)
	testing.expect_value(t, req.if_revision, u32(0))
	testing.expect_value(t, req.model, "fixture-switch-alt")
	testing.expect_value(t, req.run_id, u64(7))
	_, kind = parse_model_request("inspect", {"--store", "/tmp/s", "--run-id", "7"})
	testing.expect(t, kind == .Ok)
	_, kind = parse_model_request("inspect", {"--help"})
	testing.expect(t, kind == .Help)
	_, kind = parse_model_request("set", {"--help"})
	testing.expect(t, kind == .Help)

	bads := [][]string{
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--model", "m"}, // no step
		{"--store", "/tmp/s", "--run-id", "7", "--step", "a", "--model", "m"}, // no revision
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "a"}, // no model
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "00", "--step", "a", "--model", "m"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "65", "--step", "a", "--model", "m"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "-1", "--step", "a", "--model", "m"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--step", "a", "--model", "m"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--model", "m", "--model", "n"},
		{"--store", "/tmp/s", "--run-id", "07", "--if-revision", "0", "--step", "a", "--model", "m"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--model", "bad model"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "-a", "--model", "m"},
		{"--store", "/tmp/s/", "--run-id", "7", "--if-revision", "0", "--step", "a", "--model", "m"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--model", "m", "--path", "/x"},
		{"--store", "/tmp/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--model"},
	}
	for b, i in bads {
		_, k := parse_model_request("set", b)
		testing.expectf(t, k == .Usage, "case %d must be usage", i)
	}
	_, kind = parse_model_request("inspect", {"--store", "/tmp/s", "--run-id", "7", "--step", "a"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_model_request("show", {"--store", "/tmp/s", "--run-id", "7"})
	testing.expect(t, kind == .Usage)
}

@(test)
parse_allow_model_on_run_and_resume :: proc(t: ^testing.T) {
	grant := []string{
		"--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1",
	}
	run := []string{
		"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w",
		"--home", "/h", "--model", "m1", "--allow-model", "m2", "wf.json",
	}
	req, kind := parse_request("run", run)
	testing.expect(t, kind == .Ok && req.allow_model == "m2" && req.grant.model == "m1" && req.file == "wf.json")
	resume := []string{
		"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w",
		"--home", "/h", "--model", "m1", "--allow-model", "m2",
	}
	req, kind = parse_request("resume", resume)
	testing.expect(t, kind == .Ok && req.allow_model == "m2")
	// Plain grant runs and resumes are untouched.
	plain := []string{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "wf.json"}
	req, kind = parse_request("run", plain)
	testing.expect(t, kind == .Ok && len(req.allow_model) == 0)
	_ = grant
	bads := [][]string{
		// No explicit base model.
		{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--allow-model", "m2", "wf.json"},
		// Alternate equals base.
		{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--allow-model", "m1", "wf.json"},
		// Two alternates.
		{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--allow-model", "m2", "--allow-model", "m3", "wf.json"},
		// Alternate without a grant.
		{"--store", "/tmp/s", "--run-id", "7", "--allow-model", "m2", "wf.json"},
		// Missing or option-looking value.
		{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "wf.json", "--allow-model"},
		{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--allow-model", "--x", "wf.json"},
		// Malformed token.
		{"--store", "/tmp/s", "--run-id", "7", "--authorize-launch", "--claude", "/bin/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--allow-model", "m 2", "wf.json"},
	}
	for b, i in bads {
		_, k := parse_request("run", b)
		testing.expectf(t, k == .Usage, "run case %d must be usage", i)
	}
	_, kind = parse_request("resume", {"--store", "/tmp/s", "--run-id", "7", "--allow-model", "m2"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("status", {"--store", "/tmp/s", "--run-id", "7", "--allow-model", "m2"})
	testing.expect(t, kind == .Usage)
}

@(test)
binding_v2_is_distinct_and_committed :: proc(t: ^testing.T) {
	h := rs.Header{identity = test_identity(), limit = 10, start_ms = 100, deadline_ms = 1000, stall_ms = 0}
	b1, ok1 := build_binding(h, arr16(1), arr32(5))
	b2, ok2 := build_binding_v2(h, arr16(1), arr32(5))
	testing.expect(t, ok1 && ok2)
	testing.expect(t, !binding_is_v2(b1[:]) && binding_is_v2(b2[:]))
	testing.expect(t, b1 != b2)
	_, _, f1, d1 := decode_binding(b1[:])
	_, _, f2, d2 := decode_binding(b2[:])
	testing.expect(t, d1 && d2 && f1 == f2)
	// The magic is covered by the trailing hash: flipping it fails decode.
	flip := b1
	copy(flip[:8], BINDING_MAGIC_V2)
	_, _, _, d3 := decode_binding(flip[:])
	testing.expect(t, !d3)
}
