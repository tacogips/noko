package runstore

// Durable create, paired append and verified reopen for header version 3. The
// publication discipline is the one of create and append: reserve, stage in
// pending, sync, revalidate, select by rename and complete both barriers. Only
// an exact acknowledgement installs a cursor. Nothing here grants a launch.

import fc "../flowcore"
import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Called for each selected frame after runstate replay accepted its record.
// prior is the workspace before the transition, next the one after it and
// chain the receipt history before this frame. Everything is borrowed for the
// call. A reason other than None rejects the whole prefix.
Prompt_Observer :: #type proc(ctx: rawptr, prior, next: ^rs.Workspace, record: ^rs.Record, receipt: ^Prompt_Receipt, chain: ^Prompt_Chain) -> Reason

// Optional runstate replay of the walk. Without it only framing, links and the
// receipt history are checked.
@(private)
Prompt_Replay :: struct {
	plan: ^fc.Plan,
	a, b: ^rs.Workspace,
	reader: Result_Reader,
	rctx: rawptr,
	observe: Prompt_Observer,
	octx: rawptr,
}

@(private)
Prompt_Walk :: struct {
	chain: Prompt_Chain,
	summary: Summary,
	head: ^rs.Workspace,
}

// Fold every selected frame of a pinned image. The caller revalidates the
// descriptor binding around this call.
@(private)
prompt_walk :: proc(fd: i32, size: u64, expected: rs.Header, anchor: Prompt_Anchor, replay: ^Prompt_Replay = nil) -> (out: Prompt_Walk, reason: Reason) {
	defer if reason != .None {
		out = {}
		if replay != nil {
			mem.zero_explicit(replay.a, size_of(rs.Workspace))
			mem.zero_explicit(replay.b, size_of(rs.Workspace))
		}
	}
	if size < HEADER_BYTES + SEAL_BYTES || size > MAX_IMAGE_BYTES {return out, .Corrupt}
	hbytes: [HEADER_BYTES]u8
	if _, r := transfer_all_checked(fd, hbytes[:], 0, false, native_transfer); r != .None {return out, r}
	header, decoded := decode_prompt_header(hbytes[:])
	if !decoded {return out, .Corrupt}
	if header != expected {return out, .Identity_Mismatch}
	seal: [SEAL_BYTES]u8
	if _, r := transfer_all_checked(fd, seal[:], size - SEAL_BYTES, false, native_transfer); r != .None {return out, r}
	revision, sealed, good := decode_prompt_seal(seal[:], size)
	if !good {return out, .Corrupt}
	chain, started := prompt_chain_start(header, anchor)
	if !started {return out, .Invalid}
	current, scratch: ^rs.Workspace
	if replay != nil {
		current, scratch = replay.a, replay.b
		if !rs.create(current, replay.plan, header) {return out, .Invalid}
	}
	frame: [PROMPT_FRAME_BYTES]u8
	text: [fc.MAX_TEXT_BYTES]u8
	defer mem.zero_explicit(raw_data(text[:]), len(text))
	terminal: rs.Terminal
	for rev in u64(2) ..= revision {
		offset := u64(HEADER_BYTES) + (rev - 2) * PROMPT_FRAME_BYTES
		if _, r := transfer_all_checked(fd, frame[:], offset, false, native_transfer); r != .None {return out, r}
		digest, framed := verify_prompt_frame(frame[:], chain.journal)
		if !framed {return out, .Corrupt}
		record, body_ok := read_prompt_record_body(frame[PROMPT_ENVELOPE_BYTES:PROMPT_ENVELOPE_BYTES + PROMPT_BODY_BYTES])
		receipt, receipt_ok := prompt_receipt_decode(frame[PROMPT_ENVELOPE_BYTES + PROMPT_BODY_BYTES:PROMPT_DIGEST_OFFSET])
		if !body_ok || !receipt_ok || record.identity != header.identity || record.expected != rev - 1 ||
		   record.revision != rev || terminal.cause != .None ||
		   !canonical_prompt_record_slots(record, header, rev) {return out, .Corrupt}
		if record.terminal.cause != .None {
			if !canonical_terminal(record.terminal, header, rev) {return out, .Corrupt}
			terminal = record.terminal
		}
		prior_chain := chain
		if prompt_chain_accept(&chain, record, receipt, digest) != .None {return out, .Corrupt}
		if replay == nil {continue}
		payload: []u8
		if record.event.op == .Complete && record.event.outcome == .Success &&
		   fc.plan_node_kind(replay.plan, record.event.key.ticket.step) == .Agent {
			if record.closed_count != 1 || record.closed[0].ticket != record.event.key.ticket ||
			   record.closed[0].attempt != record.event.key.attempt || record.closed[0].disposition != .Success ||
			   record.closed[0].output.size > len(text) {return out, .Corrupt}
			if replay.reader == nil {return out, .Missing_Result}
			mem.zero_explicit(raw_data(text[:]), len(text))
			n, status := replay.reader(replay.rctx, record.event.key, record.closed[0].output, text[:])
			if status != .None {return out, status}
			if n < 0 || n > len(text) || n != int(record.closed[0].output.size) {return out, .Bad_Result}
			payload = text[:n]
			if !fc.text_valid(payload) || hash_bytes(payload) != record.closed[0].output.hash {return out, .Bad_Result}
		}
		if !rs.apply_record(current, replay.plan, record, payload, scratch) {return out, .Corrupt}
		if replay.observe != nil {
			if r := replay.observe(replay.octx, current, scratch, &record, &receipt, &prior_chain); r != .None {
				return out, r
			}
		}
		current, scratch = scratch, current
	}
	if chain.journal != sealed {return out, .Corrupt}
	if replay != nil {
		mem.zero_explicit(scratch, size_of(rs.Workspace))
		out.head = current
	}
	out.chain = chain
	out.summary = {identity = header.identity, revision = revision, digest = chain.journal, terminal = terminal}
	return out, .None
}

