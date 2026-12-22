#+test
#+build darwin
package runhost

// Derive over real local histories. Each parent is a committed, settled run
// written through the production prepare, append and result paths. The child
// is published and driven by rerun_derive, then reopened through the ordinary
// status, resume and cancel operations. Only the worker selection starts a
// physical child, and it runs the local /bin/false fixture.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

Derive_Ctx :: struct {
	calls:        int,
	cancel_after: int, // 0 never, else cancel from the call after this many
}

derive_signalled :: proc(ctx: rawptr) -> bool {
	c := (^Derive_Ctx)(ctx)
	c.calls += 1
	return c.cancel_after > 0 && c.calls > c.cancel_after
}

derive_platform :: proc(c: ^Derive_Ctx) -> Platform {
	return Platform{
		ctx = c, arm = fake_arm, disarm = fake_disarm, signalled = derive_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
}

derive_grant :: proc() -> fr.Grant {
	return fr.Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "m-1"}
}

derive_hist_open :: proc(t: ^testing.T, h: ^Hist, buf: ^[posix.PATH_MAX + 1]u8) -> bool {
	h.root = fixture_store(t, buf, "/rh-derive-XXXXXX")
	return derive_hist_open_at(t, h, derive_grant(), 1000, 100000)
}

// The same parent at a caller-chosen root, grant, start time, time budget and plan.
derive_hist_open_at :: proc(t: ^testing.T, h: ^Hist, grant: fr.Grant, start_ms, deadline_ms: u64, plan := SELECT_PLAN) -> bool {
	reason: st.Reason
	h.root_fd, h.device, h.inode, reason = walk_root(h.root)
	if !testing.expect_value(t, reason, st_none()) {return false}
	status: st.Status
	h.token, status = st.acquire(&h.owner, h.root_fd, h.device, h.inode)
	if !testing.expect(t, status.reason == .None && h.token != 0) {return false}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(SELECT_PARENT)
	copy(name[2:], hex[:])
	h.host, reason = make_host_dir(h.root_fd, string(name[:]))
	if !testing.expect_value(t, reason, st_none()) {return false}
	source := transmute([]u8)plan
	fp, boot := grant_fingerprint(true, grant), arr16(1)
	h.header = rs.Header{
		identity = {run_id = SELECT_PARENT, definition = sha256(source), policy = policy_digest(fp, boot, 16, start_ms, deadline_ms, 0)},
		limit = 16, start_ms = start_ms, deadline_ms = deadline_ms,
	}
	built: bool
	h.binding_bytes, built = build_binding(h.header, boot, fp)
	if !testing.expect(t, built) {return false}
	if !testing.expect_value(t, write_immutable(h.host, "source", source, h.device), st_none()) {return false}
	if !testing.expect_value(t, write_immutable(h.host, "binding", h.binding_bytes[:], h.device), st_none()) {return false}
	code: fr.Code
	h.plan, code = fr.plan_compile(source, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return false}
	h.binding = st.Binding{plan = h.plan, identity = h.header.identity}
	h.head, h.scratch = new(rs.Workspace), new(rs.Workspace)
	created: st.Commit_Result
	created, h.stamp = st.create(&h.owner, h.token, h.header, h.binding, h.head)
	h.ctx = Result_Ctx{host_fd = h.host, device = h.device, identity = h.header.identity}
	h.clock = start_ms + 1
	return testing.expect_value(t, created.status.reason, st_none())
}

derive_names_absent :: proc(t: ^testing.T, root: string, id: u64) -> bool {
	fd, _, _, reason := walk_root(root)
	if !testing.expect_value(t, reason, st_none()) {return false}
	defer close_fd(fd)
	hex := id_hex(id)
	host: [18]u8
	copy(host[:2], "h-")
	copy(host[2:], hex[:])
	a, au := entry_exists(fd, string(host[:]))
	b, bu := entry_exists(fd, string(hex[:]))
	return !a && !au && !b && !bu
}

derive_request :: proc(h: ^Hist, child: u64, step: string) -> Derive_Request {
	return Derive_Request{root = h.root, parent = SELECT_PARENT, child = child, step_id = step, has_grant = true, grant = derive_grant()}
}

