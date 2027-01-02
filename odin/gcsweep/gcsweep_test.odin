#+test
package gcsweep

import "core:mem"
import "core:testing"

@(private = "file")
NOW :: 1000 * DAY_NANOS

@(private = "file")
log_entry :: proc(name: string, size: u64, age_ns: i128, kind := Entry_Kind.Regular) -> Log_Entry {
	return {name = name, kind = kind, size = size, mtime_ns = NOW - age_ns}
}

@(private = "file")
aged :: proc(days: u32) -> Limits {
	return {has_age = true, age_days = days}
}

@(private = "file")
capped :: proc(bytes: u64) -> Limits {
	return {has_bytes = true, bytes = bytes}
}

@(test)
log_selection_applies_age_or_cap_after_grace :: proc(t: ^testing.T) {
	entries := [?]Log_Entry {
		log_entry("edge", 7, 30 * DAY_NANOS),
		log_entry("short", 11, 30 * DAY_NANOS - 1),
		log_entry("fresh", 90, DAY_NANOS - 1),
		log_entry(".hidden", 13, 99 * DAY_NANOS),
		log_entry("link", 17, 99 * DAY_NANOS, .Link),
		log_entry("dir", 19, 99 * DAY_NANOS, .Directory),
	}
	result, ok := plan_logs(entries[:], aged(30), NOW, true, LOG_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, result.before, u64(108))
	testing.expect_value(t, result.selected_count, 1)
	testing.expect_value(t, result.remaining, u64(101))
	testing.expect_value(t, result.protected[.Hidden], u64(1))
	testing.expect_value(t, result.protected[.Symlink], u64(1))
	testing.expect_value(t, result.protected[.Not_Regular_File], u64(1))
	testing.expect_value(t, result.protected[.Within_Grace_Window], u64(1))

	// Size pressure never reaches into the grace window.
	result, ok = plan_logs(entries[:], capped(1), NOW, true, LOG_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, result.selected_count, 2)
	testing.expect_value(t, result.remaining, u64(90))

	// Positions in the input, oldest first.
	selected, _, selected_ok := select_logs(entries[:], aged(30), NOW, LOG_WORK_LIMIT)
	defer delete(selected)
	testing.expect(t, selected_ok)
	testing.expect_value(t, len(selected), 1)
	if len(selected) == 1 {testing.expect_value(t, selected[0], 0)}
	// A file with a second name is never selected.
	linked := log_entry("hard", 1, 99 * DAY_NANOS)
	linked.links = 2
	hard := [?]Log_Entry{linked}
	result, ok = plan_logs(hard[:], aged(30), NOW, true, LOG_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, result.selected_count, 0)
	testing.expect_value(t, result.protected[.Not_Regular_File], u64(1))

	// A cap that already fits selects nothing.
	result, ok = plan_logs(entries[:], capped(108), NOW, true, LOG_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, result.selected_count, 0)
}

@(test)
unverified_logs_are_protected_not_selected :: proc(t: ^testing.T) {
	entries := [?]Log_Entry {
		log_entry("b", 60, 40 * DAY_NANOS),
		log_entry("a", 60, 3 * DAY_NANOS),
	}
	result, ok := plan_logs(entries[:], capped(100), NOW, false, LOG_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, result.protected[.Ownership_Unverified], u64(1))
	testing.expect_value(t, result.selected_count, 0)
	testing.expect_value(t, result.selected_bytes, u64(0))
	testing.expect_value(t, result.remaining, u64(120))
	testing.expect_value(t, result.before, u64(120))
	// The work limit is not reported when nothing can be removed.
	result, ok = plan_logs(entries[:], aged(1), NOW, false, 1)
	testing.expect(t, ok)
	testing.expect_value(t, result.protected[.Ownership_Unverified], u64(2))
	testing.expect(t, !result.work_limit_reached)
}

