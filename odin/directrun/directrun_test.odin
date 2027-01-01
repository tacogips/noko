#+test
package directrun

import "core:testing"

@(private = "file")
A :: "0123456789abcdef0123456789abcdef"
@(private = "file")
B :: "fedcba9876543210fedcba9876543210"

@(private = "file")
run_code :: proc(args: ..string) -> Code {
	_, refusal := parse_run(args)
	return refusal.code
}

@(private = "file")
call_code :: proc(args: []string) -> Code {
	_, refusal := parse_workflow_call(args)
	return refusal.code
}

@(test)
admission_precedence_puts_conflicts_first :: proc(t: ^testing.T) {
	all := Argv_Facts{true, true, true, true, true, true}
	testing.expect_value(t, decide_admission(all), Admission.Conflict)
	all.conflict = false
	testing.expect_value(t, decide_admission(all), Admission.Unsupported)
	testing.expect_value(t, decide_admission({}), Admission.Admit)
	testing.expect_value(t, decide_admission({bad_snapshot = true}), Admission.Bad_Snapshot)
}

@(test)
run_routes_and_delegation :: proc(t: ^testing.T) {
	o, r := parse_run({"w.json", "--timeout-ms", "+900", "--max-steps=4"})
	testing.expect_value(t, r.code, Code.None)
	testing.expect_value(t, o.route, Route.Standalone)
	testing.expect_value(t, o.timeout_ms, u64(900))
	buf: [MAX_DELEGATED]string
	tail := delegated_tail(&o, &buf)
	want := [?]string{"--max-steps", "4", "--deadline-ms", "900", "w.json"}
	testing.expect_value(t, len(tail), len(want))
	for v, i in want {testing.expect_value(t, tail[i], v)}

	durable, dr := parse_run({"w.json", "--store", "/s", "--run-id", "7"})
	testing.expect_value(t, dr.code, Code.None)
	testing.expect_value(t, durable.route, Route.Durable)
	tail = delegated_tail(&durable, &buf)
	testing.expect_value(t, tail[0], "--store")
	testing.expect_value(t, tail[len(tail) - 1], "w.json")

	catalog, cr := parse_run({"w", "--store", "/s", "--run-id", "7", "--catalog-snapshot", A + "/w/2", "--var", "a=1", "--var", "a=2"})
	testing.expect_value(t, cr.code, Code.None)
	testing.expect_value(t, catalog.route, Route.Catalog)
	testing.expect_value(t, catalog.n_vars, 2)
	testing.expect_value(t, catalog.snapshot.sequence, i64(2))
	tail = delegated_tail(&catalog, &buf)
	testing.expect_value(t, tail[len(tail) - 1], A + "/w/2")

	for argv in ([?][]string{
		{"daily", "--endpoint", "url", "--submit-stdin", "--output", "json"},
		{"--output=json", "--profile-dir", "/p", "--remote", "alias", "--submit-stdin", "daily"},
		{"daily", "--profile-dir=/p", "--selected", "--submit-stdin", "--output=json"},
	}) {
		submit, sr := parse_run(argv)
		testing.expect(t, sr.code == .None && submit.route == .Submit && submit.reply == .Default)
		testing.expect_value(t, submit.values[.Output], "json")
		alias, ar, claimed := parse_named_alias(argv)
		testing.expect(t, claimed && alias.route == .Submit && alias.reply == .Default)
		testing.expect_value(t, ar, Refusal{.Unsupported, "--output"})
	}

	file, fr := parse_run({"--codex", "/c", "--workdir", "/w", "--authorize-launch", "w.json"})
	testing.expect(t, fr.code == .None && file.route == .Standalone && file.reply == .Default)
}

