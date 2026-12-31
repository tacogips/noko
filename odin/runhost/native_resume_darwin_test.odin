#+build darwin
#+test
package runhost

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fp "../flowplan"
import fr "../flowrun"
import rs "../runstate"

@(private = "file")
RESUME_ISSUED :: 1000

@(private = "file")
Resume_Cut :: enum {None, Literal, Reserved, Dispatched, Staged, Committed}

@(private = "file")
Resume_Fixture :: struct {
	selected: Catalog_Selected,
	pin: Native_Connector_Preview,
	family, store, journal, held, receipt, host_dir: string,
	run_ms: u64,
	approval_now: int,
	clock_lost, cancelled, consumed, drift, revoke_at_prepare, stale_update: bool,
	fresh, compare, workers, reads, claims, mutations, writes, releases: int,
	cut: Resume_Cut,
	receipts, reserves, dispatches: int,
	moved: bool,
	move_error: os.Error,
	result: Native_Result,
	worker_key: fr.Ticket,
}

@(private = "file")
resume_approval :: proc(f: ^Resume_Fixture, pin: Native_Connector_Preview, id, confirmation: string, fresh: bool) -> ([32]u8, bool) {
	if fresh {f.fresh += 1} else {f.compare += 1}
	if pin != f.pin || id != FP_ID || confirmation != FP_CONFIRM {return {}, false}
	if fresh && (f.consumed || f.approval_now < RESUME_ISSUED || f.approval_now >= RESUME_ISSUED + 300 ||
	   f.revoke_at_prepare && f.fresh == 2) {return {}, false}
	return [32]u8{0 = 2 if fresh && f.drift else 1}, true
}

@(private = "file")
resume_worker :: proc(f: ^Resume_Fixture, ticket: fr.Ticket, active: bool) -> Native_Result {
	f.workers += 1
	f.worker_key = ticket
	if !active || f.consumed || f.releases != 1 {return .Refused}
	if f.family == FP_UPDATE {f.reads += 1}
	if f.stale_update {return .Refused}
	f.claims += 1
	f.consumed = true
	f.mutations += 1
	return f.result
}

