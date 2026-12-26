#+test
package runhost

import "core:testing"

@(private)
GRANT :: []string{"--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp"}

@(private)
argv :: proc(buf: ^[32]string, parts: ..[]string) -> []string {
	n := 0
	for p in parts {
		for s in p {
			buf[n] = s
			n += 1
		}
	}
	return buf[:n]
}

@(test)
progress_pair_before_file_is_accepted :: proc(t: ^testing.T) {
	buf: [32]string
	a := argv(&buf, {"--store", "/tmp/store-p", "--run-id", "5"}, {"--max-steps", "3", "--deadline-ms", "60000"},
		{"--stall-seconds", "5", "--max-replacements", "1"}, GRANT, {"/tmp/flow.json"})
	req, kind := parse_request("run", a)
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, req.progress.enabled && req.progress.stall_s == 5 && req.progress.replacements == 1)
	testing.expect(t, req.file == "/tmp/flow.json" && req.max_steps == 3 && req.deadline_ms == 60000)
	// The pair may sit between the grant options too.
	buf2: [32]string
	b := argv(&buf2, {"--store", "/tmp/store-p", "--run-id", "5"}, {"--authorize-launch", "--claude", "/bin/claude"},
		{"--max-replacements", "0", "--stall-seconds", "9"}, {"--workdir", "/tmp", "--home", "/tmp"}, {"/tmp/flow.json"})
	req, kind = parse_request("run", b)
	testing.expect(t, kind == .Ok && req.progress.enabled && req.progress.replacements == 0 && req.progress.stall_s == 9)
}

@(test)
legacy_run_has_no_progress :: proc(t: ^testing.T) {
	buf: [32]string
	a := argv(&buf, {"--store", "/tmp/store-p", "--run-id", "5"}, GRANT, {"/tmp/flow.json"})
	req, kind := parse_request("run", a)
	testing.expect(t, kind == .Ok && !req.progress.enabled)
}

@(test)
progress_pair_after_file_or_incomplete_is_usage :: proc(t: ^testing.T) {
	bad := [][]string{
		{"--stall-seconds", "5", "--max-replacements", "1"}, // pair only, no FILE
		{"--stall-seconds", "5", "/tmp/flow.json", "--max-replacements", "1"},
		{"/tmp/flow.json", "--stall-seconds", "5", "--max-replacements", "1"},
		{"--stall-seconds", "5", "--max-replacements", "1", "--stall-seconds", "6", "/tmp/flow.json"},
		{"--stall-seconds", "5", "/tmp/flow.json"}, // lone option
		{"--max-replacements", "1", "/tmp/flow.json"},
		{"--stall-seconds", "0", "--max-replacements", "1", "/tmp/flow.json"},
		{"--stall-seconds", "05", "--max-replacements", "1", "/tmp/flow.json"},
		{"--stall-seconds", "5", "--max-replacements", "33", "/tmp/flow.json"},
		{"--stall-seconds", "5", "--max-replacements", "-1", "/tmp/flow.json"},
		{"--stall-seconds", "400", "--max-replacements", "1", "/tmp/flow.json"}, // exceeds the 300s deadline
	}
	for tail in bad {
		buf: [32]string
		a := argv(&buf, {"--store", "/tmp/store-p", "--run-id", "5"}, GRANT, tail)
		_, kind := parse_request("run", a)
		testing.expectf(t, kind == .Usage, "%v must be Usage", tail)
	}
}

@(test)
progress_needs_a_grant_and_rejects_unsupported_combinations :: proc(t: ^testing.T) {
	buf: [32]string
	a := argv(&buf, {"--store", "/tmp/store-p", "--run-id", "5"}, {"--stall-seconds", "5", "--max-replacements", "1"},
		{"/tmp/flow.json"})
	_, kind := parse_request("run", a)
	testing.expect_value(t, kind, Parse_Kind.Usage)

	// Without the progress pair the same model pair parses, so the refusal
	// below comes from the combination alone.
	switching: [32]string
	s := argv(&switching, {"--store", "/tmp/store-p", "--run-id", "5"}, GRANT,
		{"--model", "fixture-switch", "--allow-model", "fixture-switch-alt"}, {"/tmp/flow.json"})
	req, switch_kind := parse_request("run", s)
	testing.expect_value(t, switch_kind, Parse_Kind.Ok)
	testing.expect_value(t, req.allow_model, "fixture-switch-alt")

	buf2: [32]string
	b := argv(&buf2, {"--store", "/tmp/store-p", "--run-id", "5"}, {"--stall-seconds", "5", "--max-replacements", "1"},
		GRANT, {"--model", "fixture-switch", "--allow-model", "fixture-switch-alt"}, {"/tmp/flow.json"})
	_, kind = parse_request("run", b)
	testing.expect_value(t, kind, Parse_Kind.Usage)

	// Profiles are an unsupported combination.
	buf3: [32]string
	c := argv(&buf3, {"--store", "/tmp/store-p", "--run-id", "5"}, {"--stall-seconds", "5", "--max-replacements", "1"},
		GRANT, {"--default-profile", "p"}, {"/tmp/flow.json"})
	_, kind = parse_request("run", c)
	testing.expect_value(t, kind, Parse_Kind.Usage)

	// Resume reads policy from storage only. Status and cancel take no options.
	_, kind = parse_request("resume", {"--store", "/tmp/store-p", "--run-id", "5", "--stall-seconds", "5", "--max-replacements", "1"})
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("status", {"--store", "/tmp/store-p", "--run-id", "5", "--stall-seconds", "5"})
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

@(test)
progress_request_rejects_protocol_routes :: proc(t: ^testing.T) {
	base := Request{
		op = .Run, verb = "run", has_grant = true, deadline_ms = 60000, max_steps = 3,
		progress = {enabled = true, stall_s = 5, replacements = 1},
	}
	testing.expect(t, progress_request_valid(base))
	r := base
	r.grant.route = .Pi_Rpc
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.grant.standalone.active = true
	testing.expect(t, !progress_request_valid(r))
}
