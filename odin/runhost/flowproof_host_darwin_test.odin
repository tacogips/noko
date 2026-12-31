#+build darwin
#+test
package runhost

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import fp "../flowplan"
import fr "../flowrun"

@(private)
FP_Coord_Token :: "01000000000000000000000000000000/saved/1"
@(private)
FP_Output :: `{"state":"accepted","id":"synthetic"}`
@(private = "file")
FP_Mail_Output :: `{"ok":true,"data":{"id":"synthetic","status":"created"}}`
@(private = "file")
FP_Binding :: [32]u8{0 = 7}

@(private = "file")
FP_Host :: struct {
	// The catalog sets its counters before launch. The only physical worker
	// borrows these fields after release and the host reads results after join.
	selected: Catalog_Selected,
	expected: Native_Connector_Preview,
	begins, revalidates, releases: int,
	fresh, compare, entries: int,
	reject_second_fresh: bool,
	sample_ms: u64,
	fresh_end, sampled: time.Tick,
	dispatch: Native_Connector_Dispatch, // preview stays empty here
	invalid_dispatch: bool,
}

@(private)
fp_store :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	tmp := os.get_env(buf[:], "TMPDIR")
	if !testing.expect(t, strings.has_prefix(tmp, "/") && tmp != "/", "Flowproof requires a private absolute TMPDIR") {return ""}
	parent: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, len(tmp) < len(parent)) {return ""}
	copy(parent[:], tmp)
	dir := posix.realpath(cstring(&parent[0]), raw_data(buf[:]))
	if !testing.expect(t, dir != nil, "resolve Flowproof TMPDIR") {return ""}
	info: posix.stat_t
	if !testing.expect(t, posix.stat(dir, &info) == .OK && (transmute(u16)info.st_mode)&0o077 == 0 &&
		info.st_uid == posix.geteuid(), "Flowproof TMPDIR must be private to the current user") {return ""}
	n := len(string(dir))
	leaf :: "/flowproof-XXXXXX"
	if !testing.expect(t, n + len(leaf) < len(buf^)) {return ""}
	copy(buf[n:], leaf)
	buf[n + len(leaf)] = 0
	if !testing.expect(t, posix.mkdtemp(raw_data(buf[:])) != nil, "create Flowproof fixture") {return ""}
	return string(buf[:n + len(leaf)])
}

@(private = "file")
fp_bind_sample :: proc(f: ^FP_Host, fresh: bool, preview: Native_Connector_Preview, id, confirm: string, content_ok: bool) -> bool {
	// This synthetic approval is fixed before admission. The adapter never
	// accepts a confirmation, bytes or selected coordinate from the trace oracle.
	if fresh {f.fresh += 1} else {f.compare += 1}
	if preview != f.expected || id != FP_ID || confirm != FP_CONFIRM || !content_ok ||
		(fresh && f.reject_second_fresh && f.fresh > 1) {return false}
	if fresh {f.fresh_end = time.tick_now()}
	return true
}

@(private = "file")
fp_service_bind :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View, grant: ^Service_Grant,
	preview: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	f := (^FP_Host)(ctx)
	if !native_service_grant_matches(grant, op, view) {return {}, false}
	id, confirm: string
	content_ok := true
	#partial switch g in grant^ {
	case Native_Wrike_Grant: id, confirm = g.apply, g.confirm
	case Resend_Grant:
		id, confirm = g.apply, g.confirm
		v, typed := view.(fp.Resend_View)
		content_ok = typed && v.input_sha256 == FP_CONFIRM &&
			(v.operation != .Emails_Update || g.state_account == "reader")
	case DocumentOCR_Grant: id, confirm = g.apply, g.confirmation
	case Gmail_Action_Grant:
		id, confirm = g.apply, g.confirm
		v, typed := view.(fp.Gmail_Action_View)
		content_ok = typed && v.selection.values[.Mail_Hash] == FP_CONFIRM
	case: return {}, false
	}
	return FP_Binding, fp_bind_sample(f, fresh, preview, id, confirm, content_ok)
}