@(private = "file")
resume_platform :: proc(f: ^Resume_Fixture) -> Platform {
	// lifetime: these callbacks borrow the fixture through execute's join. Bind
	// counters are touched by the coordinator before launch and after joining,
	// and by the only worker during execution. The clock reads only run_ms and
	// clock_lost, which the test changes between invocations.
	return {
		ctx = f,
		write = proc(ctx: rawptr, _: fr.Stream, _: string) -> bool {
			(^Resume_Fixture)(ctx).writes += 1
			return true
		},
		now_ms = proc(ctx: rawptr) -> (u64, bool) {
			fx := (^Resume_Fixture)(ctx)
			return fx.run_ms, !fx.clock_lost
		},
		boot_uuid = proc(_: rawptr) -> ([16]u8, bool) {return [16]u8{0 = 1}, true},
		arm = proc(_: rawptr) -> bool {return true},
		disarm = proc(_: rawptr) {},
		signalled = proc(ctx: rawptr) -> bool {return (^Resume_Fixture)(ctx).cancelled},
		barrier = proc(ctx: rawptr, point: Barrier_Point) {
			fx := (^Resume_Fixture)(ctx)
			#partial switch point {
			case .After_Receipt_Commit: fx.receipts += 1
			case .After_Reserve: fx.reserves += 1
			case .After_Dispatch: fx.dispatches += 1
			}
			stop := (fx.cut == .Literal && point == .After_Receipt_Commit && fx.receipts == 1) ||
			        (fx.cut == .Reserved && point == .After_Reserve && fx.reserves == 2) ||
			        (fx.cut == .Dispatched && point == .After_Dispatch && fx.dispatches == 2) ||
			        (fx.cut == .Staged && point == .After_Result_Sync) ||
			        (fx.cut == .Committed && point == .After_Receipt_Commit && fx.receipts == 2)
			if stop {
				// Withdraw the selected image after this real barrier so the
				// subsequent inspect or append fails. Restore the same inode
				// after execute releases the owner. No record is synthesized.
				fx.move_error = os.rename(fx.journal, fx.held)
				fx.moved = fx.move_error == nil
			}
		},
		public_native = {
			version = fp.PUBLIC_NATIVE_VERSION,
			cancel = proc(_: rawptr, _: ^Native_Cancel) {},
			services = {
				ctx = f,
				bind = proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View, right: ^Service_Grant,
				            pin: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
					if !native_service_grant_matches(right, op, view) {return {}, false}
					id, confirmation: string
					#partial switch grant in right^ {
					case Native_Wrike_Grant: id, confirmation = grant.apply, grant.confirm
					case Resend_Grant: id, confirmation = grant.apply, grant.confirm
					case: return {}, false
					}
					return resume_approval((^Resume_Fixture)(ctx), pin, id, confirmation, fresh)
				},
				run = proc(ctx: rawptr, d: ^Native_Dispatch, dst: []u8, _: mem.Allocator) -> (int, Native_Result) {
					fx := (^Resume_Fixture)(ctx)
					valid := native_service_dispatch_valid(d) && d.connector.preview == fx.pin &&
					         d.active(d.live_ctx) && d.live(d.live_ctx)
					result := resume_worker(fx, d.connector.ticket, valid)
					if result != .Ok {return 0, result}
					return copy(dst, FP_Output), .Ok
				},
			},
			gmail = {
				ctx = f,
				accepts = proc(_: rawptr, op: fp.Native_Op, _: fp.Gmail_View) -> bool {return op == .Gmail_Draft_Create},
				binding = proc(_: rawptr, _: fp.Native_Op, _: fp.Gmail_View) -> (Native_Gmail_Binding, bool) {
					return {login = {0 = 1}, app_inode = 2, credential_inode = 3, google_inode = 4}, true
				},
				approval = proc(ctx: rawptr, _: fp.Gmail_View, _: Native_Gmail_Binding,
				                pin: Native_Connector_Preview, id, confirmation: string, fresh: bool) -> ([32]u8, bool) {
					return resume_approval((^Resume_Fixture)(ctx), pin, id, confirmation, fresh)
				},
				draft = proc(ctx: rawptr, d: ^Native_Gmail_Work) -> (reply: Native_Gmail_Draft, result: Native_Result) {
					fx := (^Resume_Fixture)(ctx)
					valid := d.approval == [32]u8{0 = 1} && d.dispatch.preview == fx.pin &&
					         d.active(d.live_ctx) && d.live(d.live_ctx)
					result = resume_worker(fx, d.dispatch.ticket, valid)
					if result == .Ok {reply.length = copy(reply.id[:], "synthetic")}
					return
				},
			},
		},
	}
}

