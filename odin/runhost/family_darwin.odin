#+build darwin
package runhost

// Family host (docs/migration/noko-child-reservation.md). One serial
// coordinator drives one parent and one child call through the public
// runstate family decisions and the runstore family append. Only literal,
// pass and fail nodes are admitted, so no worker, grant or physical job
// exists. Every transition is prepared from the live head, published with
// one append and swapped in only on a definite acknowledgement.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "base:runtime"
import "core:mem"
import "core:sys/posix"

@(private)
Family_Session :: struct {
	a:           mem.Allocator,
	platform:    Platform,
	req:         Family_Request,
	out:         ^Report,
	snaps:       [2]fr.Snapshot,
	plans:       st.Family_Plans,
	owner:       st.Owner,
	token:       u64,
	owner_live:  bool,
	root_fd:     i32,
	host_fd:     i32,
	device:      u64,
	inode:       u64,
	hname:       [18]u8,
	header:      st.Family_Image_Header,
	hbytes:      [st.FAMILY_HEADER_BYTES]u8,
	ws_a, ws_b:  ^rs.Family_Workspace,
	head:        ^rs.Family_Workspace,
	scratch:     ^rs.Family_Workspace,
	stamp:       st.Stamp,
	armed:       bool,
	force_cancel: bool,
	next_gen:    u64,
	has_row:     bool,
	row:         Family_Row,
	cleanup_failed: bool, // a release did not succeed
}

// family_main serves run-child, resume-child and cancel-child. Pure parsing
// runs first. Help and usage touch no store.
family_main :: proc(verb: string, tail: []string) -> int {
	fr.native_ignore_sigpipe()
	req, kind := parse_family_request(verb, tail)
	platform := native_platform()
	switch kind {
	case .Help:
		if !platform.write(nil, .Out, family_help_text(req.verb)) {
			out := Report{kind = .Error, verb = verb}
			report_error(&out, "write_failed")
			_ = write_error_line(&out, platform)
			return 1
		}
		return 0
	case .Usage:
		out := Report{kind = .Error, verb = verb}
		report_error(&out, "usage")
		_ = write_error_line(&out, platform)
		return 2
	case .Ok:
	}
	return family_execute(req, platform, context.allocator)
}

@(private)
family_execute :: proc(req: Family_Request, platform: Platform, a: mem.Allocator) -> int {
	out: Report
	out.kind = .None
	out.verb = family_verb_name(req.verb)
	f, err := new(Family_Session, a)
	if err != nil || f == nil {
		report_error(&out, "out_of_memory")
		_ = write_error_line(&out, platform)
		return 1
	}
	f.a, f.platform, f.req, f.out = a, platform, req, &out
	f.root_fd, f.host_fd = -1, -1
	family_session(f)
	// The row is read for the output and exit while the session is live.
	code := family_report(f, platform)
	if !family_cleanup(f) {
		out.cleanup_failed = true
		if out.kind != .Error {write_cleanup_line(&out, platform)}
		if code == 0 {code = 1}
	}
	return code
}

@(private = "file")
family_session :: proc(f: ^Family_Session) {
	a, req, out := f.a, f.req, f.out
	err: mem.Allocator_Error
	f.ws_a, err = new(rs.Family_Workspace, a)
	if err == nil {f.ws_b, err = new(rs.Family_Workspace, a)}
	if err != nil {
		report_error(out, "out_of_memory")
	} else if req.verb == .Run_Child {
		family_create_run(f)
	} else {
		family_reopen_run(f)
	}
}

@(private)
family_cleanup :: proc(f: ^Family_Session) -> (released: bool) {
	a := f.a
	family_close_owner(f)
	if f.armed && f.platform.disarm != nil {f.platform.disarm(f.platform.ctx)}
	if !release_slot(f.platform.release_probe, &f.host_fd) {f.cleanup_failed = true}
	if !release_slot(f.platform.release_probe, &f.root_fd) {f.cleanup_failed = true}
	family_release_snapshots(f)
	if f.plans.parent != nil {fr.plan_release(&f.plans.parent)}
	if f.plans.child != nil {fr.plan_release(&f.plans.child)}
	if f.ws_a != nil {
		mem.zero_explicit(f.ws_a, size_of(rs.Family_Workspace))
		free(f.ws_a, a)
	}
	if f.ws_b != nil {
		mem.zero_explicit(f.ws_b, size_of(rs.Family_Workspace))
		free(f.ws_b, a)
	}
	released = !f.cleanup_failed
	mem.zero_explicit(f, size_of(Family_Session))
	free(f, a)
	return
}