@(test)
work_limits_and_ties_are_deterministic :: proc(t: ^testing.T) {
	entries: [LOG_WORK_LIMIT + 1]Log_Entry
	for &e in entries {e = log_entry("same", 1, 2 * DAY_NANOS)}
	result, ok := plan_logs(entries[:], aged(1), NOW, true, LOG_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, result.selected_count, LOG_WORK_LIMIT)
	testing.expect(t, result.work_limit_reached)
	testing.expect_value(t, result.remaining, u64(1))

	ties := [?]Candidate {
		{name = "z", order_ns = 1, bytes = 3},
		{name = "a", order_ns = 1, bytes = 5},
	}
	tied, tied_ok := plan(ties[:], capped(3), FAMILY_WORK_LIMIT)
	testing.expect(t, tied_ok)
	testing.expect_value(t, ties[0].name, "a")
	testing.expect(t, ties[0].selected && !ties[1].selected)
	testing.expect_value(t, tied.remaining, u64(3))
}

@(private = "file")
sample_request :: proc() -> Commit_Request {
	e := Evidence {
		limits = aged(30), scope = .User, store = 1, root_dev = 2, root_ino = 3, parent_dev = 2, parent_ino = 4,
		dev = 2, ino = 5, owner = 501, permissions = 0o600, links = 1, size = 9, mtime_ns = NOW - 31 * DAY_NANOS,
		ctime_ns = NOW - 31 * DAY_NANOS, generation = 6, membership = 7,
	}
	return {
		id = 8, mode = .Apply, selected = true, planned = e, fresh = e, now_ns = NOW, remaining = 9,
		min_age = LOG_GRACE_NANOS,
		authority = Verified{store = 1, dev = 2, ino = 5, generation = 6, closed = true, exclusion_held = true},
	}
}

@(test)
commit_requires_mode_authority_exclusion_and_fresh_evidence :: proc(t: ^testing.T) {
	base := sample_request()
	testing.expect_value(t, commit(base, nil), Verdict.Committed)

	r := base
	r.mode = .Preview
	testing.expect_value(t, commit(r, nil), Verdict.Preview)
	r = base
	r.authority = nil
	testing.expect_value(t, commit(r, nil), Verdict.Unverified_Authority)
	r = base
	r.selected = false
	testing.expect_value(t, commit(r, nil), Verdict.Not_Selected)
	r = base
	r.busy = true
	testing.expect_value(t, commit(r, nil), Verdict.Execution_Locked)
	r = base
	r.authority = Verified{store = 1, dev = 2, ino = 5, generation = 6, closed = true}
	testing.expect_value(t, commit(r, nil), Verdict.Execution_Locked)
	r = base
	r.authority = Verified{store = 1, dev = 2, ino = 5, generation = 6, exclusion_held = true}
	testing.expect_value(t, commit(r, nil), Verdict.Changed_During_Admission)

	changes := [?]proc(e: ^Evidence) {
		proc(e: ^Evidence) {e.limits.age_days += 1},
		proc(e: ^Evidence) {e.scope = .Project},
		proc(e: ^Evidence) {e.root_ino += 1},
		proc(e: ^Evidence) {e.parent_ino += 1},
		proc(e: ^Evidence) {e.dev += 1},
		proc(e: ^Evidence) {e.ino += 1},
		proc(e: ^Evidence) {e.kind = .Link},
		proc(e: ^Evidence) {e.owner += 1},
		proc(e: ^Evidence) {e.permissions = 0o644},
		proc(e: ^Evidence) {e.links += 1},
		proc(e: ^Evidence) {e.size += 1},
		proc(e: ^Evidence) {e.mtime_ns += 1},
		proc(e: ^Evidence) {e.ctime_ns += 1},
		proc(e: ^Evidence) {e.generation += 1},
		proc(e: ^Evidence) {e.membership += 1},
		proc(e: ^Evidence) {e.references += 1},
		proc(e: ^Evidence) {e.pins += 1},
		proc(e: ^Evidence) {e.active = true},
	}
	for change, i in changes {
		r = base
		change(&r.fresh)
		testing.expectf(t, commit(r, nil) == .Changed_During_Admission, "change %d was admitted", i)
	}
	// Equal stale evidence is still refused when it is not eligible any more.
	r = base
	r.now_ns = base.fresh.mtime_ns + 30 * DAY_NANOS - 1
	testing.expect_value(t, commit(r, nil), Verdict.Changed_During_Admission)
}