@(private = "file")
fp_mail_approval :: proc(ctx: rawptr, view: fp.Gmail_View, _: Native_Gmail_Binding,
	preview: Native_Connector_Preview, id, confirm: string, fresh: bool) -> ([32]u8, bool) {
	return FP_Binding, fp_bind_sample((^FP_Host)(ctx), fresh, preview, id, confirm, view.mail_sha256 == FP_CONFIRM)
}

@(private = "file")
fp_entry :: proc(f: ^FP_Host, d: Native_Connector_Dispatch, live: bool) -> bool {
	f.entries += 1
	f.dispatch = {policy = d.policy, device = d.device, inode = d.inode, ticket = d.ticket}
	f.invalid_dispatch = f.entries != 1 || f.releases != 1 || f.fresh != 2 || f.compare < 1 ||
		!live || d.preview != f.expected || d.policy == {} || d.inode == 0 ||
		d.ticket.run_id != 98 || d.ticket.step != 1 || d.ticket.serial == 0 || d.ticket.wave != 0 || d.ticket.item != 0
	return !f.invalid_dispatch
}

@(private = "file")
fp_host_platform :: proc(f: ^FP_Host) -> Platform {
	// lifetime: execute_catalog and execute join any worker before returning.
	return {
		ctx = f,
		write = proc(_: rawptr, _: fr.Stream, _: string) -> bool {return true},
		now_ms = proc(ctx: rawptr) -> (u64, bool) {
			fx := (^FP_Host)(ctx)
			fx.sampled = time.tick_now()
			return fx.sample_ms, true
		},
		boot_uuid = proc(_: rawptr) -> ([16]u8, bool) {return [16]u8{0 = 1}, true},
		arm = proc(_: rawptr) -> bool {return true},
		disarm = proc(_: rawptr) {},
		signalled = proc(_: rawptr) -> bool {return false},
		public_native = {
			version = fp.PUBLIC_NATIVE_VERSION,
			cancel = proc(_: rawptr, _: ^Native_Cancel) {},
			services = {f, fp_service_bind,
				proc(ctx: rawptr, d: ^Native_Dispatch, dst: []u8, _: mem.Allocator) -> (int, Native_Result) {
					live := native_service_dispatch_valid(d) && d.service_binding == FP_Binding &&
						d.active(d.live_ctx) && d.live(d.live_ctx)
					if !fp_entry((^FP_Host)(ctx), d.connector, live) {return 0, .Refused}
					return copy(dst, FP_Output), .Ok
				}},
			gmail = {
				ctx = f,
				accepts = proc(_: rawptr, op: fp.Native_Op, _: fp.Gmail_View) -> bool {return op == .Gmail_Draft_Create},
				binding = proc(_: rawptr, _: fp.Native_Op, _: fp.Gmail_View) -> (Native_Gmail_Binding, bool) {
					return {login = {0 = 1}, app_inode = 2, credential_inode = 3, google_inode = 4}, true
				},
				approval = fp_mail_approval,
				draft = proc(ctx: rawptr, d: ^Native_Gmail_Work) -> (Native_Gmail_Draft, Native_Result) {
					live := d.approval == FP_Binding && d.active(d.live_ctx) && d.live(d.live_ctx)
					if !fp_entry((^FP_Host)(ctx), d.dispatch, live) {return {}, .Refused}
					reply: Native_Gmail_Draft
					reply.length = copy(reply.id[:], "synthetic")
					return reply, .Ok
				},
			},
		},
	}
}