@(private)
family_close_owner :: proc(f: ^Family_Session) {
	if !f.owner_live {return}
	f.owner_live = false
	if st.close(&f.owner, f.token).reason != .None {f.cleanup_failed = true}
}

@(private)
family_release_snapshots :: proc(f: ^Family_Session) {
	for &snap in f.snaps {
		if snap.backing != nil {
			mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
			delete(snap.backing, f.a)
		}
		snap = {}
	}
}

// Write the confirmed final view or the error line. Reporting never reruns
// work and never mutates the journal.
@(private)
family_report :: proc(f: ^Family_Session, platform: Platform) -> int {
	out := f.out
	if out.kind == .Pending_Cancel {
		if !platform.write(platform.ctx, .Out, "{\"cancel\":\"requested\"}\n") {
			report_error(out, "write_failed")
			_ = write_error_line(out, platform)
		}
		return 1
	}
	if out.kind == .Error || !f.has_row {
		if out.kind != .Error {report_error(out, "internal")}
		_ = write_error_line(out, platform)
		return exit_for_report(out)
	}
	buf: [FAMILY_OUTPUT_BYTES]u8
	n, ok := render_family_rows(buf[:], f.row, true)
	if !ok || !platform.write(platform.ctx, .Out, string(buf[:n])) {
		report_error(out, "write_failed")
		_ = write_error_line(out, platform)
		return 1
	}
	#partial switch f.row.terminal {
	case .Succeeded: return 0 if f.req.verb != .Cancel_Child else 1
	case .Cancelled: return 0 if f.req.verb == .Cancel_Child else 130
	case .Timeout: return 124
	}
	return 1
}

@(private)
family_fail_snapshot :: proc(out: ^Report, status: fr.Snapshot_Status) {
	switch status {
	case .Ok: report_error(out, "internal")
	case .Io: report_error(out, "io")
	case .Limit: report_error(out, "limit")
	case .Out_Of_Memory: report_error(out, "out_of_memory")
	}
}

@(private)
family_host_name :: proc(f: ^Family_Session, id: u64) {
	copy(f.hname[:2], "h-")
	hex := id_hex(id)
	copy(f.hname[2:], hex[:])
}

@(private)
family_hname :: proc(f: ^Family_Session) -> string {
	return string(f.hname[:])
}

// Compile both documents once. The parent uses the ordinary grammar and the
// child the seeded grammar. Shape, workflow IDs and digests are checked here.
@(private)
family_compile :: proc(f: ^Family_Session, parent, child: []u8) -> (call_step: u32, ok: bool) {
	out := f.out
	code: fr.Code
	f.plans.parent, code = fr.plan_compile(parent, f.a)
	if code != .None {
		report_error(out, fr.code_text(code))
		return 0, false
	}
	f.plans.child, code = fr.plan_compile_seeded(child, f.a)
	if code != .None {
		report_error(out, fr.code_text(code))
		return 0, false
	}
	step, shaped := rs.family_shape(f.plans.parent, f.plans.child)
	if !shaped || !family_ids_differ(parent, child) || sha256(parent) == sha256(child) {
		report_error(out, "invalid_family")
		return 0, false
	}
	return step, true
}