@(test)
commit_is_refused_after_the_identity_was_admitted :: proc(t: ^testing.T) {
	base := sample_request()
	done := [?]u64{base.id}
	testing.expect_value(t, commit(base, done[:]), Verdict.Already_Committed)
	other := base
	other.id += 1
	testing.expect_value(t, commit(other, done[:]), Verdict.Committed)
}

@(test)
policy_decoding_is_strict_and_replaces_whole_categories :: proc(t: ^testing.T) {
	decode_text :: proc(text: string) -> (Config, bool) {
		return decode_env(transmute([]u8)text)
	}
	base, base_ok := decode_text(`{"results":{"maxAgeDays":3,"keepWorkflowIds":["w"]},"logs":{"maxTotalBytes":9}}`)
	testing.expect(t, base_ok)
	next, next_ok := decode_text(`{"results":{"maxTotalBytes":5}}`)
	testing.expect(t, next_ok)
	merge(&base, next)
	policy, ok := resolve(base)
	testing.expect(t, ok)
	testing.expect_value(t, policy.limits[.Results], capped(5))
	testing.expect_value(t, policy.limits[.Logs], capped(9))
	testing.expect(t, !policy.independent)
	testing.expect_value(t, policy.source[.Results], Source.Configured)
	testing.expect_value(t, policy.source[.Messages], Source.Default)

	defaults, defaults_ok := resolve({})
	testing.expect(t, defaults_ok)
	testing.expect_value(t, defaults.limits[.Results], aged(30))
	testing.expect_value(t, defaults.limits[.Logs], aged(30))
	testing.expect_value(t, state_of(defaults.limits[.Messages]), State.Not_Configured)

	for text in ([?]string {
		`{"results":{"max_age_days":3}}`, `{"other":1}`, `{"automatic":1}`, `{"results":{"maxAgeDays":-1}}`,
		`{"results":{"maxAgeDays":1.5}}`, `{"results":{"maxTotalBytes":99999999999999999999}}`,
		`{"definitions":{"keep":1}}`, `[]`, `{} {}`,
	}) {
		_, admitted := decode_text(text)
		testing.expectf(t, !admitted, "admitted %s", text)
	}
	for text in ([?]string {
		`{"results":{"maxAgeDays":0}}`, `{"logs":{"maxAgeDays":36501}}`, `{"messages":{"maxTotalBytes":0}}`,
		`{"logs":{"keepWorkflowIds":["w"]}}`, `{"minIntervalMinutes":10081}`, `{"definitions":{"keepVersions":10001}}`,
	}) {
		config, admitted := decode_text(text)
		testing.expectf(t, admitted, "refused %s early", text)
		_, valid := resolve(config)
		testing.expectf(t, !valid, "resolved %s", text)
	}
	ids := make([dynamic]string)
	defer {
		for id in ids {delete(id)}
		delete(ids)
	}
	listed := `{"results":{"keepWorkflowIds":["a","b"]}}`
	testing.expect(t, collect_kept(transmute([]u8)listed, false, &ids))
	wrapped := `{"retention":{"results":{"keepWorkflowIds":["c"]}},"other":1}`
	testing.expect(t, collect_kept(transmute([]u8)wrapped, true, &ids))
	want := [?]string{"a", "b", "c"}
	testing.expect_value(t, len(ids), len(want))
	for id, i in ids {
		if i < len(want) {testing.expect_value(t, id, want[i])}
	}

	file := `{"gc":{},"retention":{}}`
	_, removed := decode_file(transmute([]u8)file)
	testing.expect(t, !removed)

	kept, _ := decode_text(`{"results":{"keepForever":true}}`)
	held, _ := resolve(kept)
	overrides: Overrides
	overrides[.Results].age = 1
	ignored := held
	testing.expect(t, !apply_overrides(&held, overrides, true))
	testing.expect(t, apply_overrides(&ignored, overrides, false))
	testing.expect_value(t, state_of(ignored.limits[.Results]), State.Keep_Forever)

	for text in ([?]string{"", "0", "-1", "+1", " 1", "36501", "1x"}) {
		_, admitted := parse_bounded(text, MIN_AGE_DAYS, MAX_AGE_DAYS)
		testing.expectf(t, !admitted, "admitted %q", text)
	}
	top, top_ok := parse_bounded("1125899906842624", MIN_TOTAL_BYTES, MAX_TOTAL_BYTES)
	testing.expect(t, top_ok && top == MAX_TOTAL_BYTES)
}

