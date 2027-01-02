#+build darwin
package runhost

// The one confirmed read behind workflowSession (docs/migration/noko-graphql-
// session-snapshot.md). It shares the root row reader with the session views
// and returns only typed scalars by value. It never creates, repairs, writes or
// launches.

import fpl "../flowplan"
import fr "../flowrun"
import ps "../publicsessions"
import rs "../runstate"
import st "../runstore"
import sd "../sessiondirectory"
import ss "../sessionsnapshot"
import "core:mem"
import "core:strings"

Snapshot_Read :: struct {
	outcome: ss.Outcome,
	id:      u64, // confirmed root run ID, zero unless Confirmed
	cause:   ss.Cause,
}

// Confirmed absence means neither the host directory nor the journal of this
// run exists under a verified root. Any partial run is a store failure.
@(private = "file")
snapshot_run_absent :: proc(root_fd: i32, id: u64) -> bool {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_exists, host_uncertain := entry_exists(root_fd, string(name[:]))
	journal_exists, journal_uncertain := entry_exists(root_fd, string(name[2:]))
	return !host_exists && !host_uncertain && !journal_exists && !journal_uncertain
}

@(private = "file")
snapshot_cause :: proc(c: rs.Cause) -> (ss.Cause, bool) {
	switch c {
	case .None: return .None, true
	case .Succeeded: return .Succeeded, true
	case .Failed: return .Failed, true
	case .Step_Limit: return .Step_Limit, true
	case .Timeout: return .Timeout, true
	case .Cancelled: return .Cancelled, true
	case .Stalled: return .Stalled, true
	case .Ambiguous: return .Ambiguous, true
	case .Exhausted: return .Exhausted, true
	case .Internal: return .Internal, true
	case .Out_Of_Memory: return .Out_Of_Memory, true
	}
	return .None, false
}

session_snapshot_read :: proc(root: string, id: u64) -> Snapshot_Read {
	return session_snapshot_read_observed(root, id, nil, nil, nil)
}

@(private)
session_snapshot_read_observed :: proc(root: string, id: u64, observe: st.Observer, family_observe: st.Family_Observer, observe_ctx: rawptr) -> (result: Snapshot_Read) {
	if id == 0 {return}
	root_fd, device, inode, walked := walk_root(root)
	if walked != .None {return}
	defer close_fd(root_fd)
	if snapshot_run_absent(root_fd, id) {return {outcome = .Missing}}
	row, reason := confirmed_root_row(root_fd, device, inode, root, id, observe, family_observe, observe_ctx)
	if reason != st.Reason.None || row.id != id {return}
	cause, known := snapshot_cause(row.terminal)
	if !known {return}
	return {outcome = .Confirmed, id = row.id, cause = cause}
}

// ---------------------------------------------------------------------------
// The full confirmed projection of the public GraphQL session reads
// (docs/migration/noko-legacy-graphql-public-sessions.md). It confirms a run
// exactly as the session directory does and additionally folds its validated
// journal frames. Nothing is written, repaired, synced or launched.
// ---------------------------------------------------------------------------

Public_Execution :: struct {
	step:    string,
	serial:  u32,
	attempt: u64,
	status:  ps.Exec_Status,
}

// Owned by the caller after a Confirmed read. Release with
// public_session_release.
Public_Session :: struct {
	outcome:          ss.Outcome,
	family:           bool, // an inline run-child family, without a projection
	id, parent, root: u64,
	revision:         u64,
	cause:            ps.Cause,
	wait_pending:     bool,
	workflow_id:      string,
	current_step:     string, // empty when no entry is open
	executions:       []Public_Execution,
	step_limit:       u32,
	start_ms:         u64,
	deadline_ms:      u64,
	lineage_revision: u64, // zero unless derived
	monitored:        bool,
	boot:             [16]u8,
	allocator:        mem.Allocator,
}

@(private)
public_text_release :: proc(text: string, a: mem.Allocator) {
	mem.zero_explicit(raw_data(text), len(text))
	delete(text, a)
}

public_session_release :: proc(s: ^Public_Session) {
	if s == nil {return}
	if s.allocator.procedure != nil {
		public_text_release(s.workflow_id, s.allocator)
		public_text_release(s.current_step, s.allocator)
		for item in s.executions {
			public_text_release(item.step, s.allocator)
		}
		delete(s.executions, s.allocator)
	}
	s^ = {}
}

