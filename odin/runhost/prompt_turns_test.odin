#+test
#+build darwin
package runhost

// Grammar, typed validation, turn bound, refusal classification and one-use
// issue of the monitored prompt turn. Nothing here starts a process. The real
// CLI process boundary is checked by tests/prompt_turns.

import "../adapter"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
PT_GRANT := [?]string{
	"--authorize-launch", "--claude", "/synthetic/agent", "--workdir", "/synthetic/work",
	"--home", "/synthetic/work/home", "--model", "fake-claude-1",
}

@(private = "file")
PT_RUN := [?]string{
	"--store", "/synthetic/root", "--run-id", "7", "--stall-seconds", "5", "--max-replacements", "1",
	"--max-steps", "4", "--deadline-ms", "600000", "--prompt-limit", "200", "--retry-step-ceiling", "6",
}

@(private = "file")
PT_RESUME := [?]string{
	"--store", "/synthetic/root", "--run-id", "7", "--retry-prompt", "/synthetic/replacement",
	"--retry-id", "1", "--if-revision", "4", "--renew-steps", "6",
}

@(private = "file")
pt_argv :: proc(options: []string, file: string) -> [dynamic]string {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, ..options)
	append(&argv, ..PT_GRANT[:])
	if len(file) != 0 {
		append(&argv, file)
	}
	return argv
}

@(private = "file")
pt_run_argv :: proc() -> [dynamic]string {
	return pt_argv(PT_RUN[:], "/synthetic/plan.json")
}

@(private = "file")
pt_resume_argv :: proc() -> [dynamic]string {
	return pt_argv(PT_RESUME[:], "")
}

@(private = "file")
pt_refused :: proc(t: ^testing.T, verb: string, argv: []string, loc := #caller_location) {
	_, kind := parse(verb, argv)
	testing.expect_value(t, kind, Parse_Kind.Usage, loc = loc)
}

@(test)
prompt_turns_grammar_is_exact :: proc(t: ^testing.T) {
	run := pt_run_argv()
	req, kind := parse("run", run[:])
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, req.prompt.has_limit && req.prompt.limit == 200)
	testing.expect(t, req.prompt.has_ceiling && req.prompt.ceiling == 6)
	testing.expect(t, req.progress.enabled && req.has_grant && req.file == "/synthetic/plan.json")
	testing.expect(t, validate_request(req))

	resume := pt_resume_argv()
	again, rkind := parse("resume", resume[:])
	testing.expect_value(t, rkind, Parse_Kind.Ok)
	testing.expect_value(t, again.prompt.retry_path, "/synthetic/replacement")
	testing.expect(t, again.prompt.retry_id == 1 && again.prompt.retry_head == 4 && again.prompt.renewal == 6)
	testing.expect(t, again.has_grant && validate_request(again))

	// Every numeric value of the opt-in is a canonical positive decimal.
	bad := [?]string{"0", "01", "+1", "-1", "1.5", " 1", "", "18446744073709551616"}
	for flag in ([2]string{"--prompt-limit", "--retry-step-ceiling"}) {
		for value in bad {
			argv := pt_run_argv()
			i, found := slice.linear_search(argv[:], flag)
			testing.expect(t, found)
			argv[i + 1] = value
			pt_refused(t, "run", argv[:])
		}
	}
	for flag in ([3]string{"--retry-id", "--if-revision", "--renew-steps"}) {
		for value in bad {
			argv := pt_resume_argv()
			i, found := slice.linear_search(argv[:], flag)
			testing.expect(t, found)
			argv[i + 1] = value
			pt_refused(t, "resume", argv[:])
		}
	}

	// A repeat of any flag is refused.
	for flag in ([2]string{"--prompt-limit", "--retry-step-ceiling"}) {
		argv := pt_run_argv()
		inject_at(&argv, 4, flag, "5")
		pt_refused(t, "run", argv[:])
	}
	for flag in ([4]string{"--retry-prompt", "--retry-id", "--if-revision", "--renew-steps"}) {
		argv := pt_resume_argv()
		inject_at(&argv, 4, flag, "5")
		pt_refused(t, "resume", argv[:])
	}

	// Required fields. The ceiling and the renewal alone are optional.
	for flag in ([3]string{"--prompt-limit", "--max-steps", "--deadline-ms"}) {
		argv := pt_run_argv()
		i, _ := slice.linear_search(argv[:], flag)
		remove_range(&argv, i, i + 2)
		pt_refused(t, "run", argv[:])
	}
	for flag in ([3]string{"--retry-prompt", "--retry-id", "--if-revision"}) {
		argv := pt_resume_argv()
		i, _ := slice.linear_search(argv[:], flag)
		remove_range(&argv, i, i + 2)
		pt_refused(t, "resume", argv[:])
	}

	// Cross-verb flags, unmonitored creation, missing FILE and missing consent.
	for flag in ([4]string{"--retry-prompt", "--retry-id", "--if-revision", "--renew-steps"}) {
		argv := pt_run_argv()
		inject_at(&argv, 4, flag, "5")
		pt_refused(t, "run", argv[:])
	}
	for flag in ([2]string{"--prompt-limit", "--retry-step-ceiling"}) {
		argv := pt_resume_argv()
		inject_at(&argv, 4, flag, "5")
		pt_refused(t, "resume", argv[:])
		status := [?]string{"--store", "/synthetic/root", "--run-id", "7", flag, "5"}
		pt_refused(t, "status", status[:])
		pt_refused(t, "cancel", status[:])
	}
	unmonitored := pt_run_argv()
	i, _ := slice.linear_search(unmonitored[:], "--stall-seconds")
	remove_range(&unmonitored, i, i + 4)
	pt_refused(t, "run", unmonitored[:])

	no_file := pt_argv(PT_RUN[:], "")
	pt_refused(t, "run", no_file[:])
	for verb in ([2]string{"run", "resume"}) {
		argv := pt_run_argv() if verb == "run" else pt_resume_argv()
		c, _ := slice.linear_search(argv[:], "--authorize-launch")
		ordered_remove(&argv, c)
		pt_refused(t, verb, argv[:])
	}
	bare := [?]string{"--store", "/synthetic/root", "--run-id", "7", "--retry-prompt", "/p", "--retry-id", "1", "--if-revision", "4"}
	pt_refused(t, "resume", bare[:])
}

