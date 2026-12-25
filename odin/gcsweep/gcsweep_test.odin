#+test
package gcsweep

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
families_group_and_protect_as_a_whole :: proc(t: ^testing.T) {
	old := NOW - 40 * DAY_NANOS
	members := [?]Member {
		{id = "done", status = .Completed, has_time = true, updated_ns = old, header = 2, payload = 3, artifact = 5},
		{id = "child", parent = "done", status = .Failed, has_time = true, updated_ns = old + 1, header = 1, payload = 1},
		{id = "run", status = .Completed, has_time = true, updated_ns = old, header = 1},
		{id = "live", parent = "run", status = .Running, has_time = true, updated_ns = old, header = 1},
		{id = "orphan", parent = "gone", status = .Completed, has_time = true, updated_ns = old, header = 1},
		{id = "kept", status = .Running, has_time = true, updated_ns = old, header = 1, hazards = {.Kept_Workflow}},
		{id = "future", status = .Completed, has_time = true, updated_ns = NOW + 1, header = 1},
		{id = "empty", status = .Completed, has_time = true, updated_ns = old, header = 4},
	}
	results, ok := family_candidates(members[:], .Results, NOW)
	defer delete(results)
	testing.expect(t, ok)
	Expect :: struct {
		name:   string,
		bytes:  u64,
		reason: Reason,
	}
	expected := [?]Expect {
		{"done", 7, .None},
		{"run", 2, .Nonterminal_Or_Conflicting_Status},
		{"gone", 1, .Unresolved_Lineage},
		{"kept", 1, .Kept_Workflow},
		{"future", 1, .Unknown_Or_Future_Timestamp},
		{"empty", 4, .None},
	}
	testing.expect_value(t, len(results), len(expected))
	for want, i in expected {
		if i >= len(results) {break}
		testing.expect_value(t, results[i].name, want.name)
		testing.expect_value(t, results[i].bytes, want.bytes)
		testing.expect_value(t, results[i].protection, want.reason)
	}
	// Messages follow payload and artifact lengths and skip empty families.
	messages, messages_ok := family_candidates(members[:], .Messages, NOW)
	defer delete(messages)
	testing.expect(t, messages_ok)
	testing.expect_value(t, len(messages), 1)
	testing.expect_value(t, messages[0].bytes, u64(9))

	cycle := [?]Member{{id = "b", parent = "a"}, {id = "a", parent = "b"}}
	looped, looped_ok := family_candidates(cycle[:], .Results, NOW)
	defer delete(looped)
	testing.expect(t, looped_ok)
	testing.expect_value(t, len(looped), 1)
	testing.expect_value(t, looped[0].protection, Reason.Unresolved_Lineage)

	huge := [?]Member{{id = "x", header = MAX_FAMILY_BYTES, payload = 1}}
	_, huge_ok := family_candidates(huge[:], .Results, NOW)
	testing.expect(t, !huge_ok)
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
	for store in ([?]Store {
		{bound = true, database = .Present_Or_Unknown, database_path = "db"},
		{bound = false},
		{bound = true, database = .Absent, database_path = "db"},
	}) {
		report, ok := build(.Apply, inputs[:], store, policy, NOW)
		defer report_destroy(&report)
		testing.expect(t, ok)
		absent := store.bound && store.database == .Absent
		testing.expect_value(t, report_failed(&report), !absent)
		testing.expect_value(t, report.results.cap_achieved, absent)
		testing.expect_value(t, report.targets[0].has_orphans, absent)
		testing.expect_value(t, report.targets[0].reclaimed_database, "db" if absent else "")
		// Only the owner evaluates the shared store.
		testing.expect_value(t, report.targets[1].warnings, bit_set[Warning]{})
		testing.expect(t, !report.targets[1].results.has_policy)
		testing.expect(t, report.messages.follows)
	}
	preview, ok := build(.Preview, inputs[:1], {bound = true, database_path = "db"}, policy, NOW)
	defer report_destroy(&preview)
	testing.expect(t, ok)
	testing.expect_value(t, preview.targets[0].reclaimed_database, "")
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
	unsafe, unsafe_built := build(.Preview, inputs[:], {bound = true, database = .Present_Or_Unknown}, policy, NOW)
	defer report_destroy(&unsafe)
	testing.expect(t, unsafe_built)
	testing.expect_value(t, unsafe.targets[0].warnings, bit_set[Warning]{.Store_Root_Unsafe})
	testing.expect(t, !unsafe.results.cap_achieved && !unsafe.logs.cap_achieved)
	testing.expect(t, node_aged(NOW - GENERATED_AGE_NANOS - 1, NOW))
	testing.expect(t, !node_aged(NOW - GENERATED_AGE_NANOS, NOW))
}