// Write one complete sealed image into the empty pending file and sync it.
@(private)
prompt_sync_pending :: proc(dir, fd: i32, device: u64, uid: u32, header: rs.Header, anchor: Prompt_Anchor, expected: Summary, sync: Sync_Fn) -> Reason {
	if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
	before, ok := fd_metadata(fd)
	if !ok {return .IO}
	if r := (sync != nil ? sync(fd) : native_pre_sync(fd)); r != .None {return r}
	if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
	after, found := fd_metadata(fd)
	if !found || !same_inode(before, after) || before.size != after.size {return .Ownership_Lost}
	walked, reason := prompt_walk(fd, after.size, header, anchor)
	if reason != .None {return reason}
	if walked.summary != expected {return .Corrupt}
	return .None
}

// Validate, sync and rename the pending image. A failure after rename is
// indeterminate: the owner is poisoned and the caller must reopen.
@(private)
prompt_select :: proc(owner: ^Owner, token, id: u64, dir, fd: i32, select_fn: Select_Fn, cancel: Cancel_Check, cancel_ctx: rawptr) -> (phase: Phase, reason: Reason) {
	phase = .Select
	pinned, pin_reason := reopen_pending(dir)
	if pin_reason != .None {return .Sync, pin_reason}
	defer posix.close(posix.FD(pinned))
	written, ok := fd_metadata(fd)
	current, found := fd_metadata(pinned)
	name, _ := run_name(id)
	raw: [17]u8
	copy(raw[:16], name[:])
	if r := validate_owner_binding(owner, token); r != .None {
		owner.poisoned = true
		invalidate_cursor(owner)
		return .Sync, r
	}
	if !ok || !found || !same_inode(written, current) || written.size != current.size ||
	   !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding(dir, pinned, "pending", .Image, owner.root_device, owner.root_uid) {
		owner.poisoned = true
		invalidate_cursor(owner)
		return .Sync, .Ownership_Lost
	}
	if cancel != nil && cancel(cancel_ctx) {return .Select, .Cancelled}
	selected := select_fn != nil ? select_fn(dir, pinned) : native_select(dir, pinned)
	if selected != .None {
		owner.poisoned = true
		invalidate_cursor(owner)
		return .Select, .Unknown_Commit
	}
	return .Acknowledge, .None
}