@(test)
prompt_turns_typed_request_is_closed :: proc(t: ^testing.T) {
	run_argv := pt_run_argv()
	run, kind := parse("run", run_argv[:])
	testing.expect_value(t, kind, Parse_Kind.Ok)
	resume_argv := pt_resume_argv()
	resume, rkind := parse("resume", resume_argv[:])
	testing.expect_value(t, rkind, Parse_Kind.Ok)
	testing.expect(t, prompt_request_valid(run) && prompt_request_valid(resume))
	testing.expect(t, prompt_request_valid({}))

	refuse :: proc(t: ^testing.T, req: Request, loc := #caller_location) {
		testing.expect(t, !prompt_request_valid(req), loc = loc)
	}
	r := run
	r.has_grant = false
	refuse(t, r)
	r = run
	r.durable_window = true
	refuse(t, r)
	r = run
	r.profile_mode = true
	refuse(t, r)
	r = run
	r.allow_model = "fake-claude-2"
	refuse(t, r)
	r = run
	r.progress = {}
	refuse(t, r)
	r = run
	r.op = .Status
	refuse(t, r)
	r = run
	r.prompt.has_limit = false
	refuse(t, r)
	r = run
	r.prompt.limit = 0
	refuse(t, r)
	r = run
	r.prompt.limit = 262144
	testing.expect(t, prompt_request_valid(r))
	r.prompt.limit = 262145
	refuse(t, r)
	r = run
	r.prompt.ceiling = 3
	refuse(t, r)
	r.prompt.ceiling = 4
	testing.expect(t, prompt_request_valid(r))
	r.prompt.ceiling = 257
	refuse(t, r)
	r = run
	r.prompt.has_path = true
	refuse(t, r)
	r = run
	r.prompt.retry_id = 1 // inactive value without presence
	refuse(t, r)

	s := resume
	s.progress = run.progress
	refuse(t, s)
	s = resume
	s.prompt.retry_id = 0
	refuse(t, s)
	s = resume
	s.prompt.retry_head = 0
	refuse(t, s)
	s.prompt.retry_head = st.PROMPT_MAX_REVISION + 1
	refuse(t, s)
	s = resume
	s.prompt.retry_path = ""
	refuse(t, s)
	s.prompt.retry_path = "a\x00b"
	refuse(t, s)
	s = resume
	s.prompt.renewal = 0
	refuse(t, s)
	s = resume
	s.prompt.has_limit, s.prompt.limit = true, 200
	refuse(t, s)
}

