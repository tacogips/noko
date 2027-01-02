#+build darwin
package runhost

import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import sg "../stepgrant"
import "base:runtime"
import "core:mem"
import "core:sys/posix"

// Caller-owned storage. The consumer borrows bytes[:n] only while delivering
// the reply and wipes the entire value before leaving its synchronous scope.
@(private)
Named_Confirmed :: struct {
	kind: Named_Value,
	n: int,
	bytes: [fr.MAX_TEXT_BYTES]u8,
}

// Only the initiating path calls this after execute_catalog has returned a
// capture from the same request and report. Request strings and inputs remain
// live through confirmation. No descriptor or allocation escapes the call.
@(private)
named_confirm :: proc(req: Request, report: ^Report, capture: ^Named_Commit, a: mem.Allocator, out: ^Named_Confirmed) -> bool {
	return named_confirm_read(req, report, capture, a, out, {}, {})
}

// The read owns the descriptors. The source slice borrows the read's scratch
// allocation and the host name borrows its fixed buffer through both replays.
@(private = "file")
Named_Read :: struct {
	check: Session_Read_Check,
	source_fd, snapshot_fd, run_fd, journal_fd: i32,
	source: []u8,
	snapshot: [CATALOG_SNAPSHOT_MAX]u8,
	snapshot_n: int,
	definition: [32]u8,
	journal: Result_Identity,
	run_name: string,
}

@(private = "file")
named_close :: proc(r: ^Named_Read, probe: st.Release_Probe) -> bool {
	ok := true
	for fd in ([?]^i32{&r.journal_fd, &r.run_fd, &r.source_fd, &r.snapshot_fd,
		&r.check.pin_fd, &r.check.receipt, &r.check.binding, &r.check.host, &r.check.root}) {
		if !release_slot(probe, fd) {ok = false}
	}
	return ok
}

// Restricted request shape shared by the eventual named JSON entry. The
// execution boundary has already checked the grant and selected the catalog.
@(private)
named_confirmation_request :: proc(req: Request) -> bool {
	return req.op == .Run && req.has_snapshot &&
		req.native == {} && req.media_grant == "" && !req.profile_mode &&
		!req.commands && !req.containers && !req.state && !req.git.on && !req.plugins &&
		!req.workflows && !req.durable_window && !req.pause_uncertain &&
		req.progress == {} && req.watch == {} && req.prompt == {} &&
		!req.summary &&
		(!req.has_grant || (req.grant.route == .Claude_Code && !req.grant.effort_medium &&
		 !req.grant.child_per_dispatch && req.grant.standalone == {})) && validate_request(req)
}

@(private = "file")
named_capture_matches :: proc(req: Request, report: ^Report, capture: ^Named_Commit) -> bool {
	if capture == nil || !capture.valid || report == nil || report.kind != .View_Report ||
	   report.cleanup_failed || report.has_unknown || !report.view.has_terminal ||
	   !report.view.has_plan || !report.view.has_snapshot || report.view.has_pending || report.view.v2 ||
	   report.op != req.op || report.verb != req.verb {return false}
	r := &capture.expected
	v := &report.view
	if r.run_id != req.run_id || r.terminal.identity.run_id != req.run_id || r.terminal.identity != v.identity ||
	   r.revision != r.terminal.revision || r.revision != v.revision || r.chain != v.digest ||
	   r.terminal != v.terminal || v.used != r.terminal.used ||
	   v.highest_attempt != r.terminal.highest_attempt {return false}
	#partial switch r.terminal.cause {
	case .Succeeded, .Failed, .Step_Limit, .Cancelled, .Timeout:
		return true
	}
	return false
}

