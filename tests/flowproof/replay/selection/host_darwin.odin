package selection

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"

@(private)
host_common := [?]string{"exact", "changed_confirmation", "foreign_run", "other_step", "not_fresh", "budget_one"}

@(private)
host_variant_valid :: proc(input: Input) -> bool {
	if input.selector != input.saved || !(is_service(input.saved) || input.saved == DRAFT) {return false}
	if input.sequence == 2 {return input.variant == "exact"}
	switch input.variant {
	case "changed_file": return input.saved == BATCH || input.saved == UPDATE || input.saved == DRAFT || input.saved == SEND
	case "long_mail_budget": return input.saved == DRAFT || input.saved == SEND
	case "other_reader_account": return input.saved == UPDATE
	}
	return contains(host_common[:], input.variant)
}

@(private)
Binding_Fixture :: struct {
	mu: sync.Mutex,
	selected: rh.Catalog_Selected,
	approved: rh.Native_Connector_Preview,
	approved_grant, parsed_grant: rh.Native_Grant,
	input_hash: [32]byte,
	op: fp.Native_Op,
	allow_fresh_preparation: bool,
	begins, releases, fresh_binds, accepted_binds, live_binds, workers: int,
	dispatched: rh.Native_Connector_Dispatch, // preview is cleared before retention
	worker_valid, grant_drift: bool,
}

@(private)
catalog_adapter :: proc(f: ^Binding_Fixture) -> rh.Catalog_Host {
	return {
		ctx = f,
		begin = proc(ctx: rawptr, out: ^rh.Catalog_Selected) -> rh.Catalog_Status {
			f := (^Binding_Fixture)(ctx)
			f.begins += 1
			out^ = f.selected
			return .Ok
		},
		revalidate = proc(_: rawptr) -> rh.Catalog_Status {return .Ok},
		release = proc(ctx: rawptr) -> bool {
			f := (^Binding_Fixture)(ctx)
			sync.mutex_lock(&f.mu)
			defer sync.mutex_unlock(&f.mu)
			f.releases += 1
			return true
		},
	}
}

@(private)
fixture_binding :: proc(f: ^Binding_Fixture, preview: rh.Native_Connector_Preview, fresh, parsed_exact, approved_exact: bool) -> ([32]byte, bool) {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	if fresh {f.fresh_binds += 1} else {f.live_binds += 1}
	if !parsed_exact {f.grant_drift = true}
	if preview != f.approved || !parsed_exact || !approved_exact || fresh && f.fresh_binds > 1 && !f.allow_fresh_preparation {
		return {}, false
	}
	if fresh {f.accepted_binds += 1}
	return [32]byte{0 = 7}, true
}

@(private)
service_binding :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View, grant: ^rh.Service_Grant,
                        pinned: rh.Native_Connector_Preview, fresh: bool) -> ([32]byte, bool) {
	f := (^Binding_Fixture)(ctx)
	if op != f.op || !rh.native_service_grant_matches(grant, op, view) {return {}, false}
	// The host supplies the actual private selector projection here.
	digest: string
	#partial switch v in view {
	case fp.Resend_View: digest = v.input_sha256
	case fp.Gmail_Action_View: digest = v.selection.values[.Mail_Hash]
	}
	file_ok := (op != .Resend && op != .Gmail_Action) || input_hash_matches(f, digest)
	return fixture_binding(f, pinned, fresh, grant^ == f.parsed_grant.service, file_ok && grant^ == f.approved_grant.service)
}

@(private)
draft_binding :: proc(ctx: rawptr, view: fp.Gmail_View, _: rh.Native_Gmail_Binding, pinned: rh.Native_Connector_Preview,
                      id, confirm: string, fresh: bool) -> ([32]byte, bool) {
	f := (^Binding_Fixture)(ctx)
	return fixture_binding(f, pinned, fresh,
		view.account == f.parsed_grant.account && id == f.parsed_grant.apply && confirm == f.parsed_grant.confirm,
		view.operation == f.op && view.account == f.approved_grant.account && input_hash_matches(f, view.mail_sha256) &&
		id == f.approved_grant.apply && confirm == f.approved_grant.confirm)
}

@(private)
input_hash_matches :: proc(f: ^Binding_Fixture, text: string) -> bool {
	buf: [32]byte
	bytes, decoded := hex.decode_into_buffer(transmute([]byte)text, buf[:])
	return decoded && len(bytes) == len(buf) && buf == f.input_hash
}

