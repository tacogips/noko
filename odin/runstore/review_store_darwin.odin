package runstore

import fc "../flowcore"
import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// On disk review journal. It reuses the private run directory, the owner
// lock, the pending file, the atomic rename selection and both volume
// barriers of the ordinary store. There is no side journal. A review image is
// read whole under a hard size bound, every frame is chained and replayed
// through runstate again, and every stored payload and finding set is read back
// by reference on each reopen. Ordinary operations reject a review image as
// corrupt because the magic differs, and these operations reject an ordinary
// image the same way.

// A pinned selected image. The descriptors and the copied bytes belong to the
// caller until review_pin_close.
@(private)
Review_Pin :: struct {
	dir, fd: i32,
	meta: Metadata,
	data: []u8,
	header: rs.Review_Header,
	summary: Review_Summary,
}

@(private)
review_size_ok :: proc "contextless" (size: u64) -> bool {
	least :: u64(REVIEW_HEADER_BYTES + SEAL_BYTES)
	if size < least || size > u64(REVIEW_MAX_IMAGE_BYTES) {return false}
	return (size - least) % REVIEW_FRAME_BYTES == 0
}

// Close the image and then the directory, each once, wipe and free the bytes
// and leave an empty pin. False when a close failed.
@(private)
review_pin_release :: proc(pin: ^Review_Pin, release: Release, release_ctx: rawptr) -> bool {
	released := pin.fd < 0 || release(pin.fd, release_ctx)
	if pin.dir >= 0 && !release(pin.dir, release_ctx) {released = false}
	if pin.data != nil {
		mem.zero_explicit(raw_data(pin.data), len(pin.data))
		delete(pin.data)
	}
	pin^ = {dir = -1, fd = -1}
	return released
}

// For a pin whose observations are already settled: an earlier failure keeps its
// reason and an acknowledged write is never undone by a close.
@(private)
review_pin_close :: proc(pin: ^Review_Pin) {
	_ = review_pin_release(pin, native_release, nil)
}

// Pin the selected image, bound its size before allocating, read it, run the
// reopen barrier and validate the envelope and chain. The caller still has to
// replay the records and confirm the bindings before exposing any head.
@(private)
review_pin_open :: proc(owner: ^Owner, token, run_id: u64, cancel: Cancel_Check, cancel_ctx: rawptr) -> (pin: Review_Pin, status: Status) {
	pin = {dir = -1, fd = -1}
	status.phase = .Read
	dir, opened := open_run_directory(owner, token, run_id)
	if opened.reason != .None {status = opened; return}
	// Acquisitions go into local first. The result stays empty until the whole
	// pin is checked, so a failure never hands out a closed number or freed bytes.
	local := Review_Pin{dir = dir, fd = -1}
	moved := false
	defer if !moved {review_pin_close(&local)}
	fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
	if reason != .None {status.reason = reason; return}
	local.fd = fd
	status.phase = .Validate
	if !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
	before, ok := fd_metadata(fd)
	if !ok {status.reason = .IO; return}
	if !review_size_ok(before.size) {status.reason = .Corrupt; return}
	if cancel != nil && cancel(cancel_ctx) {status.reason = .Cancelled; return}
	data, err := make([]u8, int(before.size))
	if err != nil {status.reason = .IO; return}
	local.data = data
	if _, read := transfer_all_checked(fd, data, 0, false, native_transfer); read != .None {status.reason = read; return}
	if r := sync_selected(fd, dir); r != .None {status.reason = r; return}
	if !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
	after, found := fd_metadata(fd)
	if !found || !same_inode(before, after) || before.size != after.size {status.reason = .Ownership_Lost; return}
	header, summary, valid := validate_review_envelope(data)
	if !valid {status.reason = .Corrupt; return}
	if header.base.identity.run_id != run_id {status.reason = .Identity_Mismatch; return}
	local.meta, local.header, local.summary = after, header, summary
	pin, moved = local, true
	return
}