@(private = "file")
named_binding_matches :: proc(req: ^Request, binding: []u8, info: Binding_Info, ad: ^Admitted) -> bool {
	h := info.header
	if ad.natives != 0 || h.limit != launch_issue_limit(req.max_steps, ad.max_issues, false, false) ||
	   h.deadline_ms != req.deadline_ms || h.stall_ms != 0 || h.monitored || h.watch != .Off ||
	   h.commands || h.dynamic_items {return false}
	base := policy_digest(info.fingerprint, info.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, info.rule)
	policy, ok := catalog_policy_digest(info.kind, req.snapshot, ad.revision, ad.instance, base)
	if !ok || policy != h.identity.policy {return false}
	if req.allow_model == "" {
		if info.kind != .Ordinary || string(binding[:8]) != BINDING_MAGIC_CATALOG {return false}
		scratch: Grant_Scratch
		grant := request_grant(req, request_given(req, false), "", nil, &scratch)
		seal, sealed := sg.seal(&grant)
		return sealed && seal == info.fingerprint
	}
	if info.kind != .Model || string(binding[:8]) != BINDING_MAGIC_CATALOG_MODEL {return false}
	manifest, valid := manifest_for(req.grant, req.allow_model)
	if !valid {return false}
	defer mem.zero_explicit(&manifest, size_of(Manifest))
	wire: [MANIFEST_MAX]u8
	defer mem.zero_slice(wire[:])
	n := manifest_encode(manifest, wire[:])
	return n > 0 && manifest_commitment(wire[:n]) == info.fingerprint
}