@(test)
report_maps_store_and_target_states :: proc(t: ^testing.T) {
	policy, _ := resolve({})
	inputs := [?]Target_Input {
		{kind = .User, root = "u", policy = policy, logs = .Missing},
		{kind = .Project, root = "p", policy = policy, logs = .Missing},
	}
	examined := Category_Run {
		examined = true,
		totals = {before = 9, remaining = 2, selected_bytes = 7, selected_count = 1},
		removed_count = 1,
		removed_bytes = 7,
		remaining = 2,
		protected_families = 2,
		locked = 1,
	}
	Case :: struct {
		store:    Store,
		warning:  bit_set[Warning],
		cap:      bool,
		orphans:  bool,
		database: string,
	}
	for c in ([?]Case {
		{{bound = true, database_path = "db", run = {state = .Unsupported}}, {.Session_Store_Unsupported}, false, false, ""},
		{{bound = true, database_path = "db", run = {state = .Busy}}, {.Session_Store_Busy}, false, false, ""},
		{{bound = false}, {.Configuration_Unsupported}, false, false, ""},
		{{bound = true, database_path = "db", run = {state = .Absent}}, {}, true, true, "db"},
		{{bound = true, database_path = "db", run = {state = .Done, results = examined, followed_bytes = 4}}, {}, true, true, ""},
		{{bound = true, database_path = "db", run = {state = .Failed, results = examined}}, {.Session_Store_Failed}, false, true, ""},
	}) {
		report, ok := build(.Apply, inputs[:], c.store, policy, NOW)
		defer report_destroy(&report)
		testing.expect(t, ok)
		testing.expect_value(t, report.targets[0].warnings, c.warning)
		testing.expect_value(t, report_failed(&report), c.warning != {})
		testing.expect_value(t, report.results.cap_achieved, c.cap)
		testing.expect_value(t, report.targets[0].has_orphans, c.orphans)
		testing.expect_value(t, report.targets[0].reclaimed_database, c.database)
		// Only the owner evaluates the shared store.
		testing.expect_value(t, report.targets[1].warnings, bit_set[Warning]{})
		testing.expect(t, !report.targets[1].results.has_policy)
		testing.expect(t, report.messages.follows)
		if c.store.run.results.examined {
			testing.expect_value(t, report.results.deleted, u64(1))
			testing.expect_value(t, report.results.protected, u64(3))
			testing.expect_value(t, report.results.before, u64(9))
			testing.expect_value(t, report.targets[0].results.removed_bytes, u64(7))
			testing.expect_value(t, report.targets[0].results.protected[.Execution_Locked], u64(1))
			testing.expect_value(t, report.targets[0].messages.removed_count, u64(1))
			testing.expect_value(t, report.targets[0].messages.removed_bytes, c.store.run.followed_bytes)
		} else {
			testing.expect(t, !report.results.examined)
		}
	}
	// Messages kept forever do not leave with an expired result.
	kept_config: Config
	kept_config.category[.Messages] = {supplied = true, limits = {keep_forever = true}}
	kept, kept_ok := resolve(kept_config)
	testing.expect(t, kept_ok && kept.independent)
	forever := [?]Target_Input{{kind = .User, root = "u", policy = kept, logs = .Missing}}
	expired := Store{bound = true, database_path = "db", run = {state = .Done, results = examined, followed_bytes = 4}}
	separate, separate_ok := build(.Apply, forever[:], expired, kept, NOW)
	defer report_destroy(&separate)
	testing.expect(t, separate_ok)
	testing.expect_value(t, separate.targets[0].results.removed_count, u64(1))
	testing.expect_value(t, separate.targets[0].messages.removed_count, u64(0))
	testing.expect_value(t, separate.targets[0].messages.removed_bytes, u64(0))
	testing.expect(t, !separate.messages.follows)

	preview, ok := build(.Preview, inputs[:1], {bound = true, database_path = "db", run = {state = .Absent}}, policy, NOW)
	defer report_destroy(&preview)
	testing.expect(t, ok)
	testing.expect_value(t, preview.targets[0].reclaimed_database, "")
	// Removal counts survive a stopped remover.
	entries := [?]Log_Entry{log_entry("a", 3, 40 * DAY_NANOS), log_entry("b", 4, 40 * DAY_NANOS)}
	stopped := [?]Target_Input {
		{kind = .User, root = "u", policy = policy, logs = .Listed, entries = entries[:], removal = {count = 1, bytes = 3}, removal_failed = true},
	}
	partial, partial_ok := build(.Apply, stopped[:], {bound = true}, policy, NOW)
	defer report_destroy(&partial)
	testing.expect(t, partial_ok)
	testing.expect_value(t, partial.targets[0].warnings, bit_set[Warning]{.Logs_Unavailable})
	testing.expect_value(t, partial.log_removed, u64(1))
	testing.expect_value(t, partial.log_remaining, u64(4))

	report_keeps_display_policy(t)
	report_failed_store_caps(t)
}