// Recheck the owner, the directory name and the journal name after all work on
// the pinned bytes. Any change revokes the owner through the caller.
@(private)
review_pin_confirm :: proc(owner: ^Owner, token: u64, pin: ^Review_Pin, run_id: u64) -> Reason {
	if reason := validate_owner_binding(owner, token); reason != .None {return reason}
	name, valid := run_name(run_id)
	if !valid {return .Invalid}
	raw: [17]u8
	copy(raw[:16], name[:])
	if !private_named_binding(owner.root_fd, pin.dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding(pin.dir, pin.fd, "journal", .Image, owner.root_device, owner.root_uid) {return .Ownership_Lost}
	after, found := fd_metadata(pin.fd)
	if !found || !same_inode(pin.meta, after) || pin.meta.size != after.size {return .Ownership_Lost}
	return .None
}

@(private)
review_summary_head :: proc "contextless" (s: Review_Summary) -> Summary {
	return {identity = s.identity, revision = s.revision, digest = s.digest, terminal = s.terminal}
}

@(private)
install_review_cursor :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, head: ^rs.Review_Workspace, identity: rs.Identity, revision: u64, digest: Digest) -> (Stamp, Reason) {
	if !owner_valid(owner, token, pid) {return {}, .Ownership_Lost}
	invalidate_cursor(owner)
	if head == nil || head.header.base.identity != identity || head.revision != revision || revision == 0 {return {}, .Invalid}
	if owner.cursor == max(u64) {return {}, .Limit}
	owner.cursor += 1
	stamp := Stamp{generation = token, cursor = owner.cursor, identity = identity, revision = revision, digest = digest}
	owner.active_stamp = stamp
	owner.review = head
	return stamp, .None
}

@(private)
review_cursor_valid :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, stamp: Stamp, head: ^rs.Review_Workspace) -> bool {
	return owner_valid(owner, token, pid) && head != nil && owner.review == head &&
		stamp == owner.active_stamp && stamp.generation == token && stamp.cursor != 0 &&
		head.header.base.identity == stamp.identity && head.revision == stamp.revision
}

@(private)
review_status_reason :: proc "contextless" (s: rs.Status) -> Reason {
	#partial switch s {
	case .Prepared: return .None
	case .Rejected_Identity: return .Identity_Mismatch
	case .Rejected_Revision, .Stale: return .Stale
	case .Frozen: return .Frozen
	}
	return .Invalid
}

// Read the stored payload and any finding set back by reference for a prepared
// successful completion, with the same check replay makes. A successor whose
// evidence cannot be read back never becomes a committed record.
@(private)
review_check_record :: proc(current: ^rs.Review_Workspace, record: rs.Review_Record, reader: Result_Reader, ctx: rawptr) -> Reason {
	if record.event.op != .Complete || record.event.outcome != .Success {return .None}
	c := new(Review_Replay_Ctx)
	if c == nil {return .IO}
	defer {
		mem.zero_explicit(c, size_of(Review_Replay_Ctx))
		free(c)
	}
	c.reader, c.rctx = reader, ctx
	return review_check_payload(c, current, record)
}

// Flush the candidate, then compare the whole synced file with the intended
// bytes in bounded chunks. The caller keeps the descriptor and the bindings.
@(private)
prepare_review_pending :: proc(dir, fd: i32, device: u64, uid: u32, candidate: []u8, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, sync: Sync_Fn = nil) -> Reason {
	if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
	before, ok := fd_metadata(fd)
	if !ok {return .IO}
	if r := (sync != nil ? sync(fd) : native_pre_sync(fd)); r != .None {return r}
	if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
	after, found := fd_metadata(fd)
	if !found || !same_inode(before, after) || before.size != after.size {return .Ownership_Lost}
	if after.size != u64(len(candidate)) {return .Corrupt}
	chunk: [4096]u8
	for offset := 0; offset < len(candidate); offset += len(chunk) {
		if cancel != nil && cancel(cancel_ctx) {return .Cancelled}
		n := min(len(chunk), len(candidate) - offset)
		if _, r := transfer_all_checked(fd, chunk[:n], u64(offset), false, native_transfer); r != .None {return r}
		for i in 0..<n {
			if chunk[i] != candidate[offset+i] {return .Corrupt}
		}
	}
	return .None
}