// Bind the journal across both replays, including a same-byte name swap.
// The replay itself checks framing, content and its own selected descriptor.
@(private = "file")
named_open_journal :: proc(r: ^Named_Read) -> bool {
	dir, reason := open_named_dir(r.check.root, r.run_name)
	if reason != .None {return false}
	r.run_fd = dir
	dev, _, links, size, uid, mode, ok, found := named_meta(dir, "journal")
	if !found || !ok || size > st.MAX_IMAGE_BYTES || !file_meta_ok(mode, links, uid, dev, r.check.device) {return false}
	fd := i32(sys_openat(posix.FD(dir), "journal", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false}
	r.journal_fd = fd
	id, identified := result_identity(fd)
	if !identified || id.size > st.MAX_IMAGE_BYTES || !file_binding_size_ok(dir, "journal", fd, r.check.device, id.size) {return false}
	r.journal = id
	return true
}

@(private = "file")
named_read_final :: proc "contextless" (ctx: rawptr) -> bool {
	context = runtime.default_context()
	r := (^Named_Read)(ctx)
	c := &r.check
	id, identified := result_identity(r.journal_fd)
	snapshot := r.snapshot
	defer mem.zero_slice(snapshot[:])
	want := r.snapshot[:r.snapshot_n]
	return identified && id == r.journal &&
		host_dir_ok(c.root, r.run_fd, r.run_name, c.device) &&
		file_binding_size_ok(r.run_fd, "journal", r.journal_fd, c.device, id.size) &&
		private_file_unchanged(c.host, SNAPSHOT_FILE_NAME, r.snapshot_fd, c.device, snapshot[:r.snapshot_n], sha256(want)) &&
		snapshot == r.snapshot &&
		private_file_unchanged(c.host, "source", r.source_fd, c.device, r.source, r.definition) &&
		session_read_final(c, checked_close = true)
}

// terminal_result supplies the replayed bytes. Literal provenance or the
// exact incoming-pass shape determines permission, never the bytes to copy.
@(private = "file")
named_replayed_value :: proc(head: ^rs.Workspace, ad: ^Admitted, receipt: Receipt_Data) -> (Named_Value, string) {
	terminal, text, ok := rs.terminal_result(head)
	if !ok || terminal != receipt.terminal {return .Invalid, ""}
	if terminal.cause != .Succeeded {
		if terminal.sink == {} && head.input == {} && text == "" {return .Absent, ""}
		return .Invalid, ""
	}

	key := terminal.decisive
	ticket := key.ticket
	if key.identity != terminal.identity || ticket.run_id != receipt.run_id || ticket.wave != 0 ||
	   ticket.item != 0 || key.attempt == 0 || len(text) == 0 || len(text) > fr.MAX_TEXT_BYTES ||
	   ref_of(transmute([]u8)text) != terminal.sink || head.input != terminal.sink {return .Invalid, ""}
	closure, found := rs.receipt(head, ticket)
	if !found || closure.disposition != .Success || closure.attempt != key.attempt ||
	   closure.revision != terminal.revision || closure.output != terminal.sink {return .Invalid, ""}
	kind, approved := named_sink(&ad.handle, fpl.Step_Index(ticket.step))
	if !approved {return .Invalid, ""}
	plan := admitted_plan(ad)
	switch kind {
	case .Text:
		if fr.plan_node_kind(plan, ticket.step) == .Literal && text == fr.plan_literal(plan, ticket.step) {
			return kind, text
		}
	case .Object:
		// named_sink verified the sole unconditional Local edge. Replay's Pass
		// takes incoming unchanged; the entry closure must account for that ref.
		sum, readable := fpl.summary(&ad.handle)
		if !readable || ticket.serial != 2 || terminal.used != 2 ||
		   fr.plan_node_kind(plan, ticket.step) != .Pass {return .Invalid, ""}
		entry, closed := rs.receipt(head, {run_id = receipt.run_id, serial = 1, step = u32(sum.entry)})
		if closed && entry.disposition == .Success && entry.attempt > 0 && entry.attempt < key.attempt &&
		   entry.revision < closure.revision && entry.output == terminal.sink &&
		   fr.plan_node_kind(plan, u32(sum.entry)) == .Literal && text == fr.plan_literal(plan, u32(sum.entry)) {
			return kind, text
		}
	case .Invalid, .Absent:
	}
	return .Invalid, ""
}

// The test seams can deny resources or replace a name between the replays.
// Production passes empty seams.
@(private)
named_confirm_read :: proc(req: Request, report: ^Report, capture: ^Named_Commit, a: mem.Allocator,
	out: ^Named_Confirmed, hooks: Result_Hooks, probe: st.Release_Probe) -> bool {
	if out == nil {return false}
	mem.zero_explicit(out, size_of(Named_Confirmed))
	if !named_confirmation_request(req) || !named_capture_matches(req, report, capture) {return false}
	expected := &capture.expected
	magic := BINDING_MAGIC_CATALOG if req.allow_model == "" else BINDING_MAGIC_CATALOG_MODEL
	if string(expected.binding[:8]) != magic {return false}

	id := id_hex(req.run_id)
	host_name: [18]u8
	copy(host_name[:2], "h-")
	copy(host_name[2:], id[:])
	read := Named_Read{
		check = {root = -1, host = -1, binding = -1, receipt = -1, pin_fd = -1,
			root_path = req.root, host_name = string(host_name[:]),
			binding_size = BINDING_BYTES, receipt_size = RECEIPT_BYTES},
		source_fd = -1, snapshot_fd = -1, run_fd = -1, journal_fd = -1,
		run_name = string(id[:]),
	}
	defer {
		_ = named_close(&read, probe)
		mem.zero_explicit(&read, size_of(Named_Read))
	}
	c := &read.check
	root, device, _, walked := walk_root_releasing(req.root, probe)
	if walked != .None {return false}
	c.root, c.device = root, device
	host, hr := open_named_dir(root, c.host_name)
	if hr != .None {return false}
	c.host = host
	bfd, br := session_open_file(host, "binding", device, c.binding_bytes[:])
	if br != .None {return false}
	c.binding = bfd
	if c.binding_bytes != expected.binding {return false}
	rfd, rr := session_open_file(host, "receipt", device, c.receipt_bytes[:])
	if rr != .None {return false}
	c.receipt = rfd
	snapshot_fd, n, sr := open_private_file(host, SNAPSHOT_FILE_NAME, read.snapshot[:], 0, device)
	if sr != .None {return false}
	read.snapshot_fd, read.snapshot_n = snapshot_fd, n
	coord, valid := catalog_snapshot_decode(read.snapshot[:n])
	if !valid || coord != req.snapshot {return false}
	receipt, info, paired := session_pair_verified(host, device, c, req.run_id, allow_catalog = true, checked_close = true)
	if paired != .None || receipt != expected^ || !c.has_pin || info.version != .Plan_1 ||
	   c.contract != .V1 || c.catalog_n != n || c.catalog_snapshot != read.snapshot ||
	   info.header.identity != receipt.terminal.identity || report.view.plan_revision != info.header.identity.definition ||
	   report.view.plan_instance != c.pin_bytes || report.view.snapshot_n != n || report.view.snapshot != read.snapshot {
		return false
	}

	source, err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if err != nil {return false}
	defer {
		mem.zero_slice(source)
		delete(source, a)
	}
	sfd, sn, opened := open_private_file(host, "source", source, 0, device)
	if opened != .None {return false}
	read.source_fd, read.source = sfd, source[:sn]
	read.definition = info.header.identity.definition
	if sha256(read.source) != read.definition {return false}
	req := req
	ad, code := admit_catalog_source(read.source, input_view(&req.inputs), req.has_grant, false, a)
	defer admitted_release(&ad)
	if code != "" || !catalog_admission_matches(&ad, coord.id, read.source, read.definition, c.pin_bytes) ||
	   check_admitted_pin(info, c.pin_bytes, &ad) != .None || !named_binding_matches(&req, c.binding_bytes[:], info, &ad) {
		return false
	}
	plan := admitted_plan(&ad)
	apply_access_rule(plan, info.rule)
	if !named_open_journal(&read) {return false}

	first, first_err := new(rs.Workspace, a)
	if first_err != nil {return false}
	defer {
		mem.zero_explicit(first, size_of(rs.Workspace))
		free(first, a)
	}
	second, second_err := new(rs.Workspace, a)
	if second_err != nil {return false}
	defer {
		mem.zero_explicit(second, size_of(rs.Workspace))
		free(second, a)
	}
	trace, trace_err := new(Result_Trace, a)
	if trace_err != nil {return false}
	trace_released := false
	defer {
		if !trace_released {result_trace_release(trace, probe)}
		mem.zero_explicit(trace, size_of(Result_Trace))
		free(trace, a)
	}
	trace.inner = {host_fd = host, device = device, identity = info.header.identity}
	trace.probe = hooks.probe
	raise_result_pin_limit()
	head, reason := root_result_replay(root, info.header, plan, receipt, .V1, trace, first, second, named_read_final, &read)
	if reason != .None || trace.overflow {return false}
	kind, text := named_replayed_value(head, &ad, receipt)
	if kind == .Invalid {return false}

	staged: [fr.MAX_TEXT_BYTES]u8
	defer mem.zero_slice(staged[:])
	used := copy(staged[:], text)
	if hooks.after_stage != nil {hooks.after_stage(hooks.ctx)}
	mem.zero_explicit(first, size_of(rs.Workspace))
	mem.zero_explicit(second, size_of(rs.Workspace))
	result_trace_verify(trace)
	replayed, again := root_result_replay(root, info.header, plan, receipt, .V1, trace, first, second, named_read_final, &read)
	if again != .None || !result_trace_complete(trace) {return false}
	other_kind, other_text := named_replayed_value(replayed, &ad, receipt)
	if other_kind != kind || other_text != string(staged[:used]) {return false}
	for fd, i in trace.pins[:trace.n] {
		id_now, identified := result_identity(fd)
		name := result_name(trace.keys[i], trace.refs[i])
		if !identified || id_now != trace.ids[i] ||
		   !file_binding_size_ok(host, string(name[:]), fd, device, id_now.size) {return false}
	}
	result_trace_release(trace, probe)
	trace_released = true
	closed := named_close(&read, probe)
	if !closed || trace.close_failed {return false}

	copy(out.bytes[:], staged[:used])
	out.kind, out.n = kind, used
	return true
}