@(private)
observe_worker :: proc(f: ^Binding_Fixture, dispatch: rh.Native_Connector_Dispatch, valid: bool) -> bool {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	f.workers += 1
	f.worker_valid = valid && dispatch.preview == f.approved && f.workers == 1 && f.releases == 1 && f.accepted_binds >= 2
	f.dispatched = {policy = dispatch.policy, device = dispatch.device, inode = dispatch.inode, ticket = dispatch.ticket}
	return f.worker_valid
}

@(private)
native_adapter :: proc(f: ^Binding_Fixture) -> rh.Native_Adapter {
	return {
		version = fp.PUBLIC_NATIVE_VERSION,
		cancel = proc(_: rawptr, _: ^rh.Native_Cancel) {},
		services = {
			ctx = f, bind = service_binding,
			run = proc(ctx: rawptr, d: ^rh.Native_Dispatch, out: []byte, _: mem.Allocator) -> (int, rh.Native_Result) {
				f := (^Binding_Fixture)(ctx)
				valid := d.op == f.op && rh.native_service_dispatch_valid(d) && d.active(d.live_ctx) && d.live(d.live_ctx)
				if !observe_worker(f, d.connector, valid) {return 0, .Refused}
				return copy(out, `{"state":"accepted","id":"synthetic"}`), .Ok
			},
		},
		gmail = {
			ctx = f, approval = draft_binding,
			accepts = proc(_: rawptr, op: fp.Native_Op, view: fp.Gmail_View) -> bool {
				return op == .Gmail_Draft_Create && fp.gmail_view_valid(op, view)
			},
			binding = proc(_: rawptr, _: fp.Native_Op, _: fp.Gmail_View) -> (rh.Native_Gmail_Binding, bool) {
				return {login = {0 = 1}, app_inode = 1, credential_inode = 2, google_inode = 3}, true
			},
			draft = proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Draft, rh.Native_Result) {
				f := (^Binding_Fixture)(ctx)
				p := work.dispatch
				valid := p.preview == f.approved && p.policy != {} && p.inode != 0 &&
					work.active(work.live_ctx) && work.live(work.live_ctx)
				if !observe_worker(f, p, valid) {return {}, .Refused}
				result: rh.Native_Gmail_Draft
				result.length = copy(result.id[:], "synthetic")
				return result, .Ok
			},
		},
	}
}

@(private)
private_store :: proc(buf: ^[posix.PATH_MAX + 1]byte) -> string {
	temp: [posix.PATH_MAX + 1]byte
	path, err := os.lookup_env(temp[:len(temp)-1], "TMPDIR")
	if err != nil || !strings.has_prefix(path, "/") {return ""}
	temp[len(path)] = 0
	real := posix.realpath(cstring(raw_data(temp[:])), raw_data(buf[:]))
	if real == nil {return ""}
	info: posix.stat_t
	if posix.stat(real, &info) != .OK || info.st_uid != posix.getuid() ||
	   info.st_mode & (posix.S_IRWXG | posix.S_IRWXO) != {} {return ""}
	parent := string(real)
	suffix :: "/selection.XXXXXXXX"
	size := len(parent) + len(suffix)
	if size >= len(buf) {return ""}
	copy(buf[len(parent):], suffix)
	buf[size] = 0
	made := posix.mkdtemp(raw_data(buf[:]))
	if made == nil {return ""}
	return string(buf[:size])
}

@(private)
Host_Gaps :: enum {None, Clock, Preparation}

@(private)
host_probe :: proc(c: Trace_Context, d: ^Driver, input: Input, gaps: ^Host_Gaps) -> bool {
	if !host_variant_valid(input) {return failure(c, "inp.variant", "invalid host action %v", input)}
	if gaps != nil {
		switch input.variant {
		case "foreign_run", "other_step", "budget_one":
			args: Host_Argv
			deadline: u64 = 1 if input.variant == "budget_one" else 2
			_, _, ok := host_request(c, d, input, "/private/flowproof/unused", deadline, &args)
			if !ok || !host_matched(c, d.state.observed) {return false}
			// catalog_main issues a fresh valid ticket. Its outcome cannot
			// observe the injected ticket or the private 1 ms boundary.
			gaps^ = .Preparation
			return true
		}
		if !run_host_fixture(c, d, input) || !host_matched(c, d.state.observed) {return false}
		if input.variant == "exact" && input.sequence == 1 || input.variant == "long_mail_budget" {
			gaps^ = .Clock
		}
		return true
	}
	if input.variant == "foreign_run" || input.variant == "other_step" {
		return failure(c, "observed.preparation", "%s requires supplying a ticket to private native_prepare; the public host owns ticket generation", input.variant)
	}
	if input.variant == "budget_one" {
		return failure(c, "observed.remainingMs", "one remaining millisecond requires controlling the private preparation clock")
	}
	if !run_host_fixture(c, d, input) {return false}
	if d.state.observed.preparation == "Prepared" {
		return failure(c, "observed.remainingMs", "public catalog start exposes no preparation clock sample or exact anchored budget")
	}
	return true
}