@(private = "file")
resume_seed :: proc(t: ^testing.T, f: ^Resume_Fixture, store, family: string, cut: Resume_Cut, out: ^Report, successor := false, budget: u32 = 3) -> bool {
	f^ = {
		family = family, store = store, run_ms = 1000, approval_now = RESUME_ISSUED, cut = cut, result = .Ok,
		journal = fmt.tprintf("%s/0000000000000062/journal", store),
		held = fmt.tprintf("%s/saved-journal", store),
		host_dir = fmt.tprintf("%s/h-0000000000000062", store),
		receipt = fmt.tprintf("%s/h-0000000000000062/receipt", store),
	}
	source, allocated := fp_source(family, "exact")
	if !testing.expect(t, allocated) {return false}
	defer delete(source)
	plan_text := source
	if successor {
		// List the successor before the writer so the writer's typed index
		// differs from the two-step publication plan.
		extended, ok := strings.replace_all(source,
			`}],"steps":[{"id":"start","nodeId":"seed"},{"id":"native","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"native"}}]}`,
			`},{"id":"tail","kind":"literal","text":"done"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"after","nodeId":"tail"},{"id":"native","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"native"}},{"fromStepId":"native","target":{"kind":"local","toStepId":"after"}}]}`,
			context.temp_allocator)
		if !testing.expect(t, ok && extended != source) {return false}
		plan_text = extended
	}
	admitted, diagnostic := admit_catalog_source(transmute([]u8)plan_text, {}, false, true, context.allocator)
	defer admitted_release(&admitted)
	if !testing.expectf(t, diagnostic == "", "%s source: %s", family, diagnostic) {return false}
	coord, decoded := catalog_token_parse(FP_Coord_Token)
	if !testing.expect(t, decoded) {return false}
	_, _, pin, _, _, ready := fp_preview(&admitted, coord, 2 if successor else 1)
	if !testing.expect(t, ready && pin.step == "native") {return false}
	f.pin = pin
	f.selected = {coord, transmute([]u8)plan_text, admitted.revision, admitted.instance}
	host := Catalog_Host{
		ctx = f,
		begin = proc(ctx: rawptr, selected: ^Catalog_Selected) -> Catalog_Status {
			selected^ = (^Resume_Fixture)(ctx).selected
			return .Ok
		},
		revalidate = proc(_: rawptr) -> Catalog_Status {return .Ok},
		release = proc(ctx: rawptr) -> bool {(^Resume_Fixture)(ctx).releases += 1; return true},
	}
	args: FP_Argv
	if !testing.expect(t, fp_args(&args, family, "exact", store, FP_Coord_Token, "10000")) {return false}
	req, parsed := parse_request("run", args.items[:args.count])
	if !testing.expect(t, parsed == .Ok) {return false}
	req.max_steps = budget
	exit := execute_catalog(req, &host, resume_platform(f), context.allocator, out)
	f.selected = {}
	f.cut = .None
	if !testing.expectf(t, f.moved && f.move_error == nil && exit == 1 && f.releases == 1,
		"%s cut %v, exit %d, code %s, move %v", family, cut, exit, report_code(out), f.move_error) {return false}
	if !testing.expect_value(t, os.rename(f.held, f.journal), os.Error(nil)) {return false}
	return true
}

@(private = "file")
resume_reopen :: proc(t: ^testing.T, f: ^Resume_Fixture, out: ^Report, verb := "resume", variant := "exact") -> int {
	args: FP_Argv
	if verb != "resume" || variant == "missing" {
		copy(args.items[:], []string{"--store", f.store, "--run-id", "98"})
		args.count = 4
	} else if !testing.expect(t, fp_args(&args, f.family, variant, f.store, "")) {return -1}
	req, parsed := parse_request(verb, args.items[:args.count])
	if !testing.expectf(t, parsed == .Ok, "%s %s parse: %v", verb, variant, parsed) {return -1}
	return execute(req, resume_platform(f), context.allocator, out)
}

@(private = "file")
Resume_Bytes :: struct {journal, receipt, output: string, blobs: int}

@(private = "file")
resume_bytes :: proc(t: ^testing.T, f: ^Resume_Fixture) -> (snapshot: Resume_Bytes, ok: bool) {
	journal, journal_err := os.read_entire_file(f.journal, context.temp_allocator)
	receipt, receipt_err := os.read_entire_file(f.receipt, context.temp_allocator)
	if !testing.expect(t, journal_err == nil && receipt_err == nil && len(journal) > 0 && len(receipt) > 0) {return}
	dir, opened := os.open(f.host_dir)
	if !testing.expect(t, opened == nil && dir != nil) {return}
	files, listed := os.read_directory(dir, -1, context.temp_allocator)
	closed := os.close(dir)
	if !testing.expect(t, listed == nil && closed == nil) {return}
	snapshot.journal, snapshot.receipt = string(journal), string(receipt)
	for file in files {
		if !strings.has_prefix(file.name, "r-") {continue}
		snapshot.blobs += 1
		output, err := os.read_entire_file(fmt.tprintf("%s/%s", f.host_dir, file.name), context.temp_allocator)
		if !testing.expect(t, err == nil) {return}
		snapshot.output = string(output)
	}
	return snapshot, true
}

