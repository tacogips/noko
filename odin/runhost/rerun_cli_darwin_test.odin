#+test
#+build darwin
package runhost

// The lineage projection and the redacted report over a real derived child.
// The parent is a committed settled run and the child is published and driven
// by rerun_derive. The projection and the report formatter are then checked
// for exact qualified counts, stable bytes, redaction and read-only reopen.

import "core:strings"
import "core:sys/posix"
import "core:testing"
import rs "../runstate"
import st "../runstore"

@(private)
cli_derive :: proc(t: ^testing.T, h: ^Hist, child: u64, step: string, out: ^Report, res: ^Derive_Outcome) -> int {
	c: Derive_Ctx
	return rerun_derive(derive_request(h, child, step), derive_platform(&c), context.allocator, out, res)
}

@(private)
cli_render :: proc(storage: []u8, p: ^Lineage_Projection) -> string {
	b := Builder{buf = storage, ok = true}
	bput_lineage(&b, p)
	return string(storage[:b.n]) if b.ok else ""
}

@(test)
lineage_counts_executed_accepted_and_imports_separately :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	out: Report
	res: Derive_Outcome
	testing.expect_value(t, cli_derive(t, &h, 90, "end", &out, &res), 0)

	p: Lineage_Projection
	testing.expect_value(t, lineage_project(h.root, 90, &p), st_none())
	testing.expect(t, p.l.parent == SELECT_PARENT && p.l.child == 90 && p.l.count == 2 && p.l.form == .Joined)
	testing.expect_value(t, p.parent_state, Parent_State.Plain)
	testing.expect_value(t, p.terminal, rs.Cause.Succeeded)
	testing.expect(t, p.counts.known)
	// The join and the pass run in the child. The two worker results are imports.
	testing.expect_value(t, p.counts.totals.executed, u32(2))
	testing.expect_value(t, p.counts.totals.accepted, u32(2))
	testing.expect_value(t, p.counts.totals.imports, u32(2))
	testing.expect(t, p.counts.totals.reservations >= p.counts.totals.executed)
	sum: u32
	for n in p.counts.steps {sum += n}
	testing.expect_value(t, sum, p.counts.totals.executed)
	testing.expect_value(t, p.counts.steps[p.l.step], u32(1))
}

@(test)
lineage_report_is_stable_redacted_and_read_only :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	out: Report
	res: Derive_Outcome
	testing.expect_value(t, cli_derive(t, &h, 91, "end", &out, &res), 0)

	before, before_reason := session_read(h.root, 91)
	testing.expect_value(t, before_reason, st_none())
	first, second: Lineage_Projection
	testing.expect_value(t, lineage_project(h.root, 91, &first), st_none())
	testing.expect_value(t, lineage_project(h.root, 91, &second), st_none())
	a, b: [4096]u8
	text_a, text_b := cli_render(a[:], &first), cli_render(b[:], &second)
	testing.expect(t, len(text_a) > 0 && text_a == text_b)
	testing.expect(t, strings.has_prefix(text_a, "{\"parent\":\"41\",\"child\":\"91\",\"head_revision\":\""))
	testing.expect(t, strings.contains(text_a, "\"deliveries\":[{\"slot\":\"0\",\"origin_run\":\"41\""))
	testing.expect(t, strings.contains(text_a, "\"destination\":[\"91\",\""))
	testing.expect(t, strings.contains(text_a, "\"counts\":{\"reservations\":\""))
	testing.expect(t, strings.contains(text_a, "\"imports\":\"2\""))
	// Nothing of the grant, the paths or the carried texts is reported.
	for secret in ([]string{"/bin/false", "/tmp", "m-1", "left", "right", h.root}) {
		testing.expectf(t, !strings.contains(text_a, secret), "report holds %q", secret)
	}

	// The full rerun report wraps the same lineage bytes and the child outcome.
	big: [LINEAGE_REPORT_BYTES]u8
	rb := Builder{buf = big[:], ok = true}
	scratch: Lineage_Projection
	render_rerun(&rb, h.root, &res, &out, &scratch)
	full := string(big[:rb.n])
	testing.expect(t, rb.ok && strings.has_prefix(full, "{\"rerun\":{\"parent\":\"41\",\"child\":\"91\",\"selection\":{"))
	testing.expect(t, strings.contains(full, text_a))
	testing.expect(t, strings.contains(full, "\"outcome\":{\"cause\":\"succeeded\""))
	testing.expect(t, strings.has_suffix(full, "}}\n"))
	for secret in ([]string{"/bin/false", "/tmp", "m-1", h.root}) {
		testing.expectf(t, !strings.contains(full, secret), "report holds %q", secret)
	}

	// Reading changed nothing.
	after, after_reason := session_read(h.root, 91)
	testing.expect_value(t, after_reason, st_none())
	testing.expect(t, after.revision == before.revision && after.chain == before.chain && after.terminal == before.terminal)
}

@(test)
lineage_refuses_plain_runs_and_absent_children_and_reports_null_lineage :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	p: Lineage_Projection
	// A plain run is not a derived run.
	testing.expect(t, lineage_project(h.root, SELECT_PARENT, &p) != st_none())
	testing.expect(t, p.l.child == 0)
	// An absent child is unavailable and leaves no name behind.
	testing.expect(t, lineage_project(h.root, 777, &p) != st_none())
	testing.expect(t, derive_names_absent(t, h.root, 777))

	// A report whose lineage cannot be read keeps the outcome and prints null.
	out: Report
	report_error(&out, "io")
	res := Derive_Outcome{published = true, parent = SELECT_PARENT, child = 777}
	big: [LINEAGE_REPORT_BYTES]u8
	rb := Builder{buf = big[:], ok = true}
	render_rerun(&rb, h.root, &res, &out, &p)
	full := string(big[:rb.n])
	testing.expect(t, rb.ok && strings.contains(full, "\"lineage\":null,\"outcome\":{\"error\":\"io\"}}}\n"))
}

@(test)
repeated_rerun_of_one_child_is_refused_and_leaves_the_report_stable :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	out, again: Report
	res, other: Derive_Outcome
	testing.expect_value(t, cli_derive(t, &h, 92, "end", &out, &res), 0)
	p, q: Lineage_Projection
	testing.expect_value(t, lineage_project(h.root, 92, &p), st_none())
	testing.expect_value(t, cli_derive(t, &h, 92, "after", &again, &other), 1)
	testing.expect(t, !other.published)
	testing.expect_value(t, lineage_project(h.root, 92, &q), st_none())
	a, b: [4096]u8
	testing.expect(t, cli_render(a[:], &p) == cli_render(b[:], &q))
}