// Stage the candidate in the private pending file, synchronize and verify it,
// recheck every binding and select it by rename. A negative source means the
// first image and requires an absent journal. Any ambiguity from the rename on
// poisons the owner, and the caller learns Unknown_Commit.
@(private)
review_publish :: proc(owner: ^Owner, token: u64, dir, source: i32, run_id: u64, candidate: []u8, cancel: Cancel_Check, cancel_ctx: rawptr, select_fn: Select_Fn, sync_fn: Sync_Fn) -> (status: Status) {
	revoke :: proc "contextless" (owner: ^Owner) {
		owner.poisoned = true
		invalidate_cursor(owner)
	}
	status.phase = .Stage
	fd, created := create_pending(dir, owner.root_device, owner.root_uid)
	if created != .None {status.reason = created; return}
	writer_open := true
	defer if writer_open {_ = owner_close_fd(owner, fd)}
	if _, written := transfer_all(fd, candidate, 0, true, native_transfer); !written {status.reason = .IO; return}
	status.phase = .Sync
	if reason := prepare_review_pending(dir, fd, owner.root_device, owner.root_uid, candidate, cancel, cancel_ctx, sync_fn); reason != .None {
		if reason == .Ownership_Lost {revoke(owner)}
		status.reason = reason; return
	}
	staged, staged_ok := fd_metadata(fd)
	if !staged_ok {status.reason = .IO; return}
	written := owner_close_fd(owner, fd)
	writer_open = false
	if !written {status.reason = .IO; return}
	pinned, pin_reason := reopen_pending(dir)
	if pin_reason != .None {
		if pin_reason == .Ownership_Lost {revoke(owner)}
		status.reason = pin_reason; return
	}
	defer owner_release_fd(owner, pinned)
	current, found := fd_metadata(i32(pinned))
	name, name_ok := run_name(run_id)
	if !name_ok {status.reason = .Invalid; return}
	raw: [17]u8
	copy(raw[:16], name[:])
	if reason := validate_owner_binding(owner, token); reason != .None {revoke(owner); status.reason = reason; return}
	if !found || !same_inode(staged, current) || staged.size != current.size ||
	   !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   (source >= 0 && !private_named_binding(dir, source, "journal", .Image, owner.root_device, owner.root_uid)) ||
	   !private_named_binding(dir, i32(pinned), "pending", .Image, owner.root_device, owner.root_uid) {
		revoke(owner); status.reason = .Ownership_Lost; return
	}
	if source < 0 {
		absent := false
		for attempt in 0..=16 {
			js: posix.stat_t
			if sys_lstatat(posix.FD(dir), "journal", &js) == .OK {status.reason = .Stale; return}
			err := io_errno()^
			if err == 2 {absent = true; break}
			if err != 4 || attempt == 16 {status.reason = .IO; return}
		}
		if !absent {status.reason = .IO; return}
	}
	// Cancellation is sampled until publication starts. After the rename is
	// attempted the outcome must be determined, never abandoned.
	if cancel != nil && cancel(cancel_ctx) {status.phase = .Select; status.reason = .Cancelled; return}
	status.phase = .Select
	select_reason := select_fn != nil ? select_fn(dir, i32(pinned)) : native_select(dir, i32(pinned))
	if select_reason != .None {revoke(owner); status.reason = .Unknown_Commit; return}
	status.phase = .Acknowledge
	return
}

// Create the review journal. The ID is reserved permanently before the first
// sealed image is selected. A failure after the rename is indeterminate and
// revokes the owner, and the caller resolves it after reopening.
review_create :: proc(owner: ^Owner, token: u64, header: rs.Review_Header, plan: ^fc.Plan, out: ^rs.Review_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, stamp: Stamp) {
	return review_create_internal(owner, token, header, plan, out, cancel, cancel_ctx)
}

@(private)
review_create_internal :: proc(owner: ^Owner, token: u64, header: rs.Review_Header, plan: ^fc.Plan, out: ^rs.Review_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, select_fn: Select_Fn = nil, sync_fn: Sync_Fn = nil) -> (result: Commit_Result, stamp: Stamp) {
	result.status.phase = .Validate
	active: ^rs.Review_Workspace
	if owner != nil {active = owner.review}
	defer if result.status.reason != .None && out != nil && out != active {mem.zero_explicit(out, size_of(rs.Review_Workspace))}
	if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
	if out != nil && out == active {result.status.reason = .Invalid; return}
	invalidate_cursor(owner)
	if out == nil || plan == nil {result.status.reason = .Invalid; return}
	if owner.cursor == max(u64) {result.status.reason = .Limit; return}
	if !rs.review_create(out, plan, header) {result.status.reason = .Invalid; return}
	image, built := encode_review_image(header, nil)
	if !built {result.status.reason = .Invalid; return}
	defer {
		mem.zero_explicit(raw_data(image), len(image))
		delete(image)
	}
	digest: Digest
	copy(digest[:], image[184:216])
	run_id := header.base.identity.run_id
	dir, reserved := reserve_directory(owner, token, run_id)
	if reserved.reason != .None {result.status = reserved; return}
	defer owner_release_fd(owner, dir)
	result.revision, result.digest = 1, digest
	result.status = review_publish(owner, token, dir, -1, run_id, image, cancel, cancel_ctx, select_fn, sync_fn)
	if result.status.reason != .None {return}
	installed, reason := install_review_cursor(owner, token, i32(posix.getpid()), out, header.base.identity, 1, digest)
	if reason != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
	stamp = installed
	owner.plan = plan
	owner.recovery_required = false
	owner.review_claimed = false
	result.status.revision = 1
	return
}