@(private = "file")
expect_store_category :: proc(t: ^testing.T, category: Category_Report, run: Category_Run) {
	testing.expect_value(t, category.selected_count, u64(run.totals.selected_count))
	testing.expect_value(t, category.selected_bytes, run.totals.selected_bytes)
	testing.expect_value(t, category.removed_count, run.removed_count)
	testing.expect_value(t, category.removed_bytes, run.removed_bytes)
	testing.expect_value(t, category.before, run.totals.before)
	testing.expect_value(t, category.remaining, run.remaining)
	testing.expect_value(t, category.pending, run.pending)
	testing.expect_value(t, category.orphans, run.orphans)
	testing.expect_value(t, category.protected[.Execution_Locked], run.locked)
	testing.expect_value(t, category.protected[.Changed_During_Admission], run.changed)
	testing.expect_value(t, category.work_limit_reached, run.totals.work_limit_reached || run.work_limit_reached)
}

@(private = "file")
expect_store_outcomes :: proc(t: ^testing.T, category: Category_Report, summary: Summary, run: Category_Run) {
	expect_store_category(t, category, run)
	testing.expect_value(t, summary.examined, run.examined)
	testing.expect_value(t, summary.selected, u64(run.totals.selected_count))
	testing.expect_value(t, summary.deleted, run.removed_count)
	testing.expect_value(t, summary.before, run.totals.before)
	testing.expect_value(t, summary.remaining, run.remaining)
	testing.expect_value(t, summary.pending, run.pending)
	testing.expect_value(t, summary.locked, run.locked)
	testing.expect_value(t, summary.changed, run.changed)
	testing.expect_value(t, summary.protected, run.protected_families + run.locked + run.changed)
	testing.expect_value(t, summary.work_limit_reached, run.totals.work_limit_reached || run.work_limit_reached)
}

