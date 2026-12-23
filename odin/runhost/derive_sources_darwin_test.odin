#+build darwin
#+test
package runhost

// The CLI, library and guarded derive entries over one settled parent. Every
// call takes its own owner and selection, so nothing may carry from one entry
// to the next. The native platform serves all of them because library_derive
// uses it. Only literal and pass steps run for the join target.

import "core:sys/posix"
import "core:testing"
import st "../runstore"

// What the owner of one guarded call authorizes and what it was shown.
@(private = "file")
Source_Grant :: struct {
	parent, child, revision: u64,
	calls:                   int,
}

@(private = "file")
source_admit :: proc(ctx: rawptr, o: Rerun_Observed) -> bool {
	g := (^Source_Grant)(ctx)
	g.calls += 1
	return o.parent == g.parent && o.child == g.child && o.revision == g.revision && o.step == "end" &&
		o.grant == grant_fingerprint(true, derive_grant()) && o.source_verified && o.child_free
}

@(private = "file")
source_parent :: proc(t: ^testing.T, h: ^Hist, buf: ^[posix.PATH_MAX + 1]u8) -> (before: Receipt_Data, ok: bool) {
	if !derive_hist_open(t, h, buf) || !hist_run(t, h, -1) {return}
	if !testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None) {return}
	reason: st.Reason
	before, reason = session_read(h.root, SELECT_PARENT)
	return before, testing.expect_value(t, reason, st_none()) && testing.expect(t, before.revision > 0)
}

@(private = "file")
source_parent_unchanged :: proc(t: ^testing.T, root: string, before: Receipt_Data) {
	after, reason := session_read(root, SELECT_PARENT)
	testing.expect_value(t, reason, st_none())
	testing.expect(t, after.revision == before.revision && after.chain == before.chain && after.terminal == before.terminal)
}

// The published child reads back from the selected parent head with the same
// ordered carry as every other entry. The first call records the carry.
@(private = "file")
source_child :: proc(t: ^testing.T, root: string, child: u64, before: Receipt_Data, carry: ^Lineage_Projection) {
	p := new(Lineage_Projection)
	defer free(p)
	if !testing.expect_value(t, lineage_project(root, child, p), st_none()) {return}
	testing.expect(t, p.l.parent == SELECT_PARENT && p.l.child == child)
	testing.expect(t, p.l.revision == before.revision && p.l.chain == before.chain)
	testing.expect(t, p.l.form == .Joined && p.l.count == 2)
	testing.expect(t, p.l.origins[0].key.ticket.item == 0 && p.l.origins[1].key.ticket.item == 1)
	testing.expect_value(t, p.terminal, before.terminal.cause)
	if carry.l.count == 0 {
		carry^ = p^
	} else {
		testing.expect(t, p.l.input == carry.l.input && p.l.origins == carry.l.origins && p.l.step == carry.l.step)
	}
}

@(test)
derive_entry_independence :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	before, ready := source_parent(t, &h, &tmpl)
	if !ready {return}
	carry := new(Lineage_Projection)
	defer free(carry)
	out := new(Report)
	defer free(out)
	res := new(Derive_Outcome)
	defer free(res)

	Entry :: enum {Cli, Library_Absent, Library_Matching, Guarded}
	order := [?]Entry{.Cli, .Guarded, .Library_Matching, .Cli, .Library_Absent, .Guarded, .Library_Absent, .Library_Matching, .Cli}
	child := u64(200)
	for entry in order {
		req := derive_request(&h, child, "end")
		if entry == .Guarded {
			authorized := Source_Grant{parent = SELECT_PARENT, child = child, revision = before.revision}
			guard := Rerun_Guard{admit = source_admit, admit_ctx = &authorized}
			confirmed := rerun_execute(req, &guard, native_platform(), context.allocator)
			testing.expect_value(t, confirmed.outcome, Rerun_Outcome.Confirmed)
			testing.expect(t, confirmed.published && confirmed.child == child && confirmed.revision == before.revision)
			testing.expect(t, confirmed.terminal == .Succeeded)
			testing.expect(t, authorized.calls == 1 && guard.asked == 1 && guard.admissions == 1)
		} else {
			code: int
			#partial switch entry {
			case .Cli:
				code = rerun_derive(req, native_platform(), context.allocator, out, res)
			case .Library_Absent:
				code = library_derive(req, nil, context.allocator, out, res)
			case .Library_Matching:
				code = library_derive(req, before.revision, context.allocator, out, res)
			}
			testing.expect_value(t, code, 0)
			testing.expect(t, out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded)
			testing.expect(t, res.published && res.parent == SELECT_PARENT && res.child == child)
			testing.expect(t, res.revision == before.revision && res.chain == before.chain)
			testing.expect(t, res.n_deliveries == 2 && res.deliveries[0].slot == 0 && res.deliveries[1].slot == 1)
		}
		source_child(t, h.root, child, before, carry)
		child += 1
	}
	source_parent_unchanged(t, h.root, before)
}