@(private)
public_cause :: proc(c: rs.Cause) -> (ps.Cause, bool) {
	switch c {
	case .None: return .None, true
	case .Succeeded: return .Succeeded, true
	case .Failed: return .Failed, true
	case .Step_Limit: return .Step_Limit, true
	case .Timeout: return .Timeout, true
	case .Cancelled: return .Cancelled, true
	case .Stalled: return .Stalled, true
	case .Ambiguous: return .Ambiguous, true
	case .Exhausted: return .Exhausted, true
	case .Internal: return .Internal, true
	case .Out_Of_Memory: return .Out_Of_Memory, true
	}
	return .None, false
}

// Feeds every validated frame into the pure execution trail. Its data counts
// only when the whole confirmation holds.
@(private)
public_fold_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	trail := cast(^ps.Trail)ctx
	if trail == nil || record == nil {return}
	key := record.event.key
	#partial switch record.event.op {
	case .Dispatch: ps.trail_dispatch(trail, key.ticket.serial, key.ticket.step, key.attempt)
	case .Park: ps.trail_park(trail, key.ticket.serial)
	case .Answer_True, .Answer_False: ps.trail_answer(trail)
	}
	for item in record.closed[:record.closed_count] {
		result := ps.Exec_Status.Completed
		if item.disposition != .Success {
			result = .Cancelled if record.terminal.cause == .Cancelled else .Failed
		}
		ps.trail_close(trail, item.ticket.serial, result)
	}
	for issued in record.issued[:record.issued_count] {
		ps.trail_issue(trail, issued.ticket.serial, issued.ticket.step)
	}
}

// Copy the folded trail into storage owned by `out`.
@(private)
public_trail_copy :: proc(trail: ^ps.Trail, plan: ^fr.Plan, out: ^Public_Session) -> bool {
	items, err := make([]Public_Execution, trail.count, out.allocator)
	if err != nil {return false}
	out.executions = items
	for attempt, i in trail.attempts[:trail.count] {
		if int(attempt.step) >= plan.n_steps {return false}
		name, clone_err := strings.clone(fr.plan_step_id(plan, attempt.step), out.allocator)
		if clone_err != nil {return false}
		items[i] = {step = name, serial = attempt.serial, attempt = attempt.attempt, status = attempt.status}
	}
	step, open := ps.trail_current(trail)
	if open {
		if int(step) >= plan.n_steps {return false}
		name, clone_err := strings.clone(fr.plan_step_id(plan, step), out.allocator)
		if clone_err != nil {return false}
		out.current_step = name
	}
	return true
}