@(test)
prompt_turns_paths_and_model_are_bounded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base := fr.Grant{executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home"}
	// Nothing invents a model: an omitted one is refused, an explicit one is kept.
	testing.expect_value(t, prompt_resolved_grant(base).model, "")
	testing.expect(t, !prompt_grant_ok(base))
	base.model = "fake-claude-1"
	explicit := base
	explicit.model = "fake-opus-2"
	testing.expect_value(t, prompt_resolved_grant(explicit).model, "fake-opus-2")
	testing.expect(t, prompt_grant_ok(base) && prompt_grant_ok(explicit))

	longest := strings.concatenate({"/", strings.repeat("a", 1022)})
	g := base
	g.executable = longest
	testing.expect(t, prompt_grant_ok(g))
	g.executable = strings.concatenate({longest, "a"})
	testing.expect(t, !prompt_grant_ok(g))

	wd := strings.concatenate({"/", strings.repeat("w", 1019)})
	g = base
	g.working_dir = wd
	g.home = strings.concatenate({wd, "/hh"})
	testing.expect_value(t, len(g.home), 1023)
	testing.expect(t, prompt_grant_ok(g))
	g.home = strings.concatenate({wd, "/hhh"})
	testing.expect(t, !prompt_grant_ok(g))

	for path in ([6]string{"/", "relative", "/a/./b", "/a/../b", "/a//b", "/a/b/"}) {
		g = base
		g.executable = path
		testing.expect(t, !prompt_grant_ok(g), path)
		g = base
		g.working_dir = path
		testing.expect(t, !prompt_grant_ok(g), path)
		g = base
		g.home = path
		testing.expect(t, !prompt_grant_ok(g), path)
	}
	// HOME strictly below WD.
	for home in ([3]string{"/synthetic/work", "/synthetic/workhome", "/synthetic"}) {
		g = base
		g.home = home
		testing.expect(t, !prompt_grant_ok(g), home)
	}
	for model in ([3]string{"-m", "a b", "a\x7fb"}) {
		g = base
		g.model = model
		testing.expect(t, !prompt_grant_ok(g), model)
	}
	// The typed host refuses the same grant before it walks the store root.
	g = base
	g.home = "/synthetic/work"
	cfg := Prompt_Config{stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4, deadline_ms = 600000, prompt_limit = 200}
	source := "{}"
	h, reason := prompt_host_create("/synthetic/absent", transmute([]u8)source, 7, {}, 1, g, cfg, context.allocator)
	testing.expect(t, h == nil)
	testing.expect_value(t, reason, st.Reason.Policy)
	opened, oreason := prompt_host_open("/synthetic/absent", 7, context.allocator, &g)
	testing.expect(t, opened == nil)
	testing.expect_value(t, oreason, st.Reason.Policy)
}

@(test)
prompt_turns_turn_bound_uses_the_original_deadline :: proc(t: ^testing.T) {
	Case :: struct {start, now, deadline, turn: u64, ok: bool}
	cases := [?]Case{
		{1000, 1000, 300000, 300000, true},
		{1000, 1001, 300000, 299999, true},
		{1000, 1000, 300001, 300000, true},
		{1000, 1000, 86399000, 300000, true},
		{1000, 1000 + 86399000 - 1, 86399000, 1, true},
		{1000, 1000 + 600000 - 300000, 600000, 300000, true},
		{1000, 1000 + 600000 - 299999, 600000, 299999, true},
		{1000, 1000 + 600000, 600000, 0, false},
		{1000, 999, 600000, 0, false},
		{max(u64) - 5, max(u64), 10, 5, true},
	}
	for c in cases {
		turn, ok := prompt_turn_ms(c.start, c.now, c.deadline)
		testing.expect_value(t, ok, c.ok)
		testing.expect_value(t, turn, c.turn)
	}
}

@(test)
prompt_turns_blank_input_is_never_measured :: proc(t: ^testing.T) {
	for text in ([5]string{"", " ", "\n\t\r ", "a\x00b", "\xff"}) {
		_, _, ok := prompt_measure(.None, text, nil)
		testing.expect(t, !ok)
	}
	facts, assembled, ok := prompt_measure(.None, " x ", nil)
	testing.expect(t, ok)
	testing.expect_value(t, assembled, " x ")
	size, sized := adapter.claude_frame_bytes(" x ")
	testing.expect(t, sized && facts.frame_bytes == size)
}