@(test)
derive_publishes_join_child_and_leaves_parent_untouched :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	before, before_reason := session_read(h.root, SELECT_PARENT)
	testing.expect_value(t, before_reason, st_none())
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)

	c: Derive_Ctx
	out: Report
	res: Derive_Outcome
	code := rerun_derive(derive_request(&h, 99, "end"), derive_platform(&c), context.allocator, &out, &res)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out.kind, Report_Kind.View_Report)
	testing.expect(t, out.view.has_terminal && out.view.terminal.cause == .Succeeded)
	// The join and the pass after it are the only executed tickets.
	testing.expect_value(t, out.view.used, u32(2))
	testing.expect(t, res.published && res.parent == SELECT_PARENT && res.child == 99)
	testing.expect_value(t, res.revision, before.revision)
	testing.expect_value(t, res.chain, before.chain)
	testing.expect(t, res.kind == .Ready && res.form == .Joined && res.count == 2 && res.n_deliveries == 2)
	testing.expect(t, res.deliveries[0].child == 99 && res.deliveries[0].source == SELECT_PARENT && res.deliveries[0].slot == 0)
	testing.expect(t, res.deliveries[1].slot == 1 && res.deliveries[0].origin != res.deliveries[1].origin)

	// The confirmed receipt is derived and reopen reproduces the terminal.
	receipt, reason := session_read(h.root, 99)
	testing.expect_value(t, reason, st_none())
	testing.expect(t, binding_is_derived(receipt.binding[:]) && receipt.terminal.cause == .Succeeded)
	bp: Bar_Ctx
	platform := Platform{ctx = &bp, arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot}
	req, kind := parse_request("status", {"--store", h.root, "--run-id", "99"})
	testing.expect_value(t, kind, Parse_Kind.Ok)
	reopened: Report
	testing.expect_value(t, execute(req, platform, context.allocator, &reopened), 0)
	testing.expect(t, reopened.kind == .View_Report && reopened.view.has_terminal && reopened.view.terminal.cause == .Succeeded)

	// The parent is the same confirmed head.
	after, after_reason := session_read(h.root, SELECT_PARENT)
	testing.expect_value(t, after_reason, st_none())
	testing.expect(t, after.revision == before.revision && after.chain == before.chain && after.terminal == before.terminal)
}

@(test)
derive_refuses_without_creating_any_child_name :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	c: Derive_Ctx
	out: Report
	res: Derive_Outcome

	// A live owner makes a racing creator fail at acquisition.
	code := rerun_derive(derive_request(&h, 60, "end"), derive_platform(&c), context.allocator, &out, &res)
	testing.expect(t, code == 1 && report_code(&out) == "busy_acquire" && !res.published)
	testing.expect(t, derive_names_absent(t, h.root, 60))

	// Take the origin of the second item before the owner closes.
	good, good_status := hist_select(&h, "end")
	if !testing.expect_value(t, good_status.reason, Select_Reason.None) || !testing.expect(t, good != nil) {return}
	origin := good.origins[1]
	selection_release(&good, context.allocator)
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)

	wrong := derive_request(&h, 61, "end")
	wrong.grant.executable = "/bin/true"
	code = rerun_derive(wrong, derive_platform(&c), context.allocator, &out, &res)
	testing.expect(t, code == 1 && report_code(&out) == "denied" && !res.published)
	absent := derive_request(&h, 62, "end")
	absent.has_grant, absent.grant = false, {}
	code = rerun_derive(absent, derive_platform(&c), context.allocator, &out, &res)
	testing.expect(t, code == 1 && report_code(&out) == "denied")
	code = rerun_derive(derive_request(&h, 63, "nope"), derive_platform(&c), context.allocator, &out, &res)
	testing.expect(t, code == 1 && report_code(&out) == "rerun_unknown_step")
	for bad in ([]Derive_Request{derive_request(&h, 0, "end"), derive_request(&h, SELECT_PARENT, "end"), derive_request(&h, 64, "")}) {
		testing.expect_value(t, rerun_derive(bad, derive_platform(&c), context.allocator, &out, &res), 2)
	}
	stopped := Derive_Ctx{cancel_after = 0}
	platform := derive_platform(&stopped)
	platform.signalled = proc(ctx: rawptr) -> bool {return true}
	code = rerun_derive(derive_request(&h, 65, "end"), platform, context.allocator, &out, &res)
	testing.expect(t, code == 1 && report_code(&out) == "cancelled")

	// A removed result blob is never accepted from the journal alone.
	name := result_name(origin.key, origin.ref)
	nbuf, named := name_buffer(string(name[:]))
	testing.expect(t, named && posix.unlinkat(posix.FD(h.host), cname_of(&nbuf), {}) == .OK)
	code = rerun_derive(derive_request(&h, 66, "end"), derive_platform(&c), context.allocator, &out, &res)
	testing.expect(t, code == 1 && !res.published)
	for id in ([]u64{60, 61, 62, 63, 64, 65, 66}) {
		testing.expect(t, derive_names_absent(t, h.root, id))
	}
}