// One confirmed run against the pinned root. `out` is filled only when the
// whole confirmation holds and is otherwise released. The root field is left
// to the caller.
@(private)
public_confirm :: proc(
	root_fd: i32, device: u64, root: string, id: u64, source: []u8, a: mem.Allocator, out: ^Public_Session,
	inspection: ^Inspection_Projection = nil, sink: Run_Inspection_Sink = nil, user: rawptr = nil,
) -> (ok: bool) {
	out^ = {allocator = a}
	defer if !ok {public_session_release(out)}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	if hr != .None {return false}
	defer close_fd(host)
	binding: [BINDING_BYTES]u8
	bfd, br := session_open_file(host, "binding", device, binding[:])
	if br != .None {return false}
	defer close_fd(bfd)
	bytes: [RECEIPT_BYTES]u8
	rfd, er := session_open_file(host, "receipt", device, bytes[:])
	if er != .None {return false}
	defer close_fd(rfd)
	check := Directory_Check {
		read = {
			root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root,
			host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)),
			binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1,
		},
		source = -1,
		source_buf = source,
	}
	receipt, info, pair_reason := session_pair_verified(host, device, &check.read, id, allow_catalog = inspection != nil)
	if pair_reason != .None {return false}
	defer session_check_release(&check.read)

	n, sr := read_private_file(host, "source", source, 0, device)
	if sr != .None || n == 0 {
		if inspection != nil && sr == .Missing {inspection.plan_absent = true}
		return false
	}
	sfd, sfr := session_open_file(host, "source", device, source[:n])
	if sfr != .None {return false}
	defer close_fd(sfd)
	check.source, check.source_size = sfd, u64(n)
	check.definition = info.header.identity.definition
	if sha256(source[:n]) != check.definition {return false}

	pin: Maybe([32]u8)
	if check.read.has_pin {pin = check.read.pin_bytes}
	ad, qplan, code := admit_or_question(source[:n], true, a, info.version, info.header.commands)
	if len(code) != 0 {return false}
	defer {
		admitted_release(&ad)
		question_release(&qplan)
	}
	plan := qplan
	row: sd.Row
	if qplan != nil {
		_, pinned := pin.?
		if info.version != .Legacy || pinned || !directory_question_id(source[:n], a, &row) {return false}
	} else {
		if info.version == .Plan_1 && info.header.limit > ad.max_issues {return false}
		if check_admitted_pin(info, pin, &ad) != .None {return false}
		compiled, found := fpl.summary(&ad.handle)
		if !found || !sd.row_set_workflow(&row, compiled.id) {return false}
		plan = admitted_plan(&ad)
	}
	if plan == nil {return false}

	trail, trail_err := new(ps.Trail, a)
	if trail_err != nil {return false}
	defer {
		mem.zero_explicit(trail, size_of(ps.Trail))
		free(trail, a)
	}
	observer := Inspection_Observe{trail, inspection}
	if inspection != nil {inspection.trace.start = info.header.start_ms}
	selected, summary, status := st.committed(root_fd, id, directory_final_check, &check, inspection_observe, &observer)
	if status.reason != .None {return false}
	if !session_stream_matches(selected, summary, info.header, receipt, check.read.contract) {return false}
	cause, known := public_cause(receipt.terminal.cause)
	if !known || trail.broken {return false}
	ps.trail_finish(trail, cause)
	out.id, out.revision, out.cause = id, receipt.revision, cause
	out.wait_pending = cause == .None && trail.parked != 0
	out.step_limit, out.start_ms, out.deadline_ms = info.header.limit, info.header.start_ms, info.header.deadline_ms
	out.monitored, out.boot = info.header.monitored, info.boot
	if check.read.manifest.present {
		lineage, valid := lineage_decode(check.read.manifest.bytes[:])
		if !valid || lineage.child != id || lineage.parent == 0 {return false}
		out.parent, out.lineage_revision = lineage.parent, lineage.revision
	}
	workflow, clone_err := strings.clone(string(row.workflow[:row.workflow_len]), a)
	if clone_err != nil {return false}
	out.workflow_id = workflow
	if !public_trail_copy(trail, plan, out) {return false}
	out.outcome = .Confirmed
	if inspection != nil {
		if sink == nil || inspection.trace.bad || inspection.trace.revision != summary.revision {return false}
		inspection.origin = info.header.identity
		inspection.plan = &ad.handle if qplan == nil else nil
		inspection.native = plan
		inspection.model = binding_is_v2(binding[:]) || binding_is_v3(binding[:])
		if !sink(user, inspection) {return false}
	}
	return true
}

@(private)
Public_Ancestry :: struct {
	root_fd: i32,
	device:  u64,
	root:    string,
	source:  []u8,
	a:       mem.Allocator,
}

@(private)
public_parent :: proc(ctx: rawptr, id: u64) -> (u64, bool) {
	c := cast(^Public_Ancestry)ctx
	item: Public_Session
	if !public_confirm(c.root_fd, c.device, c.root, id, c.source, c.a, &item) {return 0, false}
	parent := item.parent
	public_session_release(&item)
	return parent, true
}

// The pinned root path still names the same directory.
@(private)
public_root_unchanged :: proc(root: string, device, inode: u64) -> bool {
	again, again_device, again_inode, reason := walk_root(root)
	if reason != .None {return false}
	close_fd(again)
	return again_device == device && again_inode == inode
}

// One confirmed full projection, Missing for a run absent from a valid store
// and Failed for everything else.
session_public_read :: proc(root: string, id: u64, a: mem.Allocator) -> (result: Public_Session) {
	if id == 0 {return}
	root_fd, device, inode, walked := walk_root(root)
	if walked != .None {return}
	defer close_fd(root_fd)
	if !st.descriptor_is_local(root_fd) {return}
	if snapshot_run_absent(root_fd, id) {return {outcome = .Missing}}
	row, reason := confirmed_root_row(root_fd, device, inode, root, id)
	if reason != st.Reason.None || row.id != id {return}
	if row.family {return {outcome = .Confirmed, family = true, id = id}}

	source, source_err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if source_err != nil {return}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	item: Public_Session
	if !public_confirm(root_fd, device, root, id, source, a, &item) {return}
	ancestry := Public_Ancestry{root_fd, device, root, source, a}
	top, resolved := ps.resolve_root(id, item.parent, public_parent, &ancestry)
	if !resolved || !public_root_unchanged(root, device, inode) {
		public_session_release(&item)
		return
	}
	item.root = top
	return item
}