@(test)
native_resume_checks_first_launch_without_changing_the_head :: proc(t: ^testing.T) {
	for family in ([?]string{FP_WR, FP_BATCH, FP_UPDATE, FP_DRAFT}) {
		for cut in ([?]Resume_Cut{.Literal, .Reserved}) {
			buf: [posix.PATH_MAX + 1]u8
			store := fp_store(t, &buf)
			if store == "" {return}
			defer testing.expect_value(t, os.remove_all(store), os.Error(nil))
			f: Resume_Fixture
			out: Report
			successor := family == FP_WR && cut == .Reserved
			if !resume_seed(t, &f, store, family, cut, &out, successor = successor) {return}
			if !testing.expect(t, resume_reopen(t, &f, &out, "status") == 0 && out.kind == .View_Report &&
			   !out.view.has_terminal && out.view.receipt_count == 1 && f.fresh == 1 && f.workers == 0) {return}
			head := out.view
			key := head.active[0].key
			if !testing.expect(t, head.active_count == (1 if cut == .Reserved else 0) &&
			   (cut != .Reserved || head.active[0].phase == .Reserved)) {return}
			before, read := resume_bytes(t, &f)
			if !testing.expect(t, read && before.blobs == 0) {return}
			writes := f.writes
			for denial in ([?]string{"early", "expired", "used", "binding", "changed_confirmation", "missing"}) {
				f.approval_now = RESUME_ISSUED + (-1 if denial == "early" else 300 if denial == "expired" else 0)
				f.consumed, f.drift = denial == "used", denial == "binding"
				fresh, compare := f.fresh, f.compare
				variant := denial if denial == "changed_confirmation" || denial == "missing" else "exact"
				exit := resume_reopen(t, &f, &out, variant = variant)
				if !testing.expectf(t, exit == 1 && report_code(&out) == "denied" && !out.cleanup_failed,
				   "%s %v %s exit %d code %s", family, cut, denial, exit, report_code(&out)) {return}
				testing.expect(t, f.fresh == fresh + (1 if variant == "exact" else 0) &&
					f.compare == compare + (0 if variant == "missing" else 1))
				testing.expect(t, f.workers == 0 && f.reads == 0 && f.claims == 0 && f.mutations == 0 && f.writes == writes)
				after, measured := resume_bytes(t, &f)
				if !testing.expect(t, measured && after == before) {return}
				if !testing.expect(t, resume_reopen(t, &f, &out, "status") == 0 && out.kind == .View_Report &&
				   out.view == head) {return}
			}

			f.approval_now = RESUME_ISSUED + (299 if cut == .Reserved else 0)
			fresh := f.fresh
			if !testing.expectf(t, resume_reopen(t, &f, &out) == 0 && out.kind == .View_Report &&
			   out.view.terminal.cause == .Succeeded && out.view.receipt_count == (3 if successor else 2),
			   "%s %v valid reopen: %s", family, cut, report_code(&out)) {return}
			closed := out.view.receipts[1]
			testing.expect(t, f.fresh == fresh + 2 && f.workers == 1 && f.claims == 1 && f.mutations == 1 &&
				f.reads == (1 if family == FP_UPDATE else 0) && closed.ticket == f.worker_key &&
				closed.disposition == .Success && closed.output.size != 0)
			if successor {
				testing.expect(t, out.view.receipts[2].disposition == .Success &&
					out.view.receipts[2].output == out.view.terminal.sink)
			} else {
				testing.expect(t, closed.output == out.view.terminal.sink)
			}
			if cut == .Reserved {testing.expect(t, closed.ticket == key.ticket && closed.attempt > key.attempt)}
			if !testing.expect(t, out.view.revision > head.revision && out.view.digest != head.digest) {return}
			after, measured := resume_bytes(t, &f)
			testing.expect(t, measured && after.blobs == 1 && after.output != "")
		}
	}
}