@(test)
derive_repeat_never_overwrites_or_relaunches_the_child :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	c: Derive_Ctx
	out: Report
	res: Derive_Outcome
	testing.expect_value(t, rerun_derive(derive_request(&h, 70, "end"), derive_platform(&c), context.allocator, &out, &res), 0)
	first, first_reason := session_read(h.root, 70)
	testing.expect_value(t, first_reason, st_none())

	again: Report
	other: Derive_Outcome
	code := rerun_derive(derive_request(&h, 70, "after"), derive_platform(&c), context.allocator, &again, &other)
	testing.expect(t, code == 1 && report_code(&again) == "stale_reserve" && !other.published)
	second, second_reason := session_read(h.root, 70)
	testing.expect_value(t, second_reason, st_none())
	testing.expect(t, second.revision == first.revision && second.chain == first.chain && second.terminal == first.terminal)
}

@(test)
derive_child_keeps_cancellation_priority_after_publication :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	// The first sample precedes publication. Every later one asks for stop.
	c := Derive_Ctx{cancel_after = 1}
	out: Report
	res: Derive_Outcome
	code := rerun_derive(derive_request(&h, 80, "end"), derive_platform(&c), context.allocator, &out, &res)
	testing.expect_value(t, code, 130)
	testing.expect(t, res.published && out.view.has_terminal && out.view.terminal.cause == .Cancelled)
	receipt, reason := session_read(h.root, 80)
	testing.expect(t, reason == st_none() && receipt.terminal.cause == .Cancelled)
}

// Stage a committed but unfinished child with the production pieces, as a
// crashed derive would have left it after publication.
derive_craft :: proc(t: ^testing.T, h: ^Hist, child: u64, ws: ^rs.Workspace) -> bool {
	sel, status := hist_select(h, "end")
	if !testing.expect_value(t, status.reason, Select_Reason.None) || !testing.expect(t, sel != nil) {return false}
	defer selection_release(&sel, context.allocator)
	l := Lineage{child = child, definition = sel.parent_definition, boot = arr16(1), grant = grant_fingerprint(true, derive_grant()), limit = 16, start_ms = 1000, deadline_ms = 100000}
	if !testing.expect(t, selection_lineage(sel, &l)) {return false}
	binding, manifest, built := derived_binding_build(l)
	header, sealed := lineage_header(&l, manifest[:])
	if !testing.expect(t, built && sealed) {return false}
	hex := id_hex(child)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], hex[:])
	host, reason := make_host_dir(h.root_fd, string(name[:]))
	if !testing.expect_value(t, reason, st_none()) {return false}
	defer close_fd(host)
	source := transmute([]u8)string(SELECT_PLAN)
	staged := write_immutable(host, "source", source, h.device) == .None && write_immutable(host, LINEAGE_NAME, manifest[:], h.device) == .None &&
		write_immutable(host, "binding", binding[:], h.device) == .None
	if !testing.expect(t, staged) {return false}
	seed := new(Derived_Seed)
	defer {
		derived_seed_release(seed)
		free(seed)
	}
	if !testing.expect_value(t, derived_seed_reconstruct(seed, h.root_fd, h.device, binding[:], manifest[:], h.plan), st_none()) {return false}
	created, _ := st.create_derived(&h.owner, h.token, header, st.Binding{plan = h.plan, identity = header.identity}, seed.seed, ws)
	return testing.expect_value(t, created.status.reason, st_none())
}

