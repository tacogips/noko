#+test
package runhost

// Pure argv checks of `noko workflow rerun` and `noko session lineage`. Parsing
// opens nothing, never echoes input and leaves standalone run, resume and the
// other durable verbs exactly as they were.

import "core:testing"

RERUN_HEAD :: [?]string{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "review"}

@(private)
rerun_tail :: proc(extra: []string, buf: ^[24]string) -> []string {
	head := RERUN_HEAD
	copy(buf[:], head[:])
	copy(buf[len(head):], extra)
	return buf[:len(head) + len(extra)]
}

@(test)
rerun_parse_accepts_the_exact_grammar_without_a_grant :: proc(t: ^testing.T) {
	buf: [24]string
	args, kind := parse_rerun(rerun_tail(nil, &buf))
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, args.root == "/s" && args.child == 8 && args.parent == 7 && args.step_id == "review" && !args.has_grant)
}

@(test)
rerun_parse_takes_the_shared_grant_grammar :: proc(t: ^testing.T) {
	buf: [24]string
	grant := []string{"--authorize-launch", "--claude", "/bin/false", "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"}
	args, kind := parse_rerun(rerun_tail(grant, &buf))
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, args.has_grant && args.grant.executable == "/bin/false" && args.grant.model == "m-1")
}

@(test)
rerun_parse_help_is_only_the_sole_flag :: proc(t: ^testing.T) {
	_, kind := parse_rerun({"--help"})
	testing.expect_value(t, kind, Parse_Kind.Help)
	buf: [24]string
	_, kind = parse_rerun(rerun_tail({"--help"}, &buf))
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_rerun({})
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

@(test)
rerun_parse_refuses_every_malformed_or_extra_input :: proc(t: ^testing.T) {
	bad := [][]string{
		{"--run-id", "8", "--store", "/s", "--from-run", "7", "--from-step", "review"},
		{"--store", "relative", "--run-id", "8", "--from-run", "7", "--from-step", "review"},
		{"--store", "/s/", "--run-id", "8", "--from-run", "7", "--from-step", "review"},
		{"--store", "/s", "--run-id", "08", "--from-run", "7", "--from-step", "review"},
		{"--store", "/s", "--run-id", "0", "--from-run", "7", "--from-step", "review"},
		{"--store", "/s", "--run-id", "7", "--from-run", "7", "--from-step", "review"},
		{"--store", "/s", "--run-id", "8", "--from-run", "-7", "--from-step", "review"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", ""},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "-x"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--from-step", "b"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "extra.json"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--max-steps", "3"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--deadline-ms", "9"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--allow-model", "m"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--profile", "claude"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--default-profile", "claude"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--file", "p.json"},
		{"--store", "/s", "--run-id", "8", "--from-run", "7", "--from-step", "a", "--authorize-launch"},
	}
	for tail, i in bad {
		_, kind := parse_rerun(tail)
		testing.expectf(t, kind == .Usage, "case %d was accepted", i)
	}
}

@(test)
rerun_parse_leaves_existing_durable_verbs_unchanged :: proc(t: ^testing.T) {
	// The word rerun is not a durable verb of process_main.
	_, kind := parse_request("rerun", {"--store", "/s", "--run-id", "8"})
	testing.expect_value(t, kind, Parse_Kind.Usage)
	req, rkind := parse_request("resume", {"--store", "/s", "--run-id", "8"})
	testing.expect(t, rkind == .Ok && req.op == .Resume && req.run_id == 8 && !req.has_grant)
	req, rkind = parse_request("status", {"--store", "/s", "--run-id", "8"})
	testing.expect(t, rkind == .Ok && req.op == .Status)
}

@(test)
lineage_parse_matches_the_status_grammar :: proc(t: ^testing.T) {
	id, root, ok := parse_lineage({"lineage", "8", "--store", "/s"})
	testing.expect(t, ok && id == 8 && root == "/s")
	id, root, ok = parse_lineage({"lineage", "8", "--store", "/s", "--output", "json"})
	testing.expect(t, ok && id == 8)
	bad := [][]string{
		{"lineage", "8", "--store", "/s", "--output", "text"},
		{"lineage", "8", "--store", "/s", "--output"},
		{"lineage", "08", "--store", "/s"},
		{"lineage", "0", "--store", "/s"},
		{"lineage", "8", "--store", "rel"},
		{"lineage", "8", "--root", "/s"},
		{"lineage", "8"},
		{"lineage"},
		{"status", "8", "--store", "/s"},
	}
	for args, i in bad {
		_, _, accepted := parse_lineage(args)
		testing.expectf(t, !accepted, "case %d was accepted", i)
	}
}