@(test)
run_refusals :: proc(t: ^testing.T) {
	testing.expect_value(t, run_code("w.json", "--mock-scenario", "m"), Code.Unsupported)
	testing.expect_value(t, run_code("w.json", "--supervisor-mode"), Code.Unsupported)
	testing.expect_value(t, run_code("w.json", "--endpoint", "u"), Code.Unsupported)
	testing.expect_value(t, run_code("w.json", "--stall-timeout-ms", "1"), Code.Unsupported)
	testing.expect_value(t, run_code("w.json", "--variables", "{}"), Code.Unsupported)
	testing.expect_value(t, run_code("w.json", "--allow-dependency", "d"), Code.Unsupported)
	testing.expect_value(t, run_code("w.json", "--mock-scenario", "m", "--continue-session", "s"), Code.Conflict)
	testing.expect_value(t, run_code("w.json", "--timeout-ms", "1", "--deadline-ms", "1"), Code.Conflict)
	testing.expect_value(t, run_code("w.json", "--allow-git-push"), Code.Conflict)
	testing.expect_value(t, run_code("w.json", "--max-steps", "1", "--max-steps", "2"), Code.Conflict)
	testing.expect_value(t, run_code("w.json", "--bogus"), Code.Unknown)
	testing.expect_value(t, run_code("w.json", "--timeout-ms"), Code.Missing_Value)
	testing.expect_value(t, run_code("w.json", "--store", "/s"), Code.Missing_Required)
	testing.expect_value(t, run_code("w.json", "--run-id", "1"), Code.Missing_Required)
	testing.expect_value(t, run_code(), Code.Missing_Required)
	testing.expect_value(t, run_code("w.json", "--claude", "/c"), Code.Partial_Grant)
	testing.expect_value(t, run_code("w.json", "--authorize-launch"), Code.Partial_Grant)
	testing.expect_value(t, run_code("w.json", "--timeout-ms", "0"), Code.Out_Of_Range)
	testing.expect_value(t, run_code("w.json", "--timeout-ms", "86399001"), Code.Out_Of_Range)
	testing.expect_value(t, run_code("w.json", "--max-steps", "257"), Code.Out_Of_Range)
	testing.expect_value(t, run_code("w.json", "--store", "rel", "--run-id", "1"), Code.Out_Of_Range)
	testing.expect_value(t, run_code("w.json", "--store", "/s", "--run-id", "01"), Code.Out_Of_Range)
	testing.expect_value(t, run_code("x", "--store", "/s", "--run-id", "1", "--catalog-snapshot", A + "/w/2"), Code.Invalid_Selection)
	testing.expect_value(t, run_code("--store", "/s", "--run-id", "1", "--catalog-snapshot", A + "/w/02"), Code.Invalid_Selection)

	// Non-named routes retain the first legacy label, even with valid JSON.
	legacy := [?]struct {argv: []string, route: Route, label: string} {
		{{"w.json", "--output=json", "--mock-scenario=m"}, .Standalone, "--output"},
		{{"./daily", "--mock-scenario=m", "--output=json"}, .Standalone, "--mock-scenario"},
		{{"a..b", "--output=json"}, .Standalone, "--output"},
		{{"w.json", "--store=/s", "--run-id=1", "--output=json"}, .Durable, "--output"},
		{{"daily", "--store=/s", "--run-id=1", "--output=json"}, .Durable, "--output"},
		{{"daily", "--store=/s", "--run-id=1", "--catalog-snapshot=" + A + "/daily/2", "--output=json"}, .Catalog, "--output"},
	}
	for row in legacy {
		o, r := parse_run(row.argv)
		alias, ar, claimed := parse_named_alias(row.argv)
		testing.expect(t, o.route == row.route && o.reply == .Default)
		testing.expect(t, claimed && alias.route == row.route && alias.reply == .Default)
		testing.expect_value(t, r, Refusal{.Unsupported, row.label})
		testing.expect_value(t, ar, r)
	}

	submit := [?]struct {argv: []string, refusal: Refusal} {
		{{"daily", "--endpoint", "url", "--output=json"}, {.Unsupported, "--endpoint"}},
		{{"daily", "--output=json", "--endpoint", "url"}, {.Unsupported, "--output"}},
		{{"daily", "--output=json", "--profile-dir=/p"}, {.Missing_Required, "remote selection"}},
		{{"daily", "--output=json", "--submit-stdin"}, {.Missing_Required, "remote selection"}},
		{{"daily", "--output=json", "--selected", "--submit-stdin"}, {.Missing_Required, "--profile-dir"}},
		{{"daily", "--profile-dir=/p", "--remote=alias", "--output=json"}, {.Missing_Required, "--submit-stdin"}},
		{{"daily", "--endpoint=url", "--profile-dir=/p", "--submit-stdin", "--output=json"}, {.Conflict, "remote selection"}},
		{{"daily", "--endpoint=url", "--selected", "--submit-stdin", "--output=json"}, {.Conflict, "remote selection"}},
		{{"daily", "--endpoint=url", "--submit-stdin", "--output=jsonl"}, {.Invalid_Selection, "--output"}},
		{{"daily", "--endpoint=url", "--submit-stdin", "--output"}, {.Invalid_Selection, "--output"}},
		{{"daily", "--endpoint=url", "--submit-stdin", "--output="}, {.Invalid_Selection, "--output"}},
		{{"daily", "--endpoint=url", "--submit-stdin", "--output=json", "--output=json"}, {.Conflict, "--output"}},
		{{"daily", "--endpoint", "--submit-stdin", "--output=json"}, {.Missing_Value, "--endpoint"}},
		{{"daily", "--endpoint=url", "--submit-stdin", "--output=json", "--mock-scenario=m"}, {.Unsupported, "--mock-scenario"}},
	}
	for row in submit {
		o, r := parse_run(row.argv)
		alias, ar, claimed := parse_named_alias(row.argv)
		testing.expect(t, o.route == .Submit && o.reply == .Default)
		testing.expect(t, claimed && alias.route == .Submit && alias.reply == .Default)
		testing.expect_value(t, r, row.refusal)
		testing.expect_value(t, ar, r)
	}
}