@(private)
run_host_fixture :: proc(c: Trace_Context, d: ^Driver, input: Input, resume_control := false) -> bool {
	root: [posix.PATH_MAX + 1]byte
	store := private_store(&root)
	if store == "" {return failure(c, "fixture.store", "cannot create a private fixture under TMPDIR")}
	ok := host_in_store(c, d, input, store, resume_control)
	if err := os.remove_all(store); err != nil {return failure(c, "fixture.store", "cleanup failed: %v", err)}
	return ok
}

@(private)
Host_Argv :: struct {
	name, token: [128]byte,
	deadline: [20]byte,
	tail: [48]string,
	items: [64]string,
}

// Request and grant borrow argv, including its fixed buffers, through catalog
// execution. parse_probe retains its normalized projection in the driver.
@(private)
host_request :: proc(c: Trace_Context, d: ^Driver, input: Input, store: string, deadline: u64,
                     args: ^Host_Argv) -> (rh.Request, rh.Native_Grant, bool) {
	coord_token := fmt.bprintf(args.token[:], "%s/saved/%d", AUTHORITY, input.sequence)
	deadline_text := fmt.bprintf(args.deadline[:], "%d", deadline)
	n := copy(args.items[:], []string{"--store", store, "--run-id", "1", "--catalog-snapshot", coord_token, "--deadline-ms", deadline_text})
	count := selector_args(input.saved, input.variant, &args.name, &args.tail)
	n += copy(args.items[n:], args.tail[:count])
	req, grant, ok := parse_probe(c, d, args.items[:n], "run")
	if ok && d.state.observed.parseKind == "Ok" {
		if !req.has_snapshot || req.snapshot != d.pinned.snapshot {
			return {}, {}, failure(c, "fixture.snapshot", "parsed snapshot does not match the selected preview")
		}
		if req.deadline_ms != deadline {
			return {}, {}, failure(c, "fixture.deadline", "parsed deadline %d does not match %d", req.deadline_ms, deadline)
		}
	}
	return req, grant, ok
}

@(private)
host_matched :: proc(c: Trace_Context, observed: Observation) -> bool {
	if observed.parseKind != "Ok" {return failure(c, "observed.parseKind", "expected Ok, got %s", observed.parseKind)}
	if observed.structural != "Matched" {return failure(c, "observed.structural", "expected Matched, got %s", observed.structural)}
	return true
}