@(private)
family_create_run :: proc(f: ^Family_Session) {
	req, out := f.req, f.out
	if f.platform.snapshot == nil {
		report_error(out, "internal")
		return
	}
	paths := [2]string{req.parent, req.child}
	for i in 0 ..< 2 {
		f.snaps[i] = f.platform.snapshot(f.platform.ctx, paths[i], f.a)
		if f.snaps[i].status != .Ok {
			family_fail_snapshot(out, f.snaps[i].status)
			return
		}
	}
	parent, child := f.snaps[0].bytes, f.snaps[1].bytes
	call_step, compiled := family_compile(f, parent, child)
	if !compiled {return}
	literal := transmute([]u8)fr.plan_literal(f.plans.parent, f.plans.parent.entry)
	if len(literal) == 0 || len(parent) > int(max(u32)) || len(child) > int(max(u32)) {
		report_error(out, "invalid_family")
		return
	}
	input := ref_of(literal)
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	f.root_fd, f.device, f.inode = root_fd, device, inode
	if f.platform.arm != nil {
		if !f.platform.arm(f.platform.ctx) {
			report_error(out, "io")
			return
		}
		f.armed = true
	}
	now, now_ok := now_of(f.platform)
	boot, boot_ok := boot_of(f.platform)
	if !now_ok || !boot_ok {
		report_error(out, "clock")
		return
	}
	if ist := family_acquire(f); ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	family_host_name(f, req.run_id)
	idname := id_hex(req.run_id)
	for name in ([2]string{family_hname(f), string(idname[:])}) {
		if exists, uncertain := entry_exists(root_fd, name); exists || uncertain {
			set_store_error(out, .Stale, .Reserve)
			return
		}
	}
	host_fd, mreason := make_host_dir(root_fd, family_hname(f))
	if mreason != .None {
		set_store_error(out, mreason, .Reserve)
		return
	}
	f.host_fd = host_fd
	pins := family_pins(device, inode, boot, len(parent), len(child))
	f.header = family_bind(req.run_id, parent, child, input, call_step, req.max_steps, now, req.deadline_ms, pins)
	encoded, encoded_ok := st.encode_family_header(f.header)
	if !encoded_ok || !st.family_image_header_valid(f.header) {
		report_error(out, "internal_validate")
		return
	}
	f.hbytes = encoded
	// Immutable evidence first, then the binding that names it.
	if r := write_immutable(host_fd, FAMILY_FILE_PARENT, parent, device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if r := write_immutable(host_fd, FAMILY_FILE_CHILD, child, device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if r := write_immutable(host_fd, FAMILY_FILE_INPUT, literal, device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if r := write_immutable(host_fd, FAMILY_FILE_BINDING, f.hbytes[:], device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	family_release_snapshots(f)
	result, stamp := st.create_family(&f.owner, f.token, f.header, f.plans, f.ws_a)
	if result.status.reason == .Unknown_Commit {
		family_unknown(f, st.Stamp{}, result)
		return
	}
	if result.status.reason != .None {
		set_store_error(out, result.status.reason, result.status.phase)
		return
	}
	f.stamp, f.head, f.scratch = stamp, f.ws_a, f.ws_b
	hit_family_barrier(f, .Before_Initial_Receipt)
	if reason := family_publish_receipt(f); reason != .None {
		set_store_error(out, reason, .Acknowledge)
		return
	}
	hit_family_barrier(f, .After_Create)
	family_drive(f)
}

@(private)
hit_family_barrier :: proc(f: ^Family_Session, point: Barrier_Point) {
	if f.platform.barrier != nil {f.platform.barrier(f.platform.ctx, point)}
}

@(private)
family_acquire :: proc(f: ^Family_Session) -> st.Status {
	f.owner = {}
	token, status := st.acquire(&f.owner, f.root_fd, f.device, f.inode)
	if status.reason == .None {
		f.token = token
		f.owner_live = true
		when st.RELEASE_FAULTS {f.owner.release_probe = f.platform.release_probe}
	}
	return status
}

// Reopen from the immutable host files. Nothing from the authoring paths,
// a new budget or a new deadline is accepted here.
@(private)
family_reopen_run :: proc(f: ^Family_Session) {
	req, out := f.req, f.out
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	f.root_fd, f.device, f.inode = root_fd, device, inode
	family_host_name(f, req.run_id)
	ist := family_acquire(f)
	if ist.reason == .Busy && req.verb == .Cancel_Child {
		if !family_cancel_busy(f) {return}
	} else if ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	if f.platform.arm != nil {
		if !f.platform.arm(f.platform.ctx) {
			report_error(out, "io")
			return
		}
		f.armed = true
	}
	// Only a busy cancellation holds a host here. The marker stays when this
	// handoff fails, and nothing is reopened.
	if !release_slot(f.platform.release_probe, &f.host_fd) {
		set_store_error(out, .IO, .Read)
		return
	}
	host_fd, hreason := open_named_dir(root_fd, family_hname(f))
	if hreason != .None {
		set_store_error(out, hreason, .Read)
		return
	}
	f.host_fd = host_fd
	if !family_load_header(f) {return}
	if !family_load_plans(f) {return}
	head, stamp, rst := st.rebuild_family(&f.owner, f.token, f.header, f.plans, f.ws_a, f.ws_b)
	if rst.reason != .None {
		set_store_error(out, rst.reason, rst.phase)
		return
	}
	f.head, f.stamp = head, stamp
	f.scratch = f.ws_b if head == f.ws_a else f.ws_a
	if family_terminal(f) {
		if reason := family_publish_receipt(f); reason != .None {
			set_store_error(out, reason, .Acknowledge)
			return
		}
		family_fill_row(f)
		return
	}
	if req.verb == .Cancel_Child {f.force_cancel = true}
	if f.owner.recovery_required {
		// An unsettled dispatched job after takeover is ambiguous. The only
		// legal record is a stop and nothing is dispatched again.
		sample, lost := family_sample(f)
		stop := rs.Family_Command{op = .Stop, event = {op = .Stop, reason = .Internal}}
		adv := family_advance(f, sample, stop, lost)
		if adv == .Error || adv == .Unknown {return}
		if !family_terminal(f) {
			report_error(out, "internal")
			return
		}
		family_fill_row(f)
		return
	}
	family_drive(f)
}

@(private)
family_load_header :: proc(f: ^Family_Session) -> bool {
	out := f.out
	n, reason := read_private_file(f.host_fd, FAMILY_FILE_BINDING, f.hbytes[:], st.FAMILY_HEADER_BYTES, f.device)
	if reason != .None || n != st.FAMILY_HEADER_BYTES {
		set_store_error(out, reason_or_corrupt(reason), .Read)
		return false
	}
	header, decoded := st.decode_family_header(f.hbytes[:])
	if decoded != .None || header.family.root.identity.run_id != f.req.run_id ||
	   header.pins.device != f.device || header.pins.inode != f.inode {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return false
	}
	f.header = header
	return true
}

// Recheck the exact pinned lengths and digests of both documents and the
// projected input before compiling anything.
@(private)
family_load_plans :: proc(f: ^Family_Session) -> bool {
	out := f.out
	pins := f.header.pins
	lengths := [2]u32{pins.parent_length, pins.child_length}
	names := [2]string{FAMILY_FILE_PARENT, FAMILY_FILE_CHILD}
	digests := [2][32]u8{f.header.family.root.identity.definition, f.header.family.child_definition}
	if lengths[0] > fr.MAX_INPUT_BYTES || lengths[1] > fr.MAX_INPUT_BYTES {
		set_store_error(out, .Corrupt, .Validate)
		return false
	}
	docs: [2][]u8
	defer for d in docs {
		if d != nil {
			mem.zero_explicit(raw_data(d), len(d))
			delete(d, f.a)
		}
	}
	for i in 0 ..< 2 {
		buf, err := make([]u8, int(lengths[i]), f.a)
		if err != nil {
			report_error(out, "out_of_memory")
			return false
		}
		docs[i] = buf
		n, reason := read_private_file(f.host_fd, names[i], buf, int(lengths[i]), f.device)
		if reason != .None || n != int(lengths[i]) || sha256(buf) != digests[i] {
			set_store_error(out, reason_or_corrupt(reason), .Validate)
			return false
		}
	}
	call_step, compiled := family_compile(f, docs[0], docs[1])
	if !compiled {return false}
	input: [fr.MAX_TEXT_BYTES]u8
	n, reason := read_private_file(f.host_fd, FAMILY_FILE_INPUT, input[:], int(f.header.family.input.size), f.device)
	if reason != .None || ref_of(input[:n]) != f.header.family.input || call_step != f.header.family.call_step {
		set_store_error(out, reason_or_corrupt(reason), .Validate)
		return false
	}
	return true
}

// A failed length or digest check carries no store reason of its own.
@(private)
reason_or_corrupt :: proc "contextless" (reason: st.Reason) -> st.Reason {
	if reason == .None {return .Corrupt}
	return reason
}

@(private)
family_terminal :: proc(f: ^Family_Session) -> bool {
	return f.head != nil && f.head.parent.terminal.cause != .None
}

@(private)
family_fill_row :: proc(f: ^Family_Session) {
	term, _ := rs.terminal_view(&f.head.parent)
	f.row = {
		family = true, id = f.header.family.root.identity.run_id, revision = f.head.revision, digest = f.stamp.digest,
		definition = f.header.family.root.identity.definition, child_definition = f.header.family.child_definition,
		terminal = term.cause, link = f.head.link,
	}
	f.has_row = true
}

// Busy cancellation places the monotonic marker under the verified host
// directory, then retries acquisition. It never claims the cancel by itself.
@(private)
family_cancel_busy :: proc(f: ^Family_Session) -> bool {
	out := f.out
	host_fd, hreason := open_named_dir(f.root_fd, family_hname(f))
	if hreason != .None {
		set_store_error(out, hreason, .Read)
		return false
	}
	f.host_fd = host_fd
	if !family_load_header(f) {return false}
	idname := id_hex(f.req.run_id)
	jfd, jreason := open_named_dir(f.root_fd, string(idname[:]))
	if jreason != .None {
		set_store_error(out, jreason, .Read)
		return false
	}
	if !release_fd(f.platform.release_probe, jfd) {
		set_store_error(out, .IO, .Read)
		return false
	}
	if r := place_cancel_marker(host_fd, f.device); r != .None {
		set_store_error(out, r, .Stage)
		return false
	}
	for _ in 0 ..< 50 {
		if f.platform.wait_ms != nil {f.platform.wait_ms(f.platform.ctx, 20)} else {fr.native_wait_ms(20)}
		ist := family_acquire(f)
		if ist.reason == .None {return true}
		if ist.reason != .Busy {
			set_store_error(out, ist.reason, ist.phase)
			return false
		}
	}
	out.kind = .Pending_Cancel
	return false
}

// Sample the original root clock and cancellation. A different boot or a
// failed clock read is clock loss and fails closed.
@(private)
family_sample :: proc(f: ^Family_Session) -> (sample: rs.Sample, lost: bool) {
	now, now_ok := now_of(f.platform)
	boot, boot_ok := boot_of(f.platform)
	lost = !now_ok || !boot_ok || family_boot_pin(boot) != f.header.pins.boot
	cancel := f.force_cancel
	if f.platform.signalled != nil && f.platform.signalled(f.platform.ctx) {cancel = true}
	if f.host_fd >= 0 && marker_present(f.host_fd, f.device) {cancel = true}
	return {now_ms = now, cancel = cancel}, lost
}

@(private)
family_recheck_binding :: proc(f: ^Family_Session) -> bool {
	if f.host_fd < 0 || f.root_fd < 0 || !getpath_equals(f.root_fd, f.req.root) {return false}
	if !host_dir_ok(f.root_fd, f.host_fd, family_hname(f), f.device) {return false}
	buf: [st.FAMILY_HEADER_BYTES]u8
	n, reason := read_private_file(f.host_fd, FAMILY_FILE_BINDING, buf[:], st.FAMILY_HEADER_BYTES, f.device)
	return reason == .None && n == st.FAMILY_HEADER_BYTES && buf == f.hbytes
}

// Prepare from the live head and publish with one append. The head swaps only
// on a definite committed successor.
@(private)
family_advance :: proc(f: ^Family_Session, sample_in: rs.Sample, command_in: rs.Family_Command, lost: bool) -> Adv {
	sample, command := sample_in, command_in
	if lost {
		sample = pin_clock_sample(sample, f.head.last_ms)
		command = {op = .Stop, event = {op = .Stop, reason = .Clock_Lost}}
	}
	identity := f.header.family.root.identity
	d := rs.family_prepare(f.head, f.plans.parent, f.plans.child, identity, f.head.revision, sample, command, f.scratch)
	#partial switch d.status {
	case .Prepared:
	case .Idle: return .Idle
	case .Frozen: return .Frozen
	case .Stale, .Invalid: return .Stale
	case:
		report_error(f.out, "stale_validate")
		return .Error
	}
	prev := f.stamp
	result, successor := st.append_family(&f.owner, f.token, f.stamp, f.head, f.plans, sample, command, d.record, f.scratch)
	if result.status.reason == .Unknown_Commit {
		family_unknown(f, prev, result)
		return .Unknown
	}
	if result.status.reason != .None {
		set_store_error(f.out, result.status.reason, result.status.phase)
		return .Error
	}
	f.head, f.scratch = f.scratch, f.head
	f.stamp = successor
	if reason := family_publish_receipt(f); reason != .None {
		set_store_error(f.out, reason, .Acknowledge)
		return .Error
	}
	switch d.record.op {
	case .Reserve_Call: hit_family_barrier(f, .After_Reserve)
	case .Start_Child: hit_family_barrier(f, .After_Dispatch)
	case .Publish_Call: hit_family_barrier(f, .After_Receipt_Commit)
	case .Child:
		// The child's own job cuts. Start_Child is the first After_Dispatch hit,
		// the child dispatch the second. Child settlement is After_Result_Sync.
		#partial switch command.event.op {
		case .Dispatch: hit_family_barrier(f, .After_Dispatch)
		case .Complete: hit_family_barrier(f, .After_Result_Sync)
		}
	case .Parent, .Stop:
	}
	return .Committed
}

// The next production decision for the live head. Order is fixed by the link.
@(private)
family_choose :: proc(f: ^Family_Session) -> (command: rs.Family_Command, ok: bool) {
	h := f.head
	switch h.link.phase {
	case .None, .Consumed:
		p := &h.parent
		if p.active_n == 0 {return {op = .Parent, event = {op = .Reserve}}, true}
		e := p.active[0]
		if e.phase == .Reserved {
			if h.link.phase == .None && e.key.ticket.step == h.header.call_step {
				return {op = .Reserve_Call, key = e.key}, true
			}
			return {op = .Parent, event = {op = .Dispatch, key = e.key}}, true
		}
		return {op = .Parent, event = {op = .Complete, key = e.key, outcome = family_outcome(f.plans.parent, e.key)}}, true
	case .Reserved:
		return {op = .Start_Child, key = h.link.key}, true
	case .Started:
		c := &h.child
		if c.active_n == 0 {return {op = .Child, event = {op = .Reserve}}, true}
		e := c.active[0]
		if e.phase == .Reserved {return {op = .Child, event = {op = .Dispatch, key = e.key}}, true}
		return {op = .Child, event = {op = .Complete, key = e.key, outcome = family_outcome(f.plans.child, e.key)}}, true
	case .Settled:
		return {op = .Publish_Call, key = h.link.key}, true
	}
	return {}, false
}

@(private)
family_outcome :: proc(plan: ^fr.Plan, key: rs.Key) -> rs.Outcome {
	if fr.plan_node_kind(plan, key.ticket.step) == .Fail {return .Failed}
	return .Success
}

// The serial coordinator loop. No second self-driving loop and no worker.
@(private)
family_drive :: proc(f: ^Family_Session) {
	for {
		if f.out.kind == .Error {return}
		if family_terminal(f) {
			family_fill_row(f)
			return
		}
		command, chosen := family_choose(f)
		if !chosen {
			report_error(f.out, "internal")
			return
		}
		sample, lost := family_sample(f)
		adv := family_advance(f, sample, command, lost)
		switch adv {
		case .Error, .Unknown: return
		case .Idle, .Stale, .Frozen:
			if !family_terminal(f) {
				report_error(f.out, "internal")
				return
			}
		case .Committed:
			if !family_terminal(f) && !family_start_gate(f, command) {return}
		}
	}
}

// Immediately before an actual start consume the one-use right minted from the
// acknowledged dispatch. A refusal commits the stop from the refusing sample.
// Returns false when the report is already set.
@(private)
family_start_gate :: proc(f: ^Family_Session, command: rs.Family_Command) -> bool {
	member: ^rs.Workspace
	key := command.event.key
	switch {
	case command.op == .Parent && command.event.op == .Dispatch: member = &f.head.parent
	case command.op == .Child && command.event.op == .Dispatch: member = &f.head.child
	case command.op == .Start_Child:
		member, key = &f.head.parent, command.key
	case:
		return true
	}
	entry: rs.Active
	found := false
	for i in 0 ..< member.active_n {
		if member.active[i].key == key && member.active[i].phase == .Dispatched {
			entry, found = member.active[i], true
		}
	}
	if f.next_gen == max(u64) {
		report_error(f.out, "limit")
		return false
	}
	f.next_gen += 1
	right := Right{key = key, owner_token = f.token, slot_generation = f.next_gen, dispatch_revision = entry.dispatch_revision, present = found}
	binding_ok := family_recheck_binding(f)
	sample, lost := family_sample(f)
	header := f.header.family.root
	_, remaining := fr.remaining_ms(header.start_ms, sample.now_ms, header.deadline_ms)
	obs := Start_Observation {
		live_key = key, has_live = found, dispatch_revision = entry.dispatch_revision,
		owner_ok = binding_ok && f.owner_live, has_authority = true, cancelled = sample.cancel,
		clock_ok = !lost, remaining_ok = remaining && sample.now_ms >= f.head.last_ms, terminal = family_terminal(f),
	}
	if consume_start(&right, obs) {return true}
	if !binding_ok {
		set_store_error(f.out, .Ownership_Lost, .Validate)
		return false
	}
	stop := rs.Family_Command{op = .Stop, event = {op = .Poll}}
	if lost {stop = {op = .Stop, event = {op = .Stop, reason = .Clock_Lost}}}
	adv := family_advance(f, sample, stop, lost)
	if adv == .Error || adv == .Unknown {return false}
	if !family_terminal(f) {
		report_error(f.out, "internal")
		return false
	}
	return true
}

// A committed record whose acknowledgement was lost. Reacquire once, resolve
// from the selected prefix and never continue from this process.
@(private)
family_unknown :: proc(f: ^Family_Session, prev: st.Stamp, result: st.Commit_Result) {
	out := f.out
	id := f.header.family.root.identity
	out.has_unknown = true
	out.unknown_id = id.run_id
	out.unknown_has_prev = prev.revision != 0
	out.unknown_prev_rev, out.unknown_prev_digest = prev.revision, prev.digest
	out.unknown_prop_rev, out.unknown_prop_digest = result.revision, result.digest
	report_error(out, "unknown_commit")
	if f.owner_live {
		family_close_owner(f)
		f.owner, f.token = {}, 0
	}
	ist := family_acquire(f)
	if ist.reason != .None {return}
	if prev.revision == 0 {
		out.unknown_resolution, _ = st.resolve_family_initial(&f.owner, f.token, id, result.digest)
	} else {
		out.unknown_resolution, _ = st.resolve_family(&f.owner, f.token, id, prev.revision, prev.digest, result.revision, result.digest)
	}
	out.has_resolution = true
}

// Publish the receipt of the validated head. Absent installs exclusively and
// an older receipt of this binding is replaced. Anything else fails closed.
@(private)
family_publish_receipt :: proc(f: ^Family_Session) -> st.Reason {
	term, _ := rs.terminal_view(&f.head.parent)
	want, ok := encode_family_receipt({
		binding = f.hbytes, revision = f.stamp.revision, chain = f.stamp.digest, phase = f.head.link.phase, terminal = term,
	})
	if !ok {return .Invalid}
	if !family_recheck_binding(f) {return .Policy}
	held: [FAMILY_RECEIPT_BYTES]u8
	fd, observed := session_open_file(f.host_fd, FAMILY_FILE_RECEIPT, f.device, held[:])
	missing := observed == .Missing
	if observed != .None && !missing {return observed}
	if fd >= 0 {close_fd(fd)}
	if !missing {
		if held == want {return .None}
		old, valid := decode_family_receipt(held[:])
		if !valid || old.binding != f.hbytes || old.revision >= f.stamp.revision {return .Policy}
	}
	for attempt in 0 ..< 256 {
		name: [18]u8
		copy(name[:2], "t-")
		digits := "0123456789abcdef"
		v := (u64(posix.getpid()) << 32) | u64(attempt)
		for i in 0 ..< 16 {
			name[17 - i] = digits[int(v & 15)]
			v >>= 4
		}
		tmp := string(name[:])
		written := write_immutable(f.host_fd, tmp, want[:], f.device)
		if written == .Stale {continue}
		if written != .None {return written}
		nbuf, named := name_buffer(tmp)
		if !named {return .Invalid}
		moved: bool
		if missing {
			moved = receipt_renameatx(f.host_fd, cname_of(&nbuf), f.host_fd, FAMILY_FILE_RECEIPT, RECEIPT_RENAME_EXCL) == 0
		} else {
			moved = posix.renameat(posix.FD(f.host_fd), cname_of(&nbuf), posix.FD(f.host_fd), FAMILY_FILE_RECEIPT) == .OK
		}
		if !moved {
			posix.unlinkat(posix.FD(f.host_fd), cname_of(&nbuf), {})
			return .IO
		}
		if posix.fsync(posix.FD(f.host_fd)) != .OK {return .IO}
		return .None
	}
	return .Stale
}

// ---------------------------------------------------------------------------
// noko session family N --store ROOT [--output json]

@(private)
Family_Read_Check :: struct {
	root, host, binding, receipt: i32,
	device:                       u64,
	root_path, host_name:         string,
	have:                         bool,
	binding_size, receipt_size:   u64,
	binding_bytes:                [st.FAMILY_HEADER_BYTES]u8,
	receipt_bytes:                [FAMILY_RECEIPT_BYTES]u8,
}

// Runs in the store's last image check while every descriptor is pinned.
@(private)
family_read_final_check :: proc "contextless" (ctx: rawptr) -> bool {
	context = runtime.default_context()
	c := (^Family_Read_Check)(ctx)
	if c == nil || !c.have {return false}
	_, _, _, bs, _, _, bok := fd_meta(c.binding)
	_, _, _, rs_size, _, _, rok := fd_meta(c.receipt)
	binding: [st.FAMILY_HEADER_BYTES]u8
	receipt: [FAMILY_RECEIPT_BYTES]u8
	bfd, br := session_open_file(c.host, FAMILY_FILE_BINDING, c.device, binding[:])
	if bfd >= 0 {close_fd(bfd)}
	rfd, rr := session_open_file(c.host, FAMILY_FILE_RECEIPT, c.device, receipt[:])
	if rfd >= 0 {close_fd(rfd)}
	return bok && rok && bs == c.binding_size && rs_size == c.receipt_size &&
		br == .None && rr == .None && binding == c.binding_bytes && receipt == c.receipt_bytes &&
		getpath_equals(c.root, c.root_path) && host_dir_ok(c.root, c.host, c.host_name, c.device) &&
		file_binding_size_ok(c.host, FAMILY_FILE_BINDING, c.binding, c.device, c.binding_size) &&
		file_binding_size_ok(c.host, FAMILY_FILE_RECEIPT, c.receipt, c.device, c.receipt_size)
}

// Read one confirmed row set. The family image is tried first. Only an
// Unsupported answer, which is how a version one journal answers, falls back
// to the singleton receipt read. Every other failure stays a failure.
family_read :: proc(root: string, id: u64) -> (row: Family_Row, reason: st.Reason) {
	if id == 0 {return {}, .Invalid}
	root_fd, device, inode, wr := walk_root(root)
	if wr != .None {return {}, wr}
	row, reason = family_read_open(root_fd, device, inode, root, id)
	close_fd(root_fd)
	if reason != .Unsupported {return}
	receipt, legacy := session_read(root, id)
	if legacy != .None {return {}, legacy}
	header, _, _, _ := decode_binding(receipt.binding[:])
	return {id = id, revision = receipt.revision, digest = receipt.chain, definition = header.identity.definition, terminal = receipt.terminal.cause}, .None
}

@(private)
family_read_open :: proc(root_fd: i32, device, inode: u64, root: string, id: u64, typed := false, observe: st.Family_Observer = nil, observe_ctx: rawptr = nil) -> (row: Family_Row, reason: st.Reason) {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	check := Family_Read_Check{root = root_fd, host = -1, binding = -1, receipt = -1, device = device, root_path = root, host_name = string(name[:])}
	defer {
		close_fd(check.binding)
		close_fd(check.receipt)
		close_fd(check.host)
	}
	host, host_reason := open_named_dir(root_fd, check.host_name)
	open_reason := host_reason // the first failed open, kept for the typed views
	if host_reason == .None {
		check.host = host
		bfd, br := session_open_file(host, FAMILY_FILE_BINDING, device, check.binding_bytes[:])
		rfd, rr := session_open_file(host, FAMILY_FILE_RECEIPT, device, check.receipt_bytes[:])
		check.binding, check.receipt = bfd, rfd
		open_reason = br if br != .None else rr
		if br == .None && rr == .None {
			_, _, _, check.binding_size, _, _, _ = fd_meta(bfd)
			_, _, _, check.receipt_size, _, _, _ = fd_meta(rfd)
			check.have = true
		}
	}
	header, head, status := st.family_committed(root_fd, id, family_read_final_check, &check, observe, observe_ctx)
	if status.reason != .None {
		// Without both pins the final check refuses with Ownership_Lost. The
		// typed views report the failed open instead. The CLI is unchanged.
		if typed && status.reason == .Ownership_Lost && !check.have && open_reason != .None {return {}, open_reason}
		return {}, status.reason
	}
	receipt, receipt_ok := decode_family_receipt(check.receipt_bytes[:])
	bound, bound_reason := st.decode_family_header(check.binding_bytes[:])
	if !check.have || !receipt_ok || bound_reason != .None || bound != header || receipt.binding != check.binding_bytes {return {}, .Bad_Result}
	if header.pins.device != device || header.pins.inode != inode || !st.family_image_header_valid(header) {return {}, .Bad_Result}
	if typed {
		// Distinct reasons for the read-only session views. The CLI collapses both.
		if head.summary.identity != header.family.root.identity {return {}, .Identity_Mismatch}
		if receipt.revision < head.summary.revision {return {}, .Stale}
	}
	if receipt.revision != head.summary.revision || receipt.chain != head.summary.digest ||
	   receipt.terminal != head.summary.terminal || receipt.phase != head.link.phase ||
	   head.summary.identity != header.family.root.identity {
		return {}, .Bad_Result
	}
	return {
		family = true, id = id, revision = head.summary.revision, digest = head.summary.digest,
		definition = header.family.root.identity.definition, child_definition = header.family.child_definition,
		terminal = head.summary.terminal.cause, link = head.link,
	}, .None
}

session_family_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	if len(args) == 2 && args[0] == "family" && args[1] == "--help" {
		if !fr.native_write(.Out, HELP_SESSION_FAMILY) {
			_ = fr.native_write(.Err, "noko session: error: write failed\n")
			return 1
		}
		return 0
	}
	valid := len(args) == 4 || len(args) == 6
	if valid {
		_, id_ok := canonical_run_id(args[1])
		valid = args[0] == "family" && id_ok && args[2] == "--store" && root_spelling_ok(args[3])
		if len(args) == 6 {valid = valid && args[4] == "--output" && args[5] == "json"}
	}
	if !valid {
		_ = fr.native_write(.Err, "noko session: error: usage\n")
		return 2
	}
	id, _ := canonical_run_id(args[1])
	row, reason := family_read(args[3], id)
	if reason != .None {
		_ = fr.native_write(.Err, "noko session: error: confirmed receipt unavailable\n")
		return 1
	}
	buf: [FAMILY_OUTPUT_BYTES]u8
	n, ok := render_family_rows(buf[:], row, len(args) == 6)
	if !ok || !fr.native_write(.Out, string(buf[:n])) {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}