@(test)
named_route_takes_a_plain_workflow_id :: proc(t: ^testing.T) {
	route_of :: proc(args: ..string) -> (Route, Code) {
		o, refusal := parse_run(args)
		return o.route, refusal.code
	}
	route, code := route_of("daily")
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, route, Route.Named)
	for operand in ([?]string{"daily.json", "./daily", "/x/daily", "a..b"}) {
		route, _ = route_of(operand)
		testing.expectf(t, route == .Standalone, "%q is not a file route", operand)
	}
	_, code = route_of("daily", "--run-id", "1")
	testing.expect_value(t, code, Code.Missing_Required)
	_, code = route_of("daily", "--codex", "x")
	testing.expect_value(t, code, Code.Unsupported)
	route, code = route_of("daily", "--var", "a=1", "--allow-dependency", "d", "--variables", "{}")
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, route, Route.Named)
	route, code = route_of("daily", "--store", "/s", "--run-id", "1")
	testing.expect_value(t, route, Route.Durable)

	o, r := parse_run({"daily", "--var", "a=1", "--max-steps", "4", "--timeout-ms", "9", "--authorize-launch",
	                   "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m"})
	testing.expect_value(t, r.code, Code.None)
	buf: [MAX_DELEGATED]string
	tail := delegated_tail(&o, &buf)
	want := [?]string{"--max-steps", "4", "--deadline-ms", "9", "--claude", "/c", "--workdir", "/w", "--home", "/h",
	                  "--model", "m", "--authorize-launch"}
	testing.expect_value(t, len(tail), len(want))
	for v, i in want {if i < len(tail) {testing.expect_value(t, tail[i], v)}}

	for argv in ([?][]string{
		{"daily", "--output", "json"}, {"daily", "--output=json"},
		{"--output", "json", "daily"}, {"--output=json", "daily"},
	}) {
		alias, ar, claimed := parse_named_alias(argv)
		testing.expect(t, claimed && ar.code == .None && alias.route == .Named && alias.reply == .Named_JSON)
		testing.expect_value(t, alias.positional[0], "daily")
		testing.expect_value(t, alias.values[.Output], "json")
		testing.expect_value(t, len(delegated_tail(&alias, &buf)), 0)
		// The current top-level CLI must stay closed until it handles Named_JSON.
		staged, refused := parse_run(argv)
		testing.expect(t, staged.route == .Named && staged.reply == .Default)
		testing.expect_value(t, refused, Refusal{.Unsupported, "--output"})
	}

	alias, ar, claimed := parse_named_alias({
		"--variables=@vars.json", "--var", "a=--output=json", "--variables-file", "other.json", "--output=json",
		"--var=a=2", "--allow-dependency", "d", "--allow-dependency=e", "--max-steps=4", "--deadline-ms=+9",
		"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m", "daily",
	})
	testing.expect(t, claimed && ar.code == .None && alias.route == .Named && alias.reply == .Named_JSON)
	testing.expect_value(t, alias.values[.Variables], "@vars.json")
	testing.expect_value(t, alias.values[.Variables_File], "other.json")
	testing.expect_value(t, alias.n_vars, 2)
	testing.expect_value(t, alias.vars[0], "a=--output=json")
	testing.expect_value(t, alias.vars[1], "a=2")
	testing.expect_value(t, alias.n_dependencies, 2)
	testing.expect_value(t, alias.dependencies[0], "d")
	testing.expect_value(t, alias.dependencies[1], "e")
	tail = delegated_tail(&alias, &buf)
	testing.expect_value(t, len(tail), len(want))
	for v, i in want {if i < len(tail) {testing.expect_value(t, tail[i], v)}}

	for argv in ([?][]string{
		{}, {"--help"}, {"-h"}, {"daily"}, {"./daily"}, {"daily.json"},
		{"--max-steps", "4", "daily"},
		{"--codex", "/c", "--workdir", "/w", "--authorize-launch", "daily"},
		{"daily", "--variables=--output"}, {"daily", "--variables=--output=json"},
		{"daily", "--variables={\"flag\":\"--output=json\"}"},
		{"daily", "--variables", "{\"flag\":\"--output=json\"}"},
		{"--output-file", "daily"}, {"daily", "--bogus", "--output=json"},
		{"daily", "--variables", "--output=json"},
	}) {
		_, _, took := parse_named_alias(argv)
		testing.expect(t, !took)
	}

	bad := [?]struct {argv: []string, refusal: Refusal} {
		{{"daily", "--output"}, {.Missing_Value, "--output"}},
		{{"daily", "--output="}, {.Missing_Value, "--output"}},
		{{"daily", "--output", ""}, {.Missing_Value, "--output"}},
		{{"daily", "--output=jsonl"}, {.Invalid_Selection, "--output"}},
		{{"daily", "--output", "text"}, {.Invalid_Selection, "--output"}},
		{{"daily", "--output=JSON"}, {.Invalid_Selection, "--output"}},
		{{"daily", "--output", "json", "--output=json"}, {.Conflict, "--output"}},
		{{"daily", "--output", "--output=json"}, {.Conflict, "--output"}},
		{{"--output=json"}, {.Unsupported, "--output"}},
		{{"daily", "--output=json", "other"}, {.Invalid_Argument, ""}},
		{{"daily", "other", "third", "--output=json"}, {.Invalid_Argument, ""}},
		{{"daily", "--output=json", "--bogus"}, {.Unknown, ""}},
		{{"daily", "--output=json", "--authorize-launch=true"}, {.Invalid_Argument, "--authorize-launch"}},
		{{"daily", "--output=json", "--timeout-ms"}, {.Missing_Value, "--timeout-ms"}},
		{{"daily", "--output", "--max-steps=4"}, {.Missing_Value, "--output"}},
		{{"daily", "--output=json", "--mock-scenario=m", "--stall-timeout-ms=1"}, {.Unsupported, "--mock-scenario"}},
		{{"daily", "--mock-scenario=m", "--output=json", "--stall-timeout-ms=1"}, {.Unsupported, "--mock-scenario"}},
		{{"daily", "--output=json", "--stall-timeout-ms", "1", "--mock-scenario=m"}, {.Unsupported, "--stall-"}},
		{{"daily", "--agent-silence-timeout=1", "--output=json"}, {.Unsupported, "--agent-silence-"}},
		{{"daily", "--output=jsonl", "--entry-step=a"}, {.Unsupported, "--entry-step"}},
		{{"daily", "--output=json", "--codex=/c", "--workdir=/w", "--authorize-launch"}, {.Unsupported, "--codex"}},
		{{"daily", "--output=json", "--trusted-profile"}, {.Unsupported, "--trusted-profile"}},
		{{"daily", "--output=json", "--allow-git-push"}, {.Conflict, "--allow-git-push without --allow-git-commit"}},
		{{"daily", "--output=json", "--timeout-ms=1", "--deadline-ms=1", "--mock-scenario=m"}, {.Conflict, "--timeout-ms and --deadline-ms"}},
		{{"daily", "--output=json", "--allow-dependency=d", "--allow-dependency=d"}, {.Conflict, "--allow-dependency"}},
		{{"daily", "--output=json", "--authorize-launch", "--claude=/c"}, {.Partial_Grant, "--authorize-launch"}},
		{{"daily", "--output=json", "--max-steps=257"}, {.Out_Of_Range, "--max-steps"}},
	}
	for row in bad {
		options, refusal, took := parse_named_alias(row.argv)
		testing.expect(t, took && options.reply == .Default)
		testing.expect_value(t, refusal, row.refusal)
	}

	for option in Option {
		if option not_in (EFFECTIVE_ONLY + STANDALONE_GRANT) {continue}
		label := OPTION_NAMES[option]
		argv := [?]string{"daily", "--output=json", label, "value"}
		n := len(argv) - 1 if option in FLAG_OPTIONS else len(argv)
		options, refusal, took := parse_named_alias(argv[:n])
		testing.expect(t, took && options.reply == .Default)
		testing.expect_value(t, refusal, Refusal{.Unsupported, label})
	}
}