@(test)
native_resume_preserves_dispatched_and_committed_identity :: proc(t: ^testing.T) {
	for cut in ([?]Resume_Cut{.Dispatched, .Staged, .Committed}) {
		buf: [posix.PATH_MAX + 1]u8
		store := fp_store(t, &buf)
		if store == "" {return}
		defer testing.expect_value(t, os.remove_all(store), os.Error(nil))
		f: Resume_Fixture
		out: Report
		if !resume_seed(t, &f, store, FP_BATCH, cut, &out, successor = cut == .Committed) {return}
		if !testing.expect(t, resume_reopen(t, &f, &out, "status") == 0 && out.kind == .View_Report &&
		   !out.view.has_terminal) {return}
		head := out.view
		key := head.active[0].key
		if cut == .Committed {
			if !testing.expect(t, head.active_count == 0 && head.receipt_count == 2 &&
			   head.receipts[1].ticket == f.worker_key && head.receipts[1].disposition == .Success) {return}
		} else if !testing.expect(t, head.active_count == 1 && head.active[0].phase == .Dispatched &&
		          head.receipt_count == 1) {return}
		before, read := resume_bytes(t, &f)
		if !testing.expect(t, read && before.blobs == (0 if cut == .Dispatched else 1) &&
		   (cut == .Dispatched || before.output == FP_Output)) {return}
		f.approval_now = RESUME_ISSUED + 300
		fresh, workers, claims := f.fresh, f.workers, f.claims
		exit := resume_reopen(t, &f, &out)
		if !testing.expectf(t, out.kind == .View_Report && out.view.has_terminal &&
		   f.fresh == fresh && f.workers == workers && f.claims == claims,
		   "%v recovery: exit %d %s", cut, exit, report_code(&out)) {return}
		if cut == .Committed {
			testing.expect(t, exit == 0 && out.view.terminal.cause == .Succeeded &&
				out.view.receipt_count == 3 && out.view.receipts[1] == head.receipts[1] &&
				out.view.receipts[2].disposition == .Success)
		} else {
			if !testing.expect(t, exit == 1 && out.view.terminal.cause == .Ambiguous &&
			   out.view.terminal.uncertain_count == 1 &&
			   out.view.terminal.uncertain[0] == key && out.view.terminal.sink == {} &&
			   out.view.receipt_count == 2) {return}
			recovered := out.view.receipts[1]
			testing.expect(t, recovered.ticket == key.ticket && recovered.attempt == key.attempt &&
				recovered.disposition == .Uncertain && recovered.output == {} &&
				recovered.revision > head.active[0].dispatch_revision)
		}
		terminal := out.view
		after, measured := resume_bytes(t, &f)
		testing.expect(t, measured && after.blobs == before.blobs && after.output == before.output)
		testing.expect(t, resume_reopen(t, &f, &out, variant = "changed_confirmation") == 1 && report_code(&out) == "denied")
		testing.expect(t, resume_reopen(t, &f, &out) == exit && out.kind == .View_Report && out.view == terminal)
		replayed, replay_read := resume_bytes(t, &f)
		testing.expect(t, replay_read && replayed == after && f.fresh == fresh && f.workers == workers && f.claims == claims)
	}
}