// Open the selected review journal for exactly the expected binding. The
// header, role steps, contract digest, limits and workspace identity must all
// match, every chained record is replayed again and every stored payload and
// finding set is read back by reference. A non terminal head requires recovery
// before further work, and a terminal head is observational. The pin is closed
// before a cursor is installed.
review_open :: proc(owner: ^Owner, token: u64, expected: rs.Review_Header, plan: ^fc.Plan, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Review_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Review_Workspace, stamp: Stamp, status: Status) {
	return review_open_through(owner, token, expected, plan, reader, ctx, a, b, cancel, cancel_ctx, native_release, nil)
}

@(private)
review_open_through :: proc(owner: ^Owner, token: u64, expected: rs.Review_Header, plan: ^fc.Plan, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Review_Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (head: ^rs.Review_Workspace, stamp: Stamp, status: Status) {
	status.phase = .Read
	active: ^rs.Review_Workspace
	if owner != nil {active = owner.review}
	retired := false
	defer if status.reason != .None {
		if a != nil && (retired || a != active) {mem.zero_explicit(a, size_of(rs.Review_Workspace))}
		if b != nil && b != a && (retired || b != active) {mem.zero_explicit(b, size_of(rs.Review_Workspace))}
	}
	if reason := validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
	invalidate_cursor(owner)
	retired = true
	if a == nil || b == nil || a == b || plan == nil {status.reason = .Invalid; return}
	defer if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	run_id := expected.base.identity.run_id
	pin, pinned := review_pin_open(owner, token, run_id, cancel, cancel_ctx)
	if pinned.reason != .None {status = pinned; return}
	candidate, summary, phase, reason := review_open_pinned(owner, token, &pin, expected, plan, reader, ctx, a, b, cancel, cancel_ctx)
	if !review_pin_release(&pin, release, release_ctx) && reason == .None {reason = .IO}
	status.phase = phase
	if reason != .None {status.reason = reason; return}
	installed, install_reason := install_review_cursor(owner, token, i32(posix.getpid()), candidate, summary.identity, summary.revision, summary.digest)
	if install_reason != .None {status.reason = install_reason; return}
	owner.plan = plan
	owner.recovery_required = candidate.terminal.cause == .None
	owner.review_claimed = false
	head, stamp = candidate, installed
	status.revision = summary.revision
	return
}

// Everything review_open observes while the image is pinned. The caller closes
// the pin and only then publishes what this returns.
@(private = "file")
review_open_pinned :: proc(owner: ^Owner, token: u64, pin: ^Review_Pin, expected: rs.Review_Header, plan: ^fc.Plan, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Review_Workspace, cancel: Cancel_Check, cancel_ctx: rawptr) -> (candidate: ^rs.Review_Workspace, summary: Review_Summary, phase: Phase, reason: Reason) {
	if pin.header != expected {return nil, {}, .Read, .Identity_Mismatch}
	if owner.cursor == max(u64) {return nil, {}, .Read, .Limit}
	replayed_head, replayed_summary, replayed := review_replay_image(pin.data, expected, plan, reader, ctx, a, b)
	if replayed != .None {return nil, {}, .Validate, replayed}
	if replayed_summary != pin.summary {return nil, {}, .Validate, .Corrupt}
	if r := review_pin_confirm(owner, token, pin, expected.base.identity.run_id); r != .None {return nil, {}, .Validate, r}
	if cancel != nil && cancel(cancel_ctx) {return nil, {}, .Validate, .Cancelled}
	return replayed_head, replayed_summary, .Validate, .None
}

// Structural metadata of a review journal. It never grants a cursor.
review_inspect :: proc(owner: ^Owner, token, run_id: u64, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (summary: Review_Summary, status: Status) {
	return review_inspect_through(owner, token, run_id, 0, {}, cancel, cancel_ctx, native_release, nil)
}

// Structural metadata plus a check that an earlier revision carries the given
// chain value. A zero revision checks nothing. It never grants a cursor.
review_inspect_at :: proc(owner: ^Owner, token, run_id, revision: u64, digest: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (summary: Review_Summary, status: Status) {
	return review_inspect_through(owner, token, run_id, revision, digest, cancel, cancel_ctx, native_release, nil)
}

@(private)
review_inspect_through :: proc(owner: ^Owner, token, run_id, revision: u64, digest: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (summary: Review_Summary, status: Status) {
	status.phase = .Read
	// A caller with a stale generation never revokes the owner it does not hold.
	held := owner_valid(owner, token, i32(posix.getpid()))
	defer if status.reason == .Ownership_Lost && held {owner.poisoned = true; invalidate_cursor(owner)}
	pin, pinned := review_pin_open(owner, token, run_id, cancel, cancel_ctx)
	if pinned.reason != .None {status = pinned; return}
	observed := pin.summary
	reason := Reason.None
	if revision != 0 && (revision > observed.revision || review_digest_at(pin.data, revision) != digest) {
		reason = .Stale
	} else if reason = review_pin_confirm(owner, token, &pin, run_id); reason == .None && cancel != nil && cancel(cancel_ctx) {
		reason = .Cancelled
	}
	if !review_pin_release(&pin, release, release_ctx) && reason == .None {reason = .IO}
	if reason != .None {status.reason = reason; return}
	summary = observed
	status.revision = observed.revision
	return
}

// Read only the leading magic of the selected journal so a host can route a run
// to the ordinary or the review operations. Nothing here validates the image.
classify_run :: proc(owner: ^Owner, token, run_id: u64) -> (kind: Journal_Kind, status: Status) {
	return classify_run_through(owner, token, run_id, native_release, nil)
}

@(private)
classify_run_through :: proc(owner: ^Owner, token, run_id: u64, release: Release, release_ctx: rawptr) -> (kind: Journal_Kind, status: Status) {
	status.phase = .Read
	dir, opened := open_run_directory(owner, token, run_id)
	if opened.reason != .None {return .Unknown, opened}
	lead: [8]u8
	image: i32 = -1
	fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
	if reason == .None {
		image = fd
		_, reason = transfer_all_checked(fd, lead[:], 0, false, native_transfer)
		if reason == .None && !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {reason = .Ownership_Lost}
	}
	if !release_read(image, dir, release, release_ctx) && reason == .None {reason = .IO}
	if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	if reason != .None {status.reason = reason; return}
	return classify_journal(lead[:]), status
}

// Publish only the exact transition recomputed from the live cursor. Claim and
// recovery records are committed through review_claim and review_recover, and
// the stop for an exhausted journal is produced by the pure decision itself.
review_append :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Review_Workspace, plan: ^fc.Plan, sample: rs.Sample, command: rs.Review_Command, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Review_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
	active: ^rs.Review_Workspace
	if owner != nil {active = owner.review}
	defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Review_Workspace))}
	if command.op == .Claim || command.op == .Recover || command.reason == .Exhausted {result.status = {reason = .Invalid, phase = .Validate}; return}
	return review_append_internal(owner, token, stamp, current, plan, sample, command, reader, ctx, scratch, false, cancel, cancel_ctx)
}