@(private)
host_in_store :: proc(c: Trace_Context, d: ^Driver, input: Input, store: string, resume_control: bool) -> bool {
	args: Host_Argv
	variant := input.variant
	deadline: u64 = 600002 if variant == "long_mail_budget" else 5000
	// Parse the request once before constructing the independently approved grant.
	req, parsed_grant, ok := host_request(c, d, input, store, deadline, &args)
	if !ok {return false}
	out := &d.state.observed
	if out.parseKind != "Ok" || out.structural != "Matched" {return true}

	baseline_name: [128]byte
	baseline_tail: [48]string
	baseline_args: [64]string
	b := copy(baseline_args[:], []string{"--store", store, "--run-id", "1"})
	b_count := selector_args(input.saved, "exact", &baseline_name, &baseline_tail)
	b += copy(baseline_args[b:], baseline_tail[:b_count])
	approved_req, approved_parse := rh.parse_request("resume", baseline_args[:b])
	if approved_parse != .Ok {return failure(c, "observed.binding", "invalid synthetic approval fixture: %v", approved_parse)}

	source := d.source[:d.size]
	sum, known := fp.summary(&d.plan)
	if !known {return failure(c, "observed.binding", "cannot read host fixture plan")}

	approved := d.pinned
	approved.snapshot.sequence = 1
	payload := REVIEWED_BYTES if variant != "changed_file" else `{"fixture":"changed"}`
	f := Binding_Fixture{
		selected = {req.snapshot, source, sum.revision, sum.instance},
		approved = approved, approved_grant = typed_grant(approved_req.native), parsed_grant = parsed_grant,
		input_hash = source_hash(transmute([]byte)payload),
		op = d.op, allow_fresh_preparation = variant != "not_fresh",
	}

	// catalog_main uses the real host and live platform. Require its telemetry
	// disabled before entering it, even though effect adapters are synthetic.
	env: [64]byte
	if os.get_env(env[:], "OTEL_SDK_DISABLED") != "true" {
		return failure(c, "fixture.environment", "catalog fixture requires OTEL_SDK_DISABLED=true")
	}
	when #config(RUNHOST_DRIVER, false) {
		return failure(c, "fixture.environment", "selection checks require the ordinary runhost")
	}
	host := catalog_adapter(&f)
	// lifetime: catalog_main releases the catalog and joins the worker before
	// returning, so fixture and plan borrows remain live through all callbacks.
	code := rh.catalog_main(req, &host, native_adapter(&f))
	out.workerEntries = f.workers
	if f.grant_drift {return failure(c, "observed.grant", "production bind received a grant different from the parsed projection")}
	if f.begins != 1 || f.releases != 1 || f.fresh_binds == 0 {
		return failure(c, "observed.binding", "catalog exit %d, begin/release %d/%d, fresh bindings %d",
			code, f.begins, f.releases, f.fresh_binds)
	}
	out.binding = "Accepted" if f.accepted_binds > 0 else "Refused"
	if out.binding == "Refused" {
		if code != 1 || f.workers != 0 || f.fresh_binds != 1 || f.live_binds != 0 {
			return failure(c, "observed.binding", "binding refused with exit %d, fresh/live bindings %d/%d and %d workers",
				code, f.fresh_binds, f.live_binds, f.workers)
		}
		return true
	}
	if f.workers == 0 && f.fresh_binds >= 2 && f.accepted_binds == 1 && code == 1 {
		out.preparation = "Refused"
		return true
	}
	if f.workers != 1 || !f.worker_valid || code != 0 {
		return failure(c, "observed.workerEntries", "exit %d, %d workers, fresh/accepted/live binds %d/%d/%d",
			code, f.workers, f.fresh_binds, f.accepted_binds, f.live_binds)
	}
	out.preparation = "Prepared"
	if !check_receipt(c, store, f.dispatched) {return false}
	if resume_control {
		fresh, live := f.fresh_binds, f.live_binds
		resume_code := rh.process_main("resume", baseline_args[:b], public_native = native_adapter(&f))
		if resume_code != 0 || f.workers != 1 || f.fresh_binds != fresh || f.live_binds <= live || f.grant_drift {
			return failure(c, "receipt.resume", "exit %d, workers %d, fresh/live binds %d/%d", resume_code, f.workers, f.fresh_binds, f.live_binds)
		}
		return check_receipt(c, store, f.dispatched)
	}
	return true
}

@(private)
check_receipt :: proc(c: Trace_Context, store: string, dispatched: rh.Native_Connector_Dispatch) -> bool {
	out: rh.Report
	status := rh.status_snapshot({"--store", store, "--run-id", "1"}, &out)
	if status != 0 || out.kind != .View_Report || out.view.receipt_count != 2 || !out.view.has_terminal ||
	   out.view.terminal.cause != .Succeeded {
		return failure(c, "receipt", "status exit %d, report kind %v, code %s", status, out.kind, rh.report_code(&out))
	}
	if dispatched.ticket != out.view.receipts[1].ticket || dispatched.ticket.step != 1 ||
	   dispatched.ticket.run_id != out.view.identity.run_id || dispatched.policy != out.view.identity.policy {
		return failure(c, "receipt.ticket", "dispatch %v does not match receipt %v or policy %v",
			dispatched.ticket, out.view.receipts[1].ticket, out.view.identity.policy)
	}
	path: [posix.PATH_MAX + 1]byte
	suffix :: "/h-0000000000000001"
	if len(store) > len(path) - len(suffix) - 1 {return failure(c, "receipt.inode", "fixture receipt path too long")}
	size := copy(path[:], store)
	size += copy(path[size:], suffix)
	name := string(path[:size])
	info: posix.stat_t
	if posix.stat(cstring(raw_data(path[:])), &info) != .OK ||
	   dispatched.inode != u64(info.st_ino) || dispatched.device != u64(info.st_dev) {
		return failure(c, "receipt.inode", "dispatch inode/device %d/%d does not identify %s", dispatched.inode, dispatched.device, name)
	}
	return true
}