@(private = "file")
fp_catalog :: proc(f: ^FP_Host) -> Catalog_Host {
	return {
		ctx = f,
		begin = proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
			fx := (^FP_Host)(ctx)
			fx.begins += 1
			out^ = fx.selected
			return .Ok
		},
		revalidate = proc(ctx: rawptr) -> Catalog_Status {
			(^FP_Host)(ctx).revalidates += 1
			return .Ok
		},
		release = proc(ctx: rawptr) -> bool {
			(^FP_Host)(ctx).releases += 1
			return true
		},
	}
}

@(private)
fp_host_variant :: proc(saved, variant: string, sequence: int) -> bool {
	if variant == "exact" {return sequence == 1 || sequence == 2}
	if sequence != 1 {return false}
	switch variant {
	case "changed_confirmation", "foreign_run", "other_step", "not_fresh", "budget_one": return true
	case "changed_file": return saved == FP_BATCH || saved == FP_UPDATE || saved == FP_DRAFT || saved == FP_SEND
	case "long_mail_budget": return saved == FP_DRAFT || saved == FP_SEND
	case "other_reader_account": return saved == FP_UPDATE
	}
	return false
}

@(private)
fp_prepare_probe :: proc(t: ^testing.T, label: string, inp: FP_Input, plan: ^Admitted, pin, saved_pin: Native_Connector_Preview,
	req: Request, source: string, fd: posix.FD, out: ^FP_Observed) -> bool {
	// Do not make the OS scheduler race a one-millisecond physical deadline.
	// This probe observes real preparation and its deadline in the native slot.
	// The independent catalog run below observes actual worker entry and commit.
	approved_pin := saved_pin
	approved_pin.snapshot.sequence = 1
	f := FP_Host{expected = approved_pin, sample_ms = 1000, reject_second_fresh = inp.variant == "not_fresh"}
	s, err := new(Session, context.allocator)
	if !testing.expectf(t, err == nil, "%s Session allocation", label) {return false}
	defer free(s)
	s.req, s.platform, s.is_native, s.native_live = req, fp_host_platform(&f), true, true
	s.identity = {run_id = req.run_id, policy = {0 = 1}}
	s.boot[0] = 1
	s.host_fd = i32(fd)
	// lifetime: synchronous admission and preparation borrow the caller's plan.
	s.admitted.handle = plan.handle
	s.admitted.has, s.admitted.natives = true, plan.natives
	s.plan = admitted_plan(plan)
	n, encoded := catalog_snapshot_encode(req.snapshot, &s.cat_snap)
	if !testing.expectf(t, encoded && req.has_snapshot && req.snapshot == pin.snapshot, "%s snapshot encoding", label) {return false}
	s.cat_snap_n = n

	out.binding = "Refused"
	bound := native_admit(s)
	if !testing.expectf(t, f.fresh == 1 && f.compare == 0 && f.entries == 0, "%s binding counters %d/%d/%d", label, f.fresh, f.compare, f.entries) {return false}
	if !bound {return true}
	out.binding = "Accepted"
	s.header.start_ms = 1000
	s.header.deadline_ms = req.deadline_ms
	ticket := fr.Ticket{run_id = 99 if inp.variant == "foreign_run" else req.run_id,
		step = 0 if inp.variant == "other_step" else 1, serial = 1}
	_, prepared := native_prepare(s, 0, ticket)
	out.preparation = "Prepared" if prepared else "Refused"
	want_fresh := 1 if inp.variant == "foreign_run" || inp.variant == "other_step" else 2
	if !testing.expectf(t, f.fresh == want_fresh && f.compare == 0 && f.entries == 0,
		"%s preparation counters %d/%d/%d", label, f.fresh, f.compare, f.entries) {return false}
	if f.sampled != {} {
		left, valid := fr.remaining_ms(s.header.start_ms, f.sample_ms, s.header.deadline_ms)
		if !testing.expectf(t, valid, "%s preparation clock", label) {return false}
		out.remainingMs = int(left)
		// A budget refusal has a clock sample but publishes no deadline.
		out.anchoredBeforeSample = !prepared && f.fresh_end != {} && time.tick_diff(f.fresh_end, f.sampled) >= 0
	}
	if !prepared {return true}
	slot := &s.steps.native[0]
	if !testing.expectf(t, slot.connector.ticket == ticket && slot.connector.policy == s.identity.policy &&
		slot.connector.preview == pin, "%s prepared dispatch %v", label, slot.connector.ticket) {return false}
	lower := time.tick_diff(f.sampled, slot.deadline)
	upper := time.tick_diff(f.fresh_end, slot.deadline)
	ms := (lower + time.Millisecond - 1) / time.Millisecond
	if !testing.expectf(t, f.sampled != {} && lower > 0 && ms > 0 && ms*time.Millisecond <= upper &&
		upper < (ms+1)*time.Millisecond, "%s deadline bracket [%v, %v]", label, lower, upper) {return false}
	out.anchoredBeforeSample, out.budgetMs = true, int(ms)

	// The prepared path uses precisely the trace budget above. Execute the
	// same admitted choice with the regular catalog budget for physical entry.
	return fp_catalog_probe(t, label, inp, plan, pin, source, &out.workerEntries)
}