// Create reserves the ID permanently. Only an explicit version 3 header with a
// sealed anchor is admitted.
create_prompt :: proc(owner: ^Owner, token: u64, header: rs.Header, binding: Binding, anchor: Prompt_Anchor, out: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, stamp: Stamp) {
	return create_prompt_internal(owner, token, header, binding, anchor, out, cancel, cancel_ctx, nil, nil)
}

@(private)
create_prompt_internal :: proc(owner: ^Owner, token: u64, header: rs.Header, binding: Binding, anchor: Prompt_Anchor, out: ^rs.Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, select_fn: Select_Fn, sync_fn: Sync_Fn) -> (result: Commit_Result, stamp: Stamp) {
	result.status.phase = .Validate
	active: ^rs.Workspace
	if owner != nil {active = owner.workspace}
	defer if result.status.reason != .None && out != nil && out != active {
		mem.zero_explicit(out, size_of(rs.Workspace))
		stamp = {}
	}
	if r := validate_owner_binding(owner, token); r != .None {result.status.reason = r; return}
	if out != nil && out == active {result.status.reason = .Invalid; return}
	invalidate_cursor(owner)
	encoded, valid := encode_prompt_header(header)
	if !valid || out == nil || binding.plan == nil || binding.identity != header.identity {
		result.status.reason = .Invalid
		return
	}
	if _, anchored := prompt_chain_start(header, anchor); !anchored {result.status.reason = .Invalid; return}
	if owner.cursor == max(u64) {result.status.reason = .Limit; return}
	if !rs.create(out, binding.plan, header) {result.status.reason = .Invalid; return}
	dir, reserved := reserve_directory(owner, token, header.identity.run_id)
	if reserved.reason != .None {result.status = reserved; return}
	defer posix.close(posix.FD(dir))
	result.status.phase = .Stage
	fd, created := create_pending(dir, owner.root_device, owner.root_uid)
	if created != .None {result.status.reason = created; return}
	defer posix.close(posix.FD(fd))
	summary := Summary{identity = header.identity, revision = 1}
	copy(summary.digest[:], encoded[112:144])
	seal, sealed := encode_seal(1, summary.digest)
	if !sealed {result.status.reason = .Invalid; return}
	if _, good := transfer_all(fd, encoded[:], 0, true, native_transfer); !good {result.status.reason = .IO; return}
	if _, good := transfer_all(fd, seal[:], HEADER_BYTES, true, native_transfer); !good {result.status.reason = .IO; return}
	result.revision, result.digest = summary.revision, summary.digest
	result.status.phase = .Sync
	if r := prompt_sync_pending(dir, fd, owner.root_device, owner.root_uid, header, anchor, summary, sync_fn); r != .None {
		if r == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = r
		return
	}
	existing: posix.stat_t
	if posix.fstatat(posix.FD(dir), "journal", &existing, {.SYMLINK_NOFOLLOW}) == .OK {result.status.reason = .Stale; return}
	if io_errno()^ != 2 {result.status.reason = .IO; return}
	phase, reason := prompt_select(owner, token, header.identity.run_id, dir, fd, select_fn, cancel, cancel_ctx)
	result.status.phase = phase
	if reason != .None {result.status.reason = reason; return}
	installed, install_reason := install_cursor(owner, token, i32(posix.getpid()), out, summary)
	if install_reason != .None {
		owner.poisoned = true
		invalidate_cursor(owner)
		result.status.reason = .Unknown_Commit
		return
	}
	stamp = installed
	owner.plan = binding.plan
	owner.recovery_required = false
	result.status.revision = summary.revision
	return
}