@(test)
call_requires_bound_distinct_snapshots :: proc(t: ^testing.T) {
	args := []string{"a", "b", "--caller-expected", A + "/a/1", "--target-expected", A + "/b/3", "--store", "/s", "--run-id", "1", "--timeout-ms", "10", "--max-steps", "1"}
	o, r := parse_workflow_call(args)
	testing.expect_value(t, r.code, Code.None)
	testing.expect_value(t, o.target_key.id, "b")
	testing.expect_value(t, o.target_key.sequence, i64(3))

	for option in ([?]Option{.Resume_Step_Exec, .Continue_Session, .Mock_Scenario, .Prompt_Variant}) {
		argv: [18]string
		n := copy(argv[:], args)
		argv[n], argv[n+1] = OPTION_NAMES[option], "selected"
		call, accepted := parse_workflow_call(argv[:n+2])
		testing.expect(t, accepted.code == .None && call.values[option] == "selected")
		testing.expect_value(t, call_code(argv[:n+1]), Code.Missing_Value)
		argv[n+2] = "--save-conversation"
		testing.expect_value(t, call_code(argv[:n+3]), Code.None if option == .Prompt_Variant else .Conflict)
	}

	args[5] = B + "/b/3"
	testing.expect_value(t, call_code(args), Code.Invalid_Selection)
	args[5] = A + "/c/3"
	testing.expect_value(t, call_code(args), Code.Invalid_Selection)
	args[5] = A + "/a/1"
	args[1] = "a"
	testing.expect_value(t, call_code(args), Code.Invalid_Selection)
	testing.expect_value(t, call_code(args[:12]), Code.Missing_Required)
}