@(private = "file")
fp_catalog_probe :: proc(t: ^testing.T, label: string, inp: FP_Input, plan: ^Admitted,
	pin: Native_Connector_Preview, source: string, entries: ^int, check_resume := false) -> bool {
	tmp: [posix.PATH_MAX + 1]u8
	store := fp_store(t, &tmp)
	if store == "" {return false}
	defer testing.expectf(t, os.remove_all(store) == nil, "%s cleanup %s", label, store)
	f := FP_Host{selected = {pin.snapshot, transmute([]u8)source, plan.revision, plan.instance}, expected = pin, sample_ms = 1000}
	host, platform := fp_catalog(&f), fp_host_platform(&f)
	args: FP_Argv
	snapshot := fmt.tprintf("01000000000000000000000000000000/%s/%d", pin.snapshot.id, pin.snapshot.sequence)
	if !testing.expectf(t, fp_args(&args, inp.selector, inp.variant, store, snapshot), "%s catalog argv", label) {return false}
	req, parsed := parse_request("run", args.items[:args.count])
	if !testing.expectf(t, parsed == .Ok, "%s catalog parseKind %v", label, parsed) {return false}
	out, err := new(Report, context.allocator)
	if !testing.expectf(t, err == nil, "%s report allocation", label) {return false}
	defer free(out)
	exit := execute_catalog(req, &host, platform, context.allocator, out)
	entries^ = f.entries
	if !testing.expectf(t, f.begins == 1 && f.releases == 1, "%s catalog selection/release %d/%d", label, f.begins, f.releases) {return false}
	if inp.selector != inp.saved || inp.variant == "other_account" || inp.variant == "changed_confirmation" {
		fresh := 1 if inp.variant == "changed_confirmation" else 0
		return testing.expectf(t, exit == 1 && report_code(out) == "denied" && f.fresh == fresh && f.compare == 0 && f.entries == 0,
			"%s denied exit/code/fresh/compare/entries = %d/%s/%d/%d/%d", label, exit, report_code(out), f.fresh, f.compare, f.entries)
	}
	if !testing.expectf(t, exit == 0 && out.kind == .View_Report && out.view.terminal.cause == .Succeeded &&
		out.view.receipt_count == 2 && !f.invalid_dispatch && f.revalidates == 1 && f.fresh == 2 && f.entries == 1,
		"%s run exit/code/fresh/compare/entries = %d/%s/%d/%d/%d", label, exit, report_code(out), f.fresh, f.compare, f.entries) {return false}
	receipt := out.view.receipts[1]
	result := FP_Mail_Output if inp.saved == FP_DRAFT else FP_Output
	if !testing.expectf(t, f.dispatch.policy == out.view.identity.policy && f.dispatch.ticket == receipt.ticket &&
		receipt.output.size == u32(len(result)) && receipt.output.hash == sha256(transmute([]u8)string(result)),
		"%s committed receipt ticket/policy/output %v", label, receipt.ticket) {return false}
	path := fmt.tprintf("%s/h-0000000000000062", store)
	stat, stat_err := os.stat(path, context.temp_allocator)
	if !testing.expectf(t, stat_err == nil && stat.inode == u128(f.dispatch.inode) && stat.device == f.dispatch.device,
		"%s physical device/inode got %d/%d want %d/%d (%v)", label, f.dispatch.device, f.dispatch.inode, stat.device, stat.inode, stat_err) {return false}
	if !check_resume {return true}

	resume_args: FP_Argv
	if !testing.expectf(t, fp_args(&resume_args, inp.selector, "changed_confirmation", store, ""), "%s foreign resume argv", label) {return false}
	resume, resume_parse := parse_request("resume", resume_args.items[:resume_args.count])
	if !testing.expectf(t, resume_parse == .Ok, "%s foreign resume parse", label) {return false}
	if !testing.expectf(t, execute(resume, platform, context.allocator, out) == 1 && report_code(out) == "denied" &&
		f.fresh == 2 && f.entries == 1, "%s foreign resume code %s", label, report_code(out)) {return false}
	resume_args = {}
	if !testing.expectf(t, fp_args(&resume_args, inp.selector, "exact", store, ""), "%s exact resume argv", label) {return false}
	resume, resume_parse = parse_request("resume", resume_args.items[:resume_args.count])
	if !testing.expectf(t, resume_parse == .Ok, "%s exact resume parse", label) {return false}
	compared := f.compare
	return testing.expectf(t, execute(resume, platform, context.allocator, out) == 0 && out.kind == .View_Report &&
		out.view.terminal.cause == .Succeeded && out.view.receipt_count == 2 && out.view.receipts[1] == receipt &&
		f.fresh == 2 && f.compare > compared && f.entries == 1 && f.dispatch.policy == out.view.identity.policy,
		"%s exact resume receipt/compare/entries %v/%d/%d", label, out.view.receipts[1].ticket, f.compare, f.entries)
}

