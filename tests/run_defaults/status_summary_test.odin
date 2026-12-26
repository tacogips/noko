#+test
#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"
import "core:os"
import "core:sys/posix"
import "core:testing"

// Defined only in the staged package together with its admission counter.
@(private)
summary_admissions: int

@(test)
summary_preserves_frozen_evidence :: proc(t: ^testing.T) {
	store := os.get_env("SUMMARY_STORE", context.temp_allocator)
	kind := os.get_env("SUMMARY_KIND", context.temp_allocator)
	binding := os.get_env("SUMMARY_BINDING", context.temp_allocator)
	if !testing.expect(t, store != "" && kind != "", "summary fixture is required") {return}

	projected, p_err := new(Report)
	if !testing.expect(t, p_err == nil && projected != nil) {return}
	defer free(projected)
	full, f_err := new(Report)
	if !testing.expect(t, f_err == nil && full != nil) {return}
	defer free(full)
	tail := []string{"--store", store, "--run-id", "1"}

	testing.expect_value(t, status_summary(tail, projected), 0)
	if !testing.expect_value(t, projected.kind, Report_Kind.View_Report) {return}
	if kind == "full" {
		testing.expect_value(t, status_snapshot(tail, full), 0)
		testing.expect(t, projected.view.has_plan && full.view.has_plan)
		testing.expect(t, projected.view == full.view, "complete report view is preserved")
		return
	}
	if kind == "reduced" || kind == "required" {
		// The existing CLI accepts bindings on resume. This run is settled and
		// already has its receipt, so the full reopen returns without a write.
		req, parsed := parse_request("resume", {"--store", store, "--run-id", "1", "--param", binding})
		if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return}
		// Required inputs never enter admission, even for a finished run.
		if kind == "required" {
			testing.expect_value(t, summary_admissions, 0)
		}
		testing.expect_value(t, execute(req, native_platform(), context.allocator, full), 0)
		testing.expect(t, full.kind == .View_Report && full.view.has_plan && full.view.has_terminal)
		v := &projected.view
		testing.expect(t, v.has_snapshot && !v.has_plan && v.plan_revision == {} && v.plan_instance == {})
		testing.expect(t, v.receipt_count == 0 && v.active_count == 0 && v.pending_count == 0 && v.calls_n == 0)
		testing.expect(t, !v.has_pending && v.pending_prompt_len == 0)
		testing.expect(t, v.identity == full.view.identity && v.revision == full.view.revision && v.digest == full.view.digest)
		testing.expect(t, v.has_terminal && v.terminal == full.view.terminal && v.terminal.cause == .Succeeded)
		testing.expect(t, v.used == full.view.used && v.highest_attempt == full.view.highest_attempt && v.highest_attempt > 0)
		return
	}
	check_file_projection(t, store, kind, projected, full)
}

@(private = "file")
check_file_projection :: proc(t: ^testing.T, store, kind: string, projected, full: ^Report) {
	tail := []string{"--store", store, "--run-id", "1"}
	testing.expect_value(t, status_snapshot(tail, full), 0)
	testing.expect(t, projected.view == full.view, "file report view is preserved")
	root, _, _, reason := walk_root(store)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer testing.expect_value(t, posix.close(posix.FD(root)), posix.result.OK)
	header, head, status := st.committed(root, 1)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}

	s, alloc_err := new(Session)
	if !testing.expect(t, alloc_err == nil && s != nil) {return}
	defer free(s)
	s.root_fd, s.identity, s.header, s.summary = root, head.identity, header, head
	projected^ = {}
	fill_summary(s, projected)
	if !testing.expect_value(t, projected.kind, Report_Kind.View_Report) {return}
	v := &projected.view
	testing.expect(t, v.identity == full.view.identity && v.revision == full.view.revision && v.digest == full.view.digest)
	testing.expect(t, v.pending_prompt_len == 0)
	if kind == "park" {
		testing.expect(t, full.view.has_pending && !v.has_terminal && v.has_pending &&
			v.pending_key == full.view.pending_key && v.pending_revision == full.view.pending_revision,
			"journal projection must match the committed Park key and revision")
	} else {
		testing.expect(t, kind == "settled" && !full.view.has_pending && !v.has_pending)
	}

	// The verifier must refuse a head that changed since owner inspection.
	s.summary.revision -= 1
	projected^ = {}
	fill_summary(s, projected)
	testing.expect(t, report_code(projected) == "stale_validate" && projected.view == {})
	s.summary = head
	s.header.limit += 1
	projected^ = {}
	fill_summary(s, projected)
	testing.expect(t, report_code(projected) == "stale_validate" && projected.view == {})
	s.header = header
	s.identity.run_id = 2 // The private fixture contains only run 1.
	projected^ = {}
	fill_summary(s, projected)
	testing.expect(t, report_code(projected) == "missing_read" && projected.view == {})

	wait: Summary_Observer
	key := full.view.pending_key
	answers := [?]rs.Operation{.Answer_True, .Answer_False}
	for answer in answers {
		park := rs.Record{event = {op = .Park, key = key}}
		unrelated := rs.Record{event = {op = .Dispatch}}
		answer_record := rs.Record{event = {op = answer, key = key}}
		// lifetime: the stack fold and records remain live during each call.
		observe_wait(&wait, 1, {}, nil)
		observe_wait(&wait, 2, {}, &park)
		observe_wait(&wait, 3, {}, &unrelated)
		testing.expect(t, wait.pending && wait.key == key && wait.revision == 2)
		observe_wait(&wait, 4, {}, &answer_record)
		testing.expect(t, wait == {})
	}
}