// A reopened run may only close itself. These records issue nothing.
@(private)
prompt_safety_record :: proc(record: rs.Record) -> bool {
	return record.terminal.cause != .None && record.issued_count == 0 &&
	       (record.event.op == .Stop || record.event.op == .Poll)
}

// Publish exactly the transition recomputed from the live cursor, paired with
// one receipt. The links of the supplied receipt are overwritten by the store.
append_prompt :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, anchor: Prompt_Anchor, sample: rs.Sample, command: rs.Command, record: rs.Record, receipt: Prompt_Receipt, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
	return append_prompt_internal(owner, token, stamp, current, binding, anchor, sample, command, record, receipt, reader, ctx, scratch, cancel, cancel_ctx, nil, nil)
}

@(private)
append_prompt_internal :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, anchor: Prompt_Anchor, sample: rs.Sample, command: rs.Command, record: rs.Record, receipt: Prompt_Receipt, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, select_fn: Select_Fn, sync_fn: Sync_Fn) -> (result: Commit_Result, successor: Stamp) {
	result.status.phase = .Validate
	active: ^rs.Workspace
	if owner != nil {active = owner.workspace}
	defer if result.status.reason != .None {
		successor = {}
		if scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Workspace))}
	}
	if r := validate_owner_binding(owner, token); r != .None {result.status.reason = r; return}
	if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
	if binding.plan == nil || binding.plan != owner.plan {result.status.reason = .Invalid; return}
	if owner.cursor == max(u64) {result.status.reason = .Limit; return}
	// After a reopen only a closing record or the one explicit repair of a parked
	// ticket may follow. A dispatch from the rebuilt history is never admitted.
	if owner.recovery_required && !prompt_safety_record(record) && record.event.op != .Prompt_Retry {
		result.status.reason = .Invalid
		return
	}
	id := stamp.identity.run_id
	dir, opened := open_run_directory(owner, token, id)
	if opened.reason != .None {result.status = opened; return}
	defer posix.close(posix.FD(dir))
	source, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid)
	if image_reason != .None {result.status.reason = image_reason; return}
	defer posix.close(posix.FD(source))
	meta, ok := fd_metadata(source)
	if !ok {result.status.reason = .IO; return}
	walked, walk_reason := prompt_walk(source, meta.size, current.header, anchor)
	if walk_reason != .None {result.status.reason = walk_reason; return}
	if r := sync_selected(source, dir); r != .None {result.status.reason = r; return}
	if r := compare_head(stamp, walked.summary); r != .None {result.status.reason = r; return}
	if walked.summary.terminal.cause != .None {result.status.reason = .Frozen; return}
	if walked.summary.revision >= PROMPT_MAX_REVISION {result.status.reason = .Limit; return}
	if r := validate_append_transition(current, binding, sample, command, record, reader, ctx, scratch); r != .None {
		result.status.reason = r
		return
	}
	if !canonical_prompt_record_slots(record, current.header, record.revision) {result.status.reason = .Invalid; return}
	linked := receipt
	linked.identity = record.identity
	linked.revision = record.revision
	linked.journal_previous = walked.chain.journal
	linked.receipt_previous = walked.chain.receipt
	linked.record = prompt_record_digest(record)
	frame, digest := encode_prompt_frame(write_record_body(record), linked, walked.summary.digest)
	next := walked.chain
	if linked.scheduler_used != (linked.kind == .Repair ? u64(current.scheduler.used) : 0) ||
	   prompt_chain_accept(&next, record, linked, digest) != .None {result.status.reason = .Invalid; return}
	if r := cleanup_pending(dir, source, owner.root_device, owner.root_uid, owner, token, id, true); r != .None {
		result.status.reason = r
		return
	}
	result.status.phase = .Stage
	fd, created := create_pending(dir, owner.root_device, owner.root_uid)
	if created != .None {result.status.reason = created; return}
	defer posix.close(posix.FD(fd))
	// Copy the verified header and prefix, then the new frame and seal.
	prefix := u64(HEADER_BYTES) + (walked.summary.revision - 1) * PROMPT_FRAME_BYTES
	chunk: [PROMPT_FRAME_BYTES]u8
	offset := u64(0)
	for offset < prefix {
		width: int = offset == 0 ? HEADER_BYTES : PROMPT_FRAME_BYTES
		if cancel != nil && cancel(cancel_ctx) {result.status.reason = .Cancelled; return}
		if _, r := transfer_all_checked(source, chunk[:width], offset, false, native_transfer); r != .None {
			result.status.reason = r
			return
		}
		if _, good := transfer_all(fd, chunk[:width], offset, true, native_transfer); !good {result.status.reason = .IO; return}
		offset += u64(width)
	}
	summary := Summary{identity = stamp.identity, revision = record.revision, digest = digest, terminal = record.terminal}
	seal, sealed := encode_seal(record.revision, digest)
	if !sealed {result.status.reason = .Invalid; return}
	if _, good := transfer_all(fd, frame[:], prefix, true, native_transfer); !good {result.status.reason = .IO; return}
	if _, good := transfer_all(fd, seal[:], prefix + PROMPT_FRAME_BYTES, true, native_transfer); !good {
		result.status.reason = .IO
		return
	}
	result.revision, result.digest = summary.revision, summary.digest
	result.status.phase = .Sync
	if r := prompt_sync_pending(dir, fd, owner.root_device, owner.root_uid, current.header, anchor, summary, sync_fn); r != .None {
		if r == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = r
		return
	}
	if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) ||
	   !private_named_binding(dir, source, "journal", .Image, owner.root_device, owner.root_uid) {
		owner.poisoned = true
		invalidate_cursor(owner)
		result.status.reason = .Ownership_Lost
		return
	}
	phase, reason := prompt_select(owner, token, id, dir, fd, select_fn, cancel, cancel_ctx)
	result.status.phase = phase
	if reason != .None {result.status.reason = reason; return}
	// The process that acknowledges a reservation may dispatch it.
	fenced := owner.recovery_required && record.event.op != .Prompt_Retry
	installed, install_reason := install_cursor(owner, token, i32(posix.getpid()), scratch, summary)
	if install_reason != .None {
		owner.poisoned = true
		invalidate_cursor(owner)
		result.status.reason = .Unknown_Commit
		return
	}
	successor = installed
	owner.plan = binding.plan
	owner.recovery_required = fenced
	result.status.revision = summary.revision
	return
}