@(private)
review_append_internal :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Review_Workspace, plan: ^fc.Plan, sample: rs.Sample, command: rs.Review_Command, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Review_Workspace, recovery: bool, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, select_fn: Select_Fn = nil, sync_fn: Sync_Fn = nil) -> (result: Commit_Result, successor: Stamp) {
	result.status.phase = .Validate
	active: ^rs.Review_Workspace
	if owner != nil {active = owner.review}
	// successor is assigned only after a definite commit.
	defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {
		mem.zero_explicit(scratch, size_of(rs.Review_Workspace))
	}
	if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
	if !review_cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
	if plan == nil || plan != owner.plan || scratch == nil || scratch == current {result.status.reason = .Invalid; return}
	if owner.cursor == max(u64) {result.status.reason = .Limit; return}
	if owner.recovery_required && !recovery && !(command.op == .Stop && command.reason == .Clock_Lost) {result.status.reason = .Invalid; return}
	defer if result.status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	run_id := stamp.identity.run_id
	pin, pinned := review_pin_open(owner, token, run_id, cancel, cancel_ctx)
	if pinned.reason != .None {result.status = pinned; return}
	defer {
		// The outcome is settled here, so a failed release stays on the owner.
		if !review_pin_release(&pin, release_for_owner, owner) {owner.cleanup_failed = true}
	}
	if pin.header != current.header {result.status.reason = .Identity_Mismatch; return}
	if reason := compare_head(stamp, review_summary_head(pin.summary)); reason != .None {result.status.reason = reason; return}
	if pin.summary.terminal.cause != .None {result.status.reason = .Frozen; return}
	decision := rs.review_prepare(current, plan, stamp.identity, current.revision, sample, command, scratch)
	if reason := review_status_reason(decision.status); reason != .None {result.status.reason = reason; return}
	record := decision.record
	if reason := review_check_record(current, record, reader, ctx); reason != .None {result.status.reason = reason; return}
	frame, digest, framed := encode_review_frame(record, stamp.digest)
	if !framed {result.status.reason = .Invalid; return}
	size := len(pin.data)
	candidate, err := make([]u8, size + REVIEW_FRAME_BYTES)
	if err != nil {result.status.reason = .IO; return}
	defer {
		mem.zero_explicit(raw_data(candidate), len(candidate))
		delete(candidate)
	}
	body_end := size - SEAL_BYTES
	copy(candidate[:body_end], pin.data[:body_end])
	copy(candidate[body_end:], frame[:])
	seal, sealed := encode_review_seal(record.revision, digest, record.target != .Invalid)
	if !sealed {result.status.reason = .Invalid; return}
	copy(candidate[body_end+REVIEW_FRAME_BYTES:], seal[:])
	if _, checked, valid := validate_review_envelope(candidate); !valid || checked.revision != record.revision || checked.digest != digest {result.status.reason = .Invalid; return}
	result.revision, result.digest = record.revision, digest
	if reason := review_pin_confirm(owner, token, &pin, run_id); reason != .None {result.status.reason = reason; return}
	if reason := cleanup_pending(pin.dir, pin.fd, owner.root_device, owner.root_uid, owner, token, run_id, true); reason != .None {
		result.status.reason = reason; return
	}
	result.status = review_publish(owner, token, pin.dir, pin.fd, run_id, candidate, cancel, cancel_ctx, select_fn, sync_fn)
	result.revision, result.digest = record.revision, digest
	if result.status.reason != .None {return}
	installed, reason := install_review_cursor(owner, token, i32(posix.getpid()), scratch, stamp.identity, record.revision, digest)
	if reason != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
	successor = installed
	owner.plan = plan
	result.status.revision = record.revision
	return
}

