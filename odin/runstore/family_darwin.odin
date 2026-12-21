package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Write and reread the revision one family candidate through the pinned
// descriptor. The caller created an empty exclusive private file and verifies
// its size, binding and durability before publishing. No authority is granted.
@(private)
family_stage_initial :: proc(fd: i32, header: Family_Image_Header) -> (summary: Summary, reason: Reason) {
	if fd < 0 {return {}, .Invalid}
	bytes, ok := encode_family_header(header)
	if !ok {return {}, .Invalid}
	digest: Digest
	copy(digest[:], bytes[256:288])
	seal, valid := encode_family_seal(1, digest)
	if !valid {return {}, .Invalid}
	if _, written := transfer_all(fd, bytes[:], 0, true, native_transfer); !written {return {}, .IO}
	if _, written := transfer_all(fd, seal[:], FAMILY_HEADER_BYTES, true, native_transfer); !written {return {}, .IO}
	read_header: [FAMILY_HEADER_BYTES]u8
	read_seal: [SEAL_BYTES]u8
	if _, got := transfer_all_checked(fd, read_header[:], 0, false, native_transfer); got != .None {return {}, got}
	if _, got := transfer_all_checked(fd, read_seal[:], FAMILY_HEADER_BYTES, false, native_transfer); got != .None {return {}, got}
	if read_header != bytes || read_seal != seal {return {}, .Corrupt}
	return {identity = header.family.root.identity, revision = 1, digest = digest}, .None
}