@(test)
derive_entry_refusal :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	before, ready := source_parent(t, &h, &tmpl)
	if !ready {return}
	carry := new(Lineage_Projection)
	defer free(carry)
	out := new(Report)
	defer free(out)
	res := new(Derive_Outcome)
	defer free(res)
	req := derive_request(&h, 300, "end")

	// Zero is a present revision and never matches this parent. The second
	// stale value follows a fresh reopen by the previous refusal.
	for stale in ([]u64{0, before.revision + 1}) {
		code := library_derive(req, stale, context.allocator, out, res)
		testing.expect_value(t, code, 1)
		testing.expect_value(t, report_code(out), "stale_revision")
		testing.expect(t, !res.published && derive_names_absent(t, h.root, req.child))
		source_parent_unchanged(t, h.root, before)
	}

	// A well formed grant that the parent did not seal is refused by every
	// entry, and a guarded call is never asked.
	wrong := req
	wrong.grant.executable = "/bin/true"
	code := rerun_derive(wrong, native_platform(), context.allocator, out, res)
	testing.expect(t, code == 1 && !res.published)
	testing.expect_value(t, report_code(out), "denied")
	code = library_derive(wrong, before.revision, context.allocator, out, res)
	testing.expect(t, code == 1 && !res.published)
	testing.expect_value(t, report_code(out), "denied")
	authorized := Source_Grant{parent = SELECT_PARENT, child = req.child, revision = before.revision}
	guard := Rerun_Guard{admit = source_admit, admit_ctx = &authorized}
	denied := rerun_execute(wrong, &guard, native_platform(), context.allocator)
	testing.expect_value(t, denied.outcome, Rerun_Outcome.Refused)
	testing.expect(t, !denied.published && authorized.calls == 0 && guard.admissions == 0)
	testing.expect(t, derive_names_absent(t, h.root, req.child))
	source_parent_unchanged(t, h.root, before)

	// The owner callback holds an older revision than the one observed.
	outdated := Source_Grant{parent = SELECT_PARENT, child = req.child, revision = before.revision - 1}
	guard = Rerun_Guard{admit = source_admit, admit_ctx = &outdated}
	denied = rerun_execute(req, &guard, native_platform(), context.allocator)
	testing.expect_value(t, denied.outcome, Rerun_Outcome.Refused)
	testing.expect(t, !denied.published && denied.terminal == .Missing)
	testing.expect(t, outdated.calls == 1 && guard.asked == 1 && guard.admissions == 0)
	testing.expect(t, derive_names_absent(t, h.root, req.child))
	source_parent_unchanged(t, h.root, before)

	// The same free ID succeeds with fresh valid authority.
	guard = Rerun_Guard{admit = source_admit, admit_ctx = &authorized}
	confirmed := rerun_execute(req, &guard, native_platform(), context.allocator)
	testing.expect_value(t, confirmed.outcome, Rerun_Outcome.Confirmed)
	testing.expect(t, confirmed.published && confirmed.terminal == .Succeeded)
	testing.expect(t, authorized.calls == 1 && guard.admissions == 1)
	source_child(t, h.root, req.child, before, carry)
	source_parent_unchanged(t, h.root, before)
}