@(test)
call_refusals :: proc(t: ^testing.T) {
	testing.expect_value(t, call_code({"a", "b", "--message-json", "1", "--message-file", "f"}), Code.Conflict)
	testing.expect_value(t, call_code({"a", "b", "--resume-step-exec", "x"}), Code.Missing_Required)
	for resume in ([?]string{"--resume-step-exec", "--continue-session"}) {
		testing.expect_value(t, call_code({"a", "b", "--mock-scenario=m", resume, "x"}), Code.Conflict)
	}
	testing.expect_value(t, call_code({"a", "b", "--var", "k=v"}), Code.Unsupported)
	for argv in ([?][]string{{"a", "b", "--output", "json"}, {"a", "--output=json", "b"}, {"a", "b", "--output"}}) {
		_, r := parse_workflow_call(argv)
		testing.expect_value(t, r, Refusal{.Unsupported, "--output"})
	}
	testing.expect_value(t, call_code({"a", "b"}), Code.Missing_Required)
}

@(test)
snapshot_and_root_grammar :: proc(t: ^testing.T) {
	_, ok := parse_snapshot(A + "/w/1")
	testing.expect(t, ok)
	for bad in ([?]string{"", A + "/w/0", A + "/../1", "00000000000000000000000000000000/w/1", A + "/w/9223372036854775808"}) {
		_, good := parse_snapshot(bad)
		testing.expect(t, !good, bad)
	}
	testing.expect(t, root_spelling_ok("/a/b"))
	for bad in ([?]string{"/", "a", "/a/", "/a//b", "/a/../b", "/a/./b"}) {
		testing.expect(t, !root_spelling_ok(bad), bad)
	}
}