@(private = "file")
expect_non_owner :: proc(t: ^testing.T, target: Target_Report, results, messages: State) {
	testing.expect_value(t, target.warnings, bit_set[Warning]{})
	testing.expect(t, !target.has_orphans)
	testing.expect_value(t, target.results.state, results)
	testing.expect_value(t, target.messages.state, messages)
	for category in ([2]Category_Report{target.results, target.messages}) {
		testing.expect(t, !category.has_policy && !category.has_cap && !category.cap_achieved)
		expect_store_category(t, category, {})
	}
}

@(private = "file")
report_keeps_display_policy :: proc(t: ^testing.T) {
	home: Config
	home.category[.Results] = {supplied = true, limits = aged(1)}
	home.category[.Messages] = {supplied = true, limits = aged(1)}
	project: Config
	project.category[.Results] = {supplied = true, limits = {keep_forever = true}}
	project.category[.Messages] = {supplied = true}
	user_policy, user_ok := resolve(home)
	merged := home
	merge(&merged, project)
	project_policy, project_ok := resolve(merged)
	testing.expect(t, user_ok && project_ok)
	inputs := [?]Target_Input {
		{kind = .User, root = "u", policy = user_policy, logs = .Missing},
		{kind = .Project, root = "p", policy = project_policy, logs = .Missing},
	}
	results := Category_Run{examined = true, totals = {before = 9, selected_count = 1, selected_bytes = 7}, remaining = 2}
	messages := Category_Run{examined = true, totals = {before = 6, selected_count = 1, selected_bytes = 4}, remaining = 2}
	for run in ([?]Store_Run {
		{state = .Absent},
		{state = .Done, results = {examined = true}, messages = {examined = true}},
		{state = .Done, results = results, messages = messages},
		{state = .Failed, results = results, messages = messages},
	}) {
		report, ok := build(.Preview, inputs[:], {bound = true, run = run}, project_policy, NOW)
		defer report_destroy(&report)
		testing.expect(t, ok)
		testing.expect_value(t, report.results.state, State.Keep_Forever)
		testing.expect_value(t, report.messages.state, State.Not_Configured)
		testing.expect(t, report.messages.follows)
		testing.expect_value(t, report.results.cap_achieved, run.state != .Failed)
		testing.expect_value(t, report.messages.cap_achieved, run.state != .Failed)
		owner := report.targets[0]
		testing.expect_value(t, owner.results.state, State.Active)
		testing.expect_value(t, owner.messages.state, State.Active)
		testing.expect_value(t, owner.results.limits, aged(1))
		testing.expect_value(t, owner.messages.limits, aged(1))
		testing.expect(t, owner.results.has_policy)
		testing.expect_value(t, owner.messages.has_policy, run.messages.examined)
		testing.expect(t, !owner.results.has_cap && !owner.messages.has_cap)
		expect_store_outcomes(t, owner.results, report.results, run.results)
		expect_store_outcomes(t, owner.messages, report.messages, run.messages)
		expect_non_owner(t, report.targets[1], .Keep_Forever, .Not_Configured)
	}
	user_only, ok := build(.Preview, inputs[:1], {bound = true, run = {state = .Done, results = results, messages = messages}}, user_policy, NOW)
	defer report_destroy(&user_only)
	testing.expect(t, ok)
	testing.expect_value(t, user_only.results.state, State.Active)
	testing.expect_value(t, user_only.messages.state, State.Active)
	testing.expect(t, !user_only.messages.follows)
}