@(test)
native_resume_keeps_prepare_revalidation_and_live_update_refusal :: proc(t: ^testing.T) {
	Late :: enum {Revoke, Stale, Failed}
	for late in Late {
		buf: [posix.PATH_MAX + 1]u8
		store := fp_store(t, &buf)
		if store == "" {return}
		defer testing.expect_value(t, os.remove_all(store), os.Error(nil))
		f: Resume_Fixture
		out: Report
		if !resume_seed(t, &f, store, FP_UPDATE, .Literal, &out) {return}
		f.fresh = 0
		f.revoke_at_prepare, f.stale_update = late == .Revoke, late == .Stale
		if late == .Failed {f.result = .Failed}
		cause := rs.Cause.Failed if late == .Failed else .Internal
		exit := resume_reopen(t, &f, &out)
		if !testing.expectf(t, exit == 1 && out.kind == .View_Report && out.view.has_terminal &&
		   out.view.terminal.cause == cause && out.view.receipt_count == 2,
		   "%v exit %d code %s", late, exit, report_code(&out)) {return}
		closed := out.view.receipts[1]
		worker_count := 0 if late == .Revoke else 1
		claim_count := 1 if late == .Failed else 0
		testing.expect(t, f.fresh == 2 && f.reads == worker_count && f.workers == worker_count &&
			f.claims == claim_count && f.mutations == claim_count &&
			closed.disposition == .Failure && closed.failure == cause && out.view.terminal.sink == {})
		if worker_count == 1 {testing.expect(t, closed.ticket == f.worker_key)}
		terminal := out.view
		before, read := resume_bytes(t, &f)
		if late == .Failed {
			testing.expect(t, read && before.blobs == 1 && before.output == `{"reason":"service_workflow_failed"}` &&
				closed.output == ref_of(transmute([]u8)before.output) && out.view.failure_count == 1)
		} else {
			testing.expect(t, read && before.blobs == 0 && closed.output == {})
		}
		f.approval_now = RESUME_ISSUED + 300
		testing.expect(t, resume_reopen(t, &f, &out) == 1 && out.kind == .View_Report &&
			out.view == terminal && f.fresh == 2 && f.claims == claim_count && f.workers == worker_count)
		after, measured := resume_bytes(t, &f)
		testing.expect(t, measured && after == before)
	}
}

@(test)
native_resume_leaves_stop_and_step_limit_in_charge :: proc(t: ^testing.T) {
	Stop :: enum {Stop_Only, Cancel, Deadline, Clock_Lost, Step_Limit}
	for stop in Stop {
		buf: [posix.PATH_MAX + 1]u8
		store := fp_store(t, &buf)
		if store == "" {return}
		defer testing.expect_value(t, os.remove_all(store), os.Error(nil))
		f: Resume_Fixture
		out: Report
		cut := Resume_Cut.Literal if stop == .Step_Limit else .Reserved
		if !resume_seed(t, &f, store, FP_WR, cut, &out, budget = 1 if stop == .Step_Limit else 3) {return}
		if !testing.expect(t, resume_reopen(t, &f, &out, "status") == 0 && out.kind == .View_Report) {return}
		head := out.view
		key := head.active[0].key
		f.approval_now = RESUME_ISSUED + 300
		fresh := f.fresh
		f.cancelled = stop == .Stop_Only
		f.clock_lost = stop == .Clock_Lost
		if stop == .Deadline {f.run_ms += 10000}
		verb := "cancel" if stop == .Cancel else "resume"
		variant := "missing" if stop == .Stop_Only else "exact"
		exit := resume_reopen(t, &f, &out, verb, variant)
		cause := rs.Cause.Cancelled
		want := 130
		switch stop {
		case .Stop_Only:
		case .Cancel: want = 0
		case .Deadline, .Clock_Lost: cause, want = .Timeout, 124
		case .Step_Limit: cause, want = .Step_Limit, 1
		}
		if !testing.expectf(t, exit == want && out.kind == .View_Report && out.view.has_terminal &&
		   out.view.terminal.cause == cause && out.view.active_count == 0 && out.view.terminal.sink == {} &&
		   f.fresh == fresh && f.workers == 0 && f.reads == 0 && f.claims == 0 && f.mutations == 0,
		   "%v exit %d code %s cause %v", stop, exit, report_code(&out), out.view.terminal.cause) {return}
		if cut == .Reserved {
			r := out.view.receipts[1]
			testing.expect(t, out.view.receipt_count == 2 && r.ticket == key.ticket &&
				r.attempt == key.attempt && r.disposition == .Unlaunched)
		} else {
			testing.expect(t, out.view.used == head.used && out.view.receipt_count == 1 && out.view.receipts[0] == head.receipts[0])
		}
	}
}