// Commit the durable claim of a non terminal reopen. It must come first, once
// per acquisition, and nothing else may be committed before it. A terminal
// reopen never claims.
review_claim :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Review_Workspace, plan: ^fc.Plan, sample: rs.Sample, scratch: ^rs.Review_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
	active: ^rs.Review_Workspace
	if owner != nil {active = owner.review}
	defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Review_Workspace))}
	if owner == nil || !owner.recovery_required || owner.review_claimed {result.status = {reason = .Invalid, phase = .Validate}; return}
	result, successor = review_append_internal(owner, token, stamp, current, plan, sample, {event = {op = .Claim}}, nil, nil, scratch, true, cancel, cancel_ctx)
	if result.status.reason == .None {owner.review_claimed = true}
	return
}

// Recovery follows the claim and never authorizes a launch. An idle decision
// is accepted only after the selected head is checked again. A prepared
// decision opens the gate only after its record passes every publication
// barrier. A live dispatched reservation is frozen as uncertain.
review_recover :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Review_Workspace, plan: ^fc.Plan, sample: rs.Sample, scratch: ^rs.Review_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Recovery_Result, successor: Stamp) {
	result.status.phase = .Validate
	active: ^rs.Review_Workspace
	if owner != nil {active = owner.review}
	defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Review_Workspace))}
	if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
	if !review_cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
	if plan == nil || plan != owner.plan || scratch == nil || scratch == current {result.status.reason = .Invalid; return}
	if !owner.recovery_required || !owner.review_claimed {result.status.reason = .Invalid; return}
	decision := rs.review_prepare(current, plan, stamp.identity, current.revision, sample, {event = {op = .Recover}}, scratch)
	#partial switch decision.status {
	case .Prepared:
	case .Idle:
		mem.zero_explicit(scratch, size_of(rs.Review_Workspace))
		if current.active_n != 0 {result.status.reason = .Invalid; return}
		selected, checked := review_inspect(owner, token, stamp.identity.run_id, cancel, cancel_ctx)
		if checked.reason != .None {result.status = checked; return}
		if reason := compare_head(stamp, review_summary_head(selected)); reason != .None {result.status.reason = reason; return}
		owner.recovery_required = false
		result.status.revision = stamp.revision
		result.revision, result.digest = stamp.revision, stamp.digest
		result.outcome = .Idle
		successor = stamp
		return
	case:
		result.status.reason = review_status_reason(decision.status)
		return
	}
	result.commit, successor = review_append_internal(owner, token, stamp, current, plan, sample, {event = {op = .Recover}}, nil, nil, scratch, true, cancel, cancel_ctx)
	if result.status.reason == .None {owner.recovery_required = false; result.outcome = .Committed}
	return
}