@(private = "file")
report_failed_store_caps :: proc(t: ^testing.T) {
	Case :: struct {
		state:                           Store_State,
		independent:                     bool,
		results_limit:                   Limits,
		pending:                         u64,
		result_has_cap, result_cap:      bool,
		result_summary_cap, message_cap: bool,
	}
	for c in ([?]Case {
		{state = .Failed, results_limit = capped(2), result_has_cap = true},
		{state = .Failed, independent = true, results_limit = capped(2), result_has_cap = true},
		{state = .Done, independent = true, results_limit = capped(2), result_has_cap = true, result_cap = true, result_summary_cap = true, message_cap = true},
		{state = .Done, independent = true, results_limit = capped(2), pending = 1, result_has_cap = true, message_cap = true},
		{state = .Done, independent = true, results_limit = capped(1), result_has_cap = true, message_cap = true},
		{state = .Done, independent = true, results_limit = aged(1), result_summary_cap = true, message_cap = true},
	}) {
		config: Config
		config.category[.Results] = {supplied = true, limits = c.results_limit}
		if c.independent {config.category[.Messages] = {supplied = true, limits = capped(2)}}
		policy, policy_ok := resolve(config)
		testing.expect(t, policy_ok)
		inputs := [?]Target_Input {
			{kind = .User, root = "u", policy = policy, logs = .Missing},
			{kind = .Project, root = "p", policy = policy, logs = .Missing},
		}
		store := Store{
			bound = true,
			run = {
				state = c.state,
				results = {
					examined = true,
					totals = {before = 9, selected_count = 1, selected_bytes = 7, work_limit_reached = true},
					removed_count = 1, removed_bytes = 7, remaining = 2, pending = c.pending,
					protected_families = 2, locked = 1,
				},
			},
		}
		if c.independent {
			store.run.messages = {
				examined = true,
				totals = {before = 6, selected_count = 1, selected_bytes = 4},
				removed_count = 1, removed_bytes = 4, remaining = 2,
				changed = 1, work_limit_reached = true,
			}
		} else {
			store.run.followed_bytes = 4
		}
		report, ok := build(.Apply, inputs[:], store, policy, NOW)
		defer report_destroy(&report)
		testing.expect(t, ok)
		owner := report.targets[0]
		failed := c.state == .Failed
		warning := bit_set[Warning]{.Session_Store_Failed} if failed else bit_set[Warning]{}
		testing.expect_value(t, owner.warnings, warning)
		testing.expect_value(t, report_failed(&report), failed)
		testing.expect(t, owner.results.has_policy)
		testing.expect_value(t, owner.results.has_cap, c.result_has_cap)
		testing.expect_value(t, owner.results.cap_achieved, c.result_cap)
		testing.expect_value(t, report.results.cap_achieved, c.result_summary_cap)
		testing.expect_value(t, owner.messages.has_policy, c.independent)
		testing.expect_value(t, owner.messages.has_cap, c.independent)
		testing.expect_value(t, owner.messages.cap_achieved, c.message_cap)
		testing.expect_value(t, report.messages.cap_achieved, c.message_cap)
		testing.expect_value(t, report.messages.follows, !c.independent)
		expect_store_outcomes(t, owner.results, report.results, store.run.results)
		if c.independent {
			expect_store_outcomes(t, owner.messages, report.messages, store.run.messages)
		} else {
			testing.expect_value(t, owner.messages.removed_count, u64(1))
			testing.expect_value(t, owner.messages.removed_bytes, u64(4))
			testing.expect(t, !report.messages.examined)
			testing.expect_value(t, report.messages.deleted, u64(0))
		}
		expect_non_owner(t, report.targets[1], .Active, .Active if c.independent else .Not_Configured)
	}
}