// Copy a pinned family image into an empty candidate, omit its seal and add one
// record. The copy pass folds every frame again, then the new record joins the
// same fold. The caller already proved the semantics through replay.
@(private)
family_stage_append :: proc(source, candidate: i32, source_size: u64, expected: Summary, record: rs.Family_Record, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (Summary, Reason) {
	if source < 0 || candidate < 0 || source == candidate || expected.revision == 0 {return {}, .Invalid}
	want_size, size_valid := family_image_size(expected.revision)
	if !size_valid || source_size != want_size {return {}, .Corrupt}
	if selected_terminal(expected) {return {}, .Frozen}
	if expected.revision >= rs.MAX_REVISION {return {}, .Limit}
	hbytes: [FAMILY_HEADER_BYTES]u8
	if _, got := transfer_all_checked(source, hbytes[:], 0, false, native_transfer); got != .None {return {}, got}
	header, header_reason := decode_family_header(hbytes[:])
	if header_reason != .None {return {}, header_reason}
	if header.family.root.identity != expected.identity {return {}, .Corrupt}
	if record.identity != expected.identity || record.expected != expected.revision || record.revision != expected.revision+1 {return {}, .Invalid}
	if _, written := transfer_all(candidate, hbytes[:], 0, true, native_transfer); !written {return {}, .IO}
	running: Digest
	copy(running[:], hbytes[256:288])
	fold := family_fold_start()
	frame_buf: [FAMILY_FRAME_BYTES]u8
	for rev in u64(2)..=expected.revision {
		if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
		offset := u64(FAMILY_HEADER_BYTES)+(rev-2)*FAMILY_FRAME_BYTES
		if _, got := transfer_all_checked(source, frame_buf[:], offset, false, native_transfer); got != .None {return {}, got}
		next, good := verify_family_frame_envelope(frame_buf[:], running)
		if !good {return {}, .Corrupt}
		prior, decoded := read_family_body(frame_buf[14:14+FAMILY_BODY_BYTES])
		if !decoded || !family_fold_record(&fold, header.family, prior, rev) {return {}, .Corrupt}
		if _, written := transfer_all(candidate, frame_buf[:], offset, true, native_transfer); !written {return {}, .IO}
		running = next
	}
	if running != expected.digest {return {}, .Corrupt}
	if fold.done {return {}, .Frozen}
	if !family_fold_record(&fold, header.family, record, record.revision) {return {}, .Invalid}
	if record.revision == rs.MAX_REVISION && !fold.done {return {}, .Invalid}
	body := write_family_body(record)
	frame, digest, framed := encode_family_frame(body[:], expected.digest)
	if !framed {return {}, .Invalid}
	seal, sealed := encode_family_seal(record.revision, digest)
	if !sealed {return {}, .Invalid}
	prefix := u64(FAMILY_HEADER_BYTES)+(expected.revision-1)*FAMILY_FRAME_BYTES
	if _, written := transfer_all(candidate, frame[:], prefix, true, native_transfer); !written {return {}, .IO}
	if _, written := transfer_all(candidate, seal[:], prefix+FAMILY_FRAME_BYTES, true, native_transfer); !written {return {}, .IO}
	return {identity = expected.identity, revision = record.revision, digest = digest, terminal = fold.terminal}, .None
}

// Flush the candidate then validate the complete synced family image once.
@(private)
family_prepare_pending :: proc(dir, fd: i32, device: u64, uid: u32, expected_header: Family_Image_Header, expected: Summary, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, sync: Sync_Fn = nil) -> Reason {
	if !private_named_binding(dir, fd, "pending", .Family_Image, device, uid) {return .Ownership_Lost}
	before, ok := fd_metadata(fd)
	if !ok {return .IO}
	if synced := (sync != nil ? sync(fd) : native_pre_sync(fd)); synced != .None {return synced}
	if !private_named_binding(dir, fd, "pending", .Family_Image, device, uid) {return .Ownership_Lost}
	after, found := fd_metadata(fd)
	if !found || !same_inode(before, after) || before.size != after.size {return .Ownership_Lost}
	header, head, valid := validate_family_stream(fd, after.size, 0, nil, 0, nil, nil, cancel, cancel_ctx)
	if valid != .None {return valid}
	if header != expected_header || head.summary != expected {return .Corrupt}
	return .None
}

// Exact family decision for the command, then the independent replay of the
// record. Both must agree before any byte is staged. A rejected check leaves
// the live head untouched and the scratch zeroed by the caller.
@(private)
validate_family_transition :: proc(current: ^rs.Family_Workspace, plans: Family_Plans, sample: rs.Sample, command: rs.Family_Command, record: rs.Family_Record, scratch: ^rs.Family_Workspace) -> Reason {
	if current == nil || scratch == nil || current == scratch || current.revision == 0 {return .Invalid}
	if !family_plans_match(plans, current.header) {return .Invalid}
	identity := current.header.root.identity
	if record.identity != identity {return .Identity_Mismatch}
	if record.expected != current.revision {return .Stale}
	if current.parent.terminal.cause != .None {return .Frozen}
	if current.revision >= rs.MAX_REVISION {return .Limit}
	decision := rs.family_prepare(current, plans.parent, plans.child, identity, current.revision, sample, command, scratch)
	if decision.status != .Prepared || decision.record != record {return .Invalid}
	if !rs.family_apply(current, plans.parent, plans.child, record, scratch) {return .Invalid}
	return .None
}

// Create reserves the ID permanently before selecting the first sealed image.
// Any failure after the rename is indeterminate and revokes owner and cursor.
// The caller supplies a header whose pins match the owner's store directory.
create_family :: proc(owner: ^Owner, token: u64, header: Family_Image_Header, plans: Family_Plans, out: ^rs.Family_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, stamp: Stamp) {
	return create_family_internal(owner, token, header, plans, out, cancel, cancel_ctx)
}

@(private)
create_family_internal :: proc(owner: ^Owner, token: u64, header: Family_Image_Header, plans: Family_Plans, out: ^rs.Family_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, select_fn: Select_Fn = nil, sync_fn: Sync_Fn = nil) -> (result: Commit_Result, stamp: Stamp) {
	result.status.phase = .Validate
	live: ^rs.Workspace
	if owner != nil {live = owner.workspace}
	defer if result.status.reason != .None && out != nil && &out.parent != live {
		mem.zero_explicit(out, size_of(rs.Family_Workspace))
		stamp = {}
	}
	if bound := validate_owner_binding(owner, token); bound != .None {result.status.reason = bound; return}
	if out != nil && &out.parent == live {result.status.reason = .Invalid; return}
	invalidate_cursor(owner)
	if out == nil || !family_image_header_valid(header) || !family_plans_match(plans, header.family) || !family_pins_match_owner(owner, header.pins) {
		result.status.reason = .Invalid; return
	}
	if owner.cursor == max(u64) {result.status.reason = .Limit; return}
	if !rs.family_create(out, plans.parent, plans.child, header.family) {result.status.reason = .Invalid; return}
	run_id := header.family.root.identity.run_id
	dir, reserved := reserve_directory(owner, token, run_id)
	if reserved.reason != .None {result.status = reserved; return}
	defer posix.close(posix.FD(dir))
	result.status.phase = .Stage
	fd, created := create_pending(dir, owner.root_device, owner.root_uid)
	if created != .None {result.status.reason = created; return}
	open := true
	defer if open {posix.close(posix.FD(fd))}
	summary, staged := family_stage_initial(fd, header)
	if staged != .None {result.status.reason = staged; return}
	result.revision, result.digest = summary.revision, summary.digest
	result.status.phase = .Sync
	if prepared := family_prepare_pending(dir, fd, owner.root_device, owner.root_uid, header, summary, cancel, cancel_ctx, sync_fn); prepared != .None {
		if prepared == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = prepared; return
	}
	meta, meta_ok := fd_metadata(fd)
	if !meta_ok {result.status.reason = .IO; return}
	closed := posix.close(posix.FD(fd))
	open = false
	if closed != .OK {result.status.reason = .IO; return}
	pinned, pin_reason := reopen_pending(dir)
	if pin_reason != .None {
		if pin_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = pin_reason; return
	}
	defer posix.close(posix.FD(pinned))
	current, found := fd_metadata(i32(pinned))
	name, _ := run_name(run_id)
	raw: [17]u8
	copy(raw[:16], name[:])
	if bound := validate_owner_binding(owner, token); bound != .None {
		owner.poisoned = true; invalidate_cursor(owner); result.status.reason = bound; return
	}
	if !found || !same_inode(meta, current) || meta.size != current.size ||
	   !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding(dir, i32(pinned), "pending", .Family_Image, owner.root_device, owner.root_uid) {
		owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Ownership_Lost; return
	}
	journal_absent := false
	for attempt in 0..=16 {
		js: posix.stat_t
		if posix.fstatat(posix.FD(dir), "journal", &js, {.SYMLINK_NOFOLLOW}) == .OK {result.status.reason = .Stale; return}
		err := io_errno()^
		if err == 2 {journal_absent = true; break}
		if err != 4 || attempt == 16 {result.status.reason = .IO; return}
	}
	if !journal_absent {result.status.reason = .IO; return}
	if cancel != nil && cancel(cancel_ctx) {result.status.phase = .Select; result.status.reason = .Cancelled; return}
	result.status.phase = .Select
	selected := select_fn != nil ? select_fn(dir, i32(pinned)) : native_select(dir, i32(pinned))
	if selected != .None {
		owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
	}
	result.status.phase = .Acknowledge
	installed, install_reason := install_family_cursor(owner, token, i32(posix.getpid()), out, summary)
	if install_reason != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
	stamp = installed
	owner.plan = plans.parent
	owner.recovery_required = false
	result.status.revision = summary.revision
	return
}

// Append publishes only the exact family transition recomputed from the live
// cursor. A reservation, start or publication is durable once this returns
// without error, because the selected rename and both barriers completed. An
// indeterminate selection poisons the owner. Reopen and resolve before use.
append_family :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Family_Workspace, plans: Family_Plans, sample: rs.Sample, command: rs.Family_Command, record: rs.Family_Record, scratch: ^rs.Family_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
	return append_family_internal(owner, token, stamp, current, plans, sample, command, record, scratch, cancel, cancel_ctx)
}