@(test)
variables_precedence_and_bounds :: proc(t: ^testing.T) {
	v: Variables
	testing.expect(t, merge_binding(&v, "a", "1"))
	testing.expect(t, merge_binding(&v, "a", "2"))
	testing.expect_value(t, v.n, 1)
	testing.expect_value(t, v.pairs[0].value, "2")
	_, fits := add_raw(MAX_RAW_BYTES, 1)
	testing.expect(t, !fits)
	total, full := add_raw(0, MAX_RAW_BYTES)
	testing.expect(t, full && total == MAX_RAW_BYTES)
	name, value, ok := split_var("k=a=b")
	testing.expect(t, ok && name == "k" && value == "a=b")
	_, _, empty := split_var("=v")
	testing.expect(t, !empty)
}

@(test)
fingerprint_binds_positions_and_input :: proc(t: ^testing.T) {
	a := Identity{key = {id = "a", sequence = 1}}
	b := Identity{key = {id = "b", sequence = 1}}
	first := call_fingerprint(a, b, {})
	testing.expect(t, first == call_fingerprint(a, b, {}))
	testing.expect(t, first != call_fingerprint(b, a, {}))
	testing.expect(t, first != call_fingerprint(a, b, Digest{0 = 1}))
	newer := a
	newer.instance[0] = 1
	testing.expect(t, first != call_fingerprint(newer, b, {}))
}

@(private = "file")
ready :: proc() -> Call_Facts {
	return {
		run_right = true, caller_live = true, caller_match = true, target_live = true, target_match = true,
		same_authority = true, distinct_workflows = true, target_admitted = true, route_approved = true,
		max_steps = 3, host_max = MAX_STEP_BUDGET, plan_max = 4, elapsed_ms = 4, timeout_ms = 5,
	}
}

@(test)
one_issue_join_and_settlement :: proc(t: ^testing.T) {
	id := Digest{0 = 7}
	s, ok := reserve({}, id, 1)
	testing.expect(t, ok)
	_, again := reserve(s, id, 2)
	testing.expect(t, !again)
	f := ready()
	v: Verdict
	s, v = issue(s, id, f)
	testing.expect_value(t, v, Verdict.Issue)
	_, v = issue(s, id, f)
	testing.expect_value(t, v, Verdict.Spent)
	_, early := settle(s, id, 1, .Completed, false, false)
	testing.expect(t, !early)
	s, ok = join(s, 1)
	testing.expect(t, ok)
	_, wrong := settle(s, Digest{}, 1, .Completed, false, false)
	testing.expect(t, !wrong)
	s, ok = settle(s, id, 1, .Completed, true, false)
	testing.expect(t, ok)
	testing.expect_value(t, s.status, Status.Cancelled)

	f.elapsed_ms = f.timeout_ms
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Expired)
	f = ready()
	f.caller_live = false
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Caller_Dead)
	f = ready()
	f.distinct_workflows = false
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Self_Call)
	testing.expect_value(t, issue_verdict({}, true, 0), Verdict.Denied)
}