@(test)
overflow_and_unsafe_inputs_never_claim_success :: proc(t: ^testing.T) {
	entries := [?]Log_Entry{log_entry("a", max(u64), 2 * DAY_NANOS), log_entry("b", 1, 2 * DAY_NANOS)}
	_, ok := plan_logs(entries[:], aged(1), NOW, false, LOG_WORK_LIMIT)
	testing.expect(t, !ok)
	policy, _ := resolve({})
	inputs := [?]Target_Input{{kind = .User, root = "u", policy = policy, logs = .Listed, entries = entries[:]}}
	report, built := build(.Apply, inputs[:], {bound = true}, policy, NOW)
	defer report_destroy(&report)
	testing.expect(t, built)
	testing.expect(t, .Logs_Unavailable in report.targets[0].warnings)
	testing.expect(t, !report.logs.cap_achieved)

	inputs[0] = {kind = .User, root = "u", policy = policy, unsafe_root = true}
	unsafe, unsafe_built := build(.Preview, inputs[:], {bound = true, run = {state = .Unsupported}}, policy, NOW)
	defer report_destroy(&unsafe)
	testing.expect(t, unsafe_built)
	testing.expect_value(t, unsafe.targets[0].warnings, bit_set[Warning]{.Store_Root_Unsafe})
	testing.expect(t, !unsafe.results.cap_achieved && !unsafe.logs.cap_achieved)
	testing.expect(t, node_aged(NOW - GENERATED_AGE_NANOS - 1, NOW))
	testing.expect(t, !node_aged(NOW - GENERATED_AGE_NANOS, NOW))
	failed_reports_are_empty(t)
}

// The heap behind a tracker, refusing one growth.
@(private = "file")
Growth_Refusal :: struct {
	backing:          mem.Allocator,
	calls, refuse_at: int,
}

@(private = "file")
growth_refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Growth_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.calls == s.refuse_at {return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// A report that could not be completed holds nothing, and every block it took
// was released once.
@(private = "file")
failed_reports_are_empty :: proc(t: ^testing.T) {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&tracking)
	policy, _ := resolve({})
	// More paths than the first capacity of the list, so it has to grow.
	paths: [20]string
	for &p in paths {p = "generated/old"}
	listed := [?]Target_Input{{kind = .User, root = "u", policy = policy, logs = .Missing, aged = paths[:]}}
	// lifetime: state and tracking outlive every report built here.
	state := Growth_Refusal{backing = mem.tracking_allocator(&tracking)}
	allocator := mem.Allocator{growth_refuse, &state}

	healthy, healthy_ok := build(.Apply, listed[:], {bound = true}, policy, NOW, allocator)
	testing.expect(t, healthy_ok && len(healthy.skipped) == len(paths))
	report_destroy(&healthy)
	testing.expect_value(t, len(tracking.allocation_map), 0)

	// The second growth fails with a prefix already collected.
	state.calls, state.refuse_at = 0, 2
	partial, partial_ok := build(.Apply, listed[:], {bound = true}, policy, NOW, allocator)
	testing.expect(t, state.calls >= 2)
	testing.expect(t, !partial_ok && len(partial.skipped) == 0 && cap(partial.skipped) == 0 && partial.count == 0)
	report_destroy(&partial)
	testing.expect_value(t, len(tracking.allocation_map), 0)

	// The log bytes of two targets overflow after the first one's paths were kept.
	large := [?]Log_Entry{log_entry("a", max(u64) - 1, 2 * DAY_NANOS)}
	small := [?]Log_Entry{log_entry("b", 5, 2 * DAY_NANOS)}
	both := [?]Target_Input {
		{kind = .User, root = "u", policy = policy, logs = .Listed, entries = large[:], aged = paths[:]},
		{kind = .Project, root = "p", policy = policy, logs = .Listed, entries = small[:]},
	}
	state.calls, state.refuse_at = 0, 0
	overflowed, overflow_ok := build(.Apply, both[:], {bound = true}, policy, NOW, allocator)
	testing.expect(t, !overflow_ok && len(overflowed.skipped) == 0 && cap(overflowed.skipped) == 0 && overflowed.count == 0)
	report_destroy(&overflowed)
	testing.expect_value(t, len(tracking.allocation_map), 0)
	testing.expect_value(t, len(tracking.bad_free_array), 0)
}