@(private)
append_family_internal :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Family_Workspace, plans: Family_Plans, sample: rs.Sample, command: rs.Family_Command, record: rs.Family_Record, scratch: ^rs.Family_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, select_fn: Select_Fn = nil, sync_fn: Sync_Fn = nil) -> (result: Commit_Result, successor: Stamp) {
	result.status.phase = .Validate
	live: ^rs.Workspace
	if owner != nil {live = owner.workspace}
	defer if result.status.reason != .None {
		successor = {}
		if scratch != nil && scratch != current && &scratch.parent != live {mem.zero_explicit(scratch, size_of(rs.Family_Workspace))}
	}
	if command.event.op == .Recover || command.event.reason == .Exhausted {result.status.reason = .Invalid; return}
	if bound := validate_owner_binding(owner, token); bound != .None {result.status.reason = bound; return}
	if !family_cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
	if scratch == nil || scratch == current || plans.parent == nil || plans.parent != owner.plan || !family_plans_match(plans, current.header) {
		result.status.reason = .Invalid; return
	}
	if owner.cursor == max(u64) {result.status.reason = .Limit; return}
	// An unsettled dispatched job after takeover is ambiguous. Only a stop
	// may follow because the kernel has no family recovery operation.
	if owner.recovery_required && command.op != .Stop {result.status.reason = .Invalid; return}
	run_id := stamp.identity.run_id
	dir, opened := open_run_directory(owner, token, run_id)
	if opened.reason != .None {result.status = opened; return}
	defer if result.status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	defer posix.close(posix.FD(dir))
	source, source_reason := open_selected_image(dir, owner.root_device, owner.root_uid, .Family_Image)
	if source_reason != .None {result.status.reason = source_reason; return}
	defer posix.close(posix.FD(source))
	header, selected, valid := validate_family_selected(dir, source, owner.root_device, owner.root_uid, cancel, cancel_ctx)
	if valid != .None {result.status.reason = valid; return}
	if header.family != current.header || !family_pins_match_owner(owner, header.pins) {result.status.reason = .Identity_Mismatch; return}
	if compared := compare_head(stamp, selected.summary); compared != .None {result.status.reason = compared; return}
	if checked := validate_family_transition(current, plans, sample, command, record, scratch); checked != .None {result.status.reason = checked; return}
	meta, meta_ok := fd_metadata(source)
	if !meta_ok {result.status.reason = .IO; return}
	if cleaned := cleanup_pending(dir, source, owner.root_device, owner.root_uid, owner, token, run_id, true, .Family_Image); cleaned != .None {
		if cleaned == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = cleaned; return
	}
	result.status.phase = .Stage
	fd, created := create_pending(dir, owner.root_device, owner.root_uid)
	if created != .None {result.status.reason = created; return}
	writer_open := true
	defer if writer_open {posix.close(posix.FD(fd))}
	summary, staged := family_stage_append(source, fd, meta.size, selected.summary, record, cancel, cancel_ctx)
	if staged != .None {result.status.reason = staged; return}
	result.revision, result.digest = summary.revision, summary.digest
	result.status.phase = .Sync
	if prepared := family_prepare_pending(dir, fd, owner.root_device, owner.root_uid, header, summary, cancel, cancel_ctx, sync_fn); prepared != .None {
		if prepared == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = prepared; return
	}
	candidate, found := fd_metadata(fd)
	if !found {result.status.reason = .IO; return}
	closed := posix.close(posix.FD(fd))
	writer_open = false
	if closed != .OK {result.status.reason = .IO; return}
	pinned, pin_reason := reopen_pending(dir)
	if pin_reason != .None {
		if pin_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		result.status.reason = pin_reason; return
	}
	defer posix.close(posix.FD(pinned))
	pinned_meta, pinned_ok := fd_metadata(i32(pinned))
	name, _ := run_name(run_id)
	raw: [17]u8
	copy(raw[:16], name[:])
	if bound := validate_owner_binding(owner, token); bound != .None {
		owner.poisoned = true; invalidate_cursor(owner); result.status.reason = bound; return
	}
	if !family_cursor_valid(owner, token, i32(posix.getpid()), stamp, current) || !pinned_ok || !same_inode(candidate, pinned_meta) || candidate.size != pinned_meta.size ||
	   !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding(dir, source, "journal", .Family_Image, owner.root_device, owner.root_uid) ||
	   !private_named_binding(dir, i32(pinned), "pending", .Family_Image, owner.root_device, owner.root_uid) {
		owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Ownership_Lost; return
	}
	// Cancellation is sampled until publication starts. After the rename is
	// attempted the outcome must be determined and never abandoned.
	if cancel != nil && cancel(cancel_ctx) {result.status.phase = .Select; result.status.reason = .Cancelled; return}
	result.status.phase = .Select
	published := select_fn != nil ? select_fn(dir, i32(pinned)) : native_select(dir, i32(pinned))
	if published != .None {
		owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
	}
	result.status.phase = .Acknowledge
	installed, install_reason := install_family_cursor(owner, token, i32(posix.getpid()), scratch, summary)
	if install_reason != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
	successor = installed
	owner.plan = plans.parent
	result.status.revision = summary.revision
	return
}