@(test)
prompt_turns_only_clean_refusal_classifies :: proc(t: ^testing.T) {
	clean := adapter.Step_Outcome{
		reason = .Refused, stop = .Refused, turn_ran = true, turn_completed = true,
		cleanup = .Succeeded, evidence = adapter.ALL_EVIDENCE - {.Stop_Ok},
	}
	accepted := fr.scalars_of(&clean)
	testing.expect(t, accepted.valid && accepted.refused)
	testing.expect_value(t, accepted.stop, adapter.Stop_Class.Refused)
	testing.expect_value(t, accepted.reason, fr.Reason_Class.Provider_Refused)
	// The legacy success receipt stays false for every refusal.
	testing.expect(t, !accepted.turn_completed)
	unnecessary := clean
	unnecessary.cleanup = .Unnecessary
	testing.expect(t, fr.scalars_of(&unnecessary).refused)

	rejected :: proc(t: ^testing.T, o: adapter.Step_Outcome, loc := #caller_location) {
		value := o
		testing.expect(t, !fr.scalars_of(&value).refused, loc = loc)
	}
	for bit in adapter.Evidence {
		o := clean
		o.evidence = clean.evidence ~ {bit}
		rejected(t, o)
	}
	for stop in adapter.Stop_Class {
		if stop == .Refused {continue}
		o := clean
		o.stop = stop
		rejected(t, o)
	}
	o := clean
	o.reason = .None
	rejected(t, o)
	o = clean
	o.turn_ran = false
	rejected(t, o)
	o = clean
	o.turn_completed = false
	rejected(t, o)
	o = clean
	o.cleanup_failed = true
	rejected(t, o)
	o = clean
	o.cleanup = .Failed
	rejected(t, o)
	o = clean
	o.cleanup = .Unobserved
	rejected(t, o)
	o = clean
	o.unknown_outcome = true
	rejected(t, o)
}

@(test)
prompt_turns_issue_is_consumed_once :: proc(t: ^testing.T) {
	grant := prompt_resolved_grant({executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "fake-claude-1"})
	key := rs.Key{identity = {run_id = 7}, ticket = {run_id = 7, step = 1}, attempt = 1}
	attempt := prompt_attempt_of(key, 1, 1)
	route, ok := prompt_route(grant, attempt, "do it", 3, 300000, true)
	testing.expect(t, ok)
	testing.expect_value(t, route.limits.deadline_ms, 300000)
	testing.expect_value(t, route.request.model, "fake-claude-1")

	_, unconsented := prompt_route(grant, attempt, "do it", 3, 300000, false)
	testing.expect(t, !unconsented)
	_, blank := prompt_route(grant, attempt, " ", 3, 300000, true)
	testing.expect(t, !blank)
	_, long := prompt_route(grant, attempt, "do it", 3, 300001, true)
	testing.expect(t, !long)
	_, expired := prompt_route(grant, attempt, "do it", 3, 0, true)
	testing.expect(t, !expired)
	_, unrevisioned := prompt_route(grant, attempt, "do it", 0, 300000, true)
	testing.expect(t, !unrevisioned)
	_, unowned := prompt_route(grant, prompt_attempt_of(key, 1, 0), "do it", 3, 300000, true)
	testing.expect(t, !unowned)

	issue: Prompt_Issue
	testing.expect(t, !prompt_issue_begin(&issue, route, 0))
	testing.expect(t, prompt_issue_begin(&issue, route, 1))
	testing.expect(t, !prompt_issue_begin(&issue, route, 1))
	prompt_issue_finish(&issue, {})
	testing.expect(t, !prompt_issue_begin(&issue, route, 1))
	testing.expect(t, !prompt_issue_begin(&issue, route, 2))
	gate_cases(t)
}

@(private = "file")
gate_cases :: proc(t: ^testing.T) {
	visited, admitted := 0, 0
	for denied in 0..<128 {
		facts := Prompt_Gate{
			acknowledged = denied & 1 == 0, owner_ok = denied & 2 == 0,
			granted = denied & 4 == 0, clock_ok = denied & 8 == 0, input_ok = denied & 16 == 0,
			cancelled = denied & 32 != 0, stopped = denied & 64 != 0,
			start_ms = 1000, now_ms = 1000, deadline_ms = 300000,
		}
		ms, ok := prompt_gate(facts)
		want := u64(300000) if denied == 0 else 0
		testing.expectf(t, ms == want && ok == (denied == 0),
			"flags %07b: wanted %v ms, got %v ms (admitted %v)", denied, want, ms, ok)
		visited += 1
		if ok {admitted += 1}
	}
	testing.expect_value(t, visited, 128)
	testing.expect_value(t, admitted, 1)
}