// The live owner still holds the selected history that stamp names. The whole
// frame chain is walked again. Nothing is written.
check_prompt_owner :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, anchor: Prompt_Anchor) -> Reason {
	if r := validate_owner_binding(owner, token); r != .None {return r}
	if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {return .Stale}
	dir, opened := open_run_directory(owner, token, stamp.identity.run_id)
	if opened.reason != .None {return opened.reason}
	defer posix.close(posix.FD(dir))
	source, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid)
	if image_reason != .None {return image_reason}
	defer posix.close(posix.FD(source))
	meta, ok := fd_metadata(source)
	if !ok {return .IO}
	walked, walk_reason := prompt_walk(source, meta.size, current.header, anchor)
	if walk_reason != .None {return walk_reason}
	return compare_head(stamp, walked.summary)
}

// Lock-free replay of one stable committed snapshot. It never writes. On any
// failure both workspaces are wiped and no head is returned.
committed_prompt :: proc(root: i32, expected: rs.Header, plan: ^fc.Plan, anchor: Prompt_Anchor, reader: Result_Reader, rctx: rawptr, observe: Prompt_Observer, octx: rawptr, a, b: ^rs.Workspace) -> (head: ^rs.Workspace, chain: Prompt_Chain, summary: Summary, status: Status) {
	status.phase = .Read
	name, valid := run_name(expected.identity.run_id)
	if root < 0 || !valid || plan == nil || a == nil || b == nil || a == b {status.reason = .Invalid; return}
	defer if status.reason != .None {
		head = nil
		chain = {}
		summary = {}
		mem.zero_explicit(a, size_of(rs.Workspace))
		mem.zero_explicit(b, size_of(rs.Workspace))
	}
	uid := u32(posix.geteuid())
	meta, ok := fd_metadata(root)
	if !ok {status.reason = .IO; return}
	if !private_metadata(meta, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Policy; return}
	local, fs_ok := statfs_local(root)
	if !fs_ok {status.reason = .IO; return}
	if !local {status.reason = .Unsupported; return}
	raw: [17]u8
	copy(raw[:16], name[:])
	path := cstring(&raw[0])
	dir := posix.openat(posix.FD(root), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if dir < 0 {
		status.reason = io_errno()^ == 2 ? .Missing : .IO
		return
	}
	defer posix.close(dir)
	if r := named_binding_reason(root, i32(dir), path, .Directory, meta.device, uid); r != .None {status.reason = r; return}
	fd, image_reason := open_selected_image(i32(dir), meta.device, uid)
	if image_reason != .None {status.reason = image_reason; return}
	defer posix.close(posix.FD(fd))
	before, found := fd_metadata(fd)
	if !found {status.reason = .IO; return}
	status.phase = .Validate
	replay := Prompt_Replay{plan = plan, a = a, b = b, reader = reader, rctx = rctx, observe = observe, octx = octx}
	walked, reason := prompt_walk(fd, before.size, expected, anchor, &replay)
	if reason != .None {status.reason = reason; return}
	// The snapshot must still be the selected image after replay.
	if !private_named_binding(root, i32(dir), path, .Directory, meta.device, uid) ||
	   !private_named_binding_size(i32(dir), fd, "journal", .Image, meta.device, uid, before.size) {
		status.reason = .Ownership_Lost
		return
	}
	head, chain, summary = walked.head, walked.chain, walked.summary
	status.revision = summary.revision
	return
}

// Verified reopen under the owner. The cursor is fenced: it admits only a
// safety record that closes the run or the one repair of a parked ticket. A
// committed reservation stays spent and blocked.
reopen_prompt :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding, anchor: Prompt_Anchor, reader: Result_Reader, rctx: rawptr, observe: Prompt_Observer, octx: rawptr, a, b: ^rs.Workspace) -> (head: ^rs.Workspace, chain: Prompt_Chain, summary: Summary, stamp: Stamp, status: Status) {
	status.phase = .Read
	if r := validate_owner_binding(owner, token); r != .None {status.reason = r; return}
	invalidate_cursor(owner)
	if binding.plan == nil || binding.identity != expected.identity {status.reason = .Invalid; return}
	dir, opened := open_run_directory(owner, token, expected.identity.run_id)
	if opened.reason != .None {status = opened; return}
	defer posix.close(posix.FD(dir))
	fd, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid)
	if image_reason != .None {status.reason = image_reason; return}
	defer posix.close(posix.FD(fd))
	// The selected image and its directory entry must be durable before use.
	if r := sync_selected(fd, dir); r != .None {status.phase = .Sync; status.reason = r; return}
	head, chain, summary, status = committed_prompt(owner.root_fd, expected, binding.plan, anchor, reader, rctx, observe, octx, a, b)
	if status.reason != .None {return}
	installed, install_reason := install_cursor(owner, token, i32(posix.getpid()), head, summary)
	if install_reason != .None {
		head, chain, summary = nil, {}, {}
		status.reason = install_reason
		return
	}
	stamp = installed
	owner.plan = binding.plan
	owner.recovery_required = true
	status.phase = .Acknowledge
	return
}