// The digest chain value after a revision of a validated image.
@(private)
review_digest_at :: proc(data: []u8, revision: u64) -> (digest: Digest) {
	if revision == 1 {
		copy(digest[:], data[184:216])
		return
	}
	start := REVIEW_HEADER_BYTES + int(revision-2)*REVIEW_FRAME_BYTES + 14 + REVIEW_BODY_BYTES
	copy(digest[:], data[start:start+32])
	return
}

// Resolve an uncertain first selection. A missing journal stays Incomplete. A
// failed close leaves the outcome Unresolved.
review_resolve_initial :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
	return review_resolve_initial_through(owner, token, identity, proposed, cancel, cancel_ctx, native_release, nil)
}

@(private)
review_resolve_initial_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
	status.phase = .Validate
	held := owner_valid(owner, token, i32(posix.getpid()))
	defer if status.reason == .Ownership_Lost && held {owner.poisoned = true; invalidate_cursor(owner)}
	pin, pinned := review_pin_open(owner, token, identity.run_id, cancel, cancel_ctx)
	if pinned.reason != .None {return .Unresolved, pinned}
	found := Resolution.Unresolved
	revision: u64
	reason := Reason.Identity_Mismatch
	if pin.header.base.identity == identity {reason = review_pin_confirm(owner, token, &pin, identity.run_id)}
	if reason == .None {
		revision = pin.summary.revision
		found = review_digest_at(pin.data, 1) == proposed ? .Selected : .Conflict
	}
	if !review_pin_release(&pin, release, release_ctx) && reason == .None {reason = .IO}
	if reason != .None {status.reason = reason; return}
	status.revision = revision
	return found, status
}

// Resolve an uncertain append from the retained predecessor and proposal.
review_resolve :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
	return review_resolve_through(owner, token, identity, previous_revision, previous, proposed_revision, proposed, cancel, cancel_ctx, native_release, nil)
}

@(private)
review_resolve_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
	status.phase = .Validate
	if previous_revision == 0 || previous_revision >= rs.MAX_REVISION || proposed_revision != previous_revision+1 {status.reason = .Invalid; return}
	held := owner_valid(owner, token, i32(posix.getpid()))
	defer if status.reason == .Ownership_Lost && held {owner.poisoned = true; invalidate_cursor(owner)}
	pin, pinned := review_pin_open(owner, token, identity.run_id, cancel, cancel_ctx)
	if pinned.reason != .None {return .Unresolved, pinned}
	found := Resolution.Unresolved
	selected := pin.summary.revision
	reason := Reason.None
	if pin.header.base.identity != identity {
		reason = .Identity_Mismatch
	} else if selected < previous_revision {
		reason = .Corrupt
	} else {
		reason = review_pin_confirm(owner, token, &pin, identity.run_id)
	}
	if reason == .None {
		switch {
		case review_digest_at(pin.data, previous_revision) != previous: found = .Conflict
		case selected == previous_revision: found = .Not_Selected
		case review_digest_at(pin.data, proposed_revision) != proposed: found = .Conflict
		case: found = .Selected
		}
	}
	if !review_pin_release(&pin, release, release_ctx) && reason == .None {reason = .IO}
	if reason != .None {status.reason = reason; return}
	status.revision = selected
	return found, status
}