@(test)
flowproof_catalog_fresh_bind_and_receipt :: proc(t: ^testing.T) {
	coord, decoded := catalog_token_parse(FP_Coord_Token)
	if !testing.expect(t, decoded) {return}
	for name in ([?]string{FP_WR, FP_BATCH, FP_UPDATE, FP_OCR, FP_DRAFT, FP_SEND}) {
		source, allocated := fp_source(name, "exact")
		if !testing.expectf(t, allocated, "%s source", name) {return}
		defer delete(source)
		ad, diagnostic := admit_catalog_source(transmute([]u8)source, {}, false, true, context.allocator)
		defer admitted_release(&ad)
		if !testing.expectf(t, diagnostic == "" && fp_source_identity(&ad, source), "%s admission/identity %s", name, diagnostic) {return}
		_, _, pin, _, _, ready := fp_preview(&ad, coord, 1)
		if !testing.expectf(t, ready && pin.step == "native", "%s pin", name) {return}
		if name == FP_DRAFT || name == FP_SEND {
			crossed := FP_SEND if name == FP_DRAFT else FP_DRAFT
			label := fmt.tprintf("%s catalog with %s", name, crossed)
			entries: int
			if !fp_catalog_probe(t, label, {saved = name, selector = crossed, variant = "exact"}, &ad, pin, source, &entries) {return}
		}
		for variant in ([?]string{"other_account", "changed_confirmation", "exact"}) {
			label := fmt.tprintf("%s catalog %s", name, variant)
			entries: int
			if !fp_catalog_probe(t, label, {saved = name, selector = name, variant = variant},
				&ad, pin, source, &entries, check_resume = variant == "exact") {return}
		}
	}
}