@(test)
derived_child_reopens_resumes_and_cancels_like_any_run :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	spaces: [3]^rs.Workspace
	for i in 0 ..< len(spaces) {spaces[i] = new(rs.Workspace)}
	defer for ws in spaces {free(ws)}
	for child, i in ([]u64{120, 121, 122}) {
		if !derive_craft(t, &h, child, spaces[i]) {return}
	}
	bp: Bar_Ctx
	platform := Platform{ctx = &bp, arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot}

	// With the owner live, cancellation places the marker and stays pending.
	busy, bkind := parse_request("cancel", {"--store", h.root, "--run-id", "121"})
	testing.expect_value(t, bkind, Parse_Kind.Ok)
	pending: Report
	testing.expect_value(t, execute(busy, platform, context.allocator, &pending), 1)
	testing.expect_value(t, pending.kind, Report_Kind.Pending_Cancel)
	hex := id_hex(121)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], hex[:])
	host, reason := open_named_dir(h.root_fd, string(name[:]))
	if !testing.expect_value(t, reason, st_none()) {return}
	testing.expect(t, marker_present(host, h.device))
	close_fd(host)
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)

	// A wrong grant is denied before any recovery mutation.
	wrong, wkind := parse_request("resume", {"--store", h.root, "--run-id", "120", "--authorize-launch", "--claude", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"})
	testing.expect_value(t, wkind, Parse_Kind.Ok)
	denied: Report
	testing.expect_value(t, execute(wrong, platform, context.allocator, &denied), 1)
	testing.expect_value(t, report_code(&denied), "denied")

	// The sealed grant resumes the child to its terminal through the driver.
	right, rkind := parse_request("resume", {"--store", h.root, "--run-id", "120", "--authorize-launch", "--claude", "/bin/false", "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"})
	testing.expect_value(t, rkind, Parse_Kind.Ok)
	resumed: Report
	testing.expect_value(t, execute(right, platform, context.allocator, &resumed), 0)
	testing.expect(t, resumed.view.has_terminal && resumed.view.terminal.cause == .Succeeded && resumed.view.used == 2)

	// Plain cancellation of an interrupted child ends it cancelled.
	cancel, ckind := parse_request("cancel", {"--store", h.root, "--run-id", "122"})
	testing.expect_value(t, ckind, Parse_Kind.Ok)
	cancelled: Report
	testing.expect_value(t, execute(cancel, platform, context.allocator, &cancelled), 0)
	testing.expect(t, cancelled.view.has_terminal && cancelled.view.terminal.cause == .Cancelled)
}

@(test)
derive_worker_child_regenerates_the_wave_with_fresh_calls :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	c: Derive_Ctx
	out: Report
	res: Derive_Outcome
	code := rerun_derive(derive_request(&h, 90, "each"), derive_platform(&c), context.allocator, &out, &res)
	testing.expect(t, res.published && res.kind == .Wave && res.count == 0 && res.n_deliveries == 0)
	testing.expect(t, code != 2 && out.view.has_terminal)
	// Serial 1 is the reserved wave context, so workers start at serial 2.
	testing.expect(t, out.view.used >= 2)
	receipt, reason := session_read(h.root, 90)
	testing.expect(t, reason == st_none() && receipt.terminal.cause != .None && binding_is_derived(receipt.binding[:]))
}

@(test)
derive_allocation_failures_leave_no_child_and_no_leak :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	for at in 1 ..= 12 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		c: Derive_Ctx
		out: Report
		res: Derive_Outcome
		code := rerun_derive(derive_request(&h, 150, "end"), derive_platform(&c), a, &out, &res)
		testing.expect(t, fa.live == 0)
		if !res.published {
			testing.expect(t, code == 1 && out.kind == .Error)
			testing.expect(t, derive_names_absent(t, h.root, 150))
		} else {
			break
		}
	}
}
