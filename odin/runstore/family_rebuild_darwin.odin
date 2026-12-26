package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Rebuild exposes a family cursor only after the selected image, the link fold,
// the replay through the public family decisions, the owner and the directory
// bindings have all been checked. Both workspaces and both plans stay with the
// host unchanged for the cursor lifetime. Any altered link, stale generation,
// wrong pin or wrong plan fails with no head. Takeover revokes older cursors.
rebuild_family :: proc(owner: ^Owner, token: u64, expected: Family_Image_Header, plans: Family_Plans, a, b: ^rs.Family_Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Family_Workspace, stamp: Stamp, status: Status) {
	return rebuild_family_through(owner, token, expected, plans, a, b, cancel, cancel_ctx, native_release, nil)
}

@(private)
rebuild_family_through :: proc(owner: ^Owner, token: u64, expected: Family_Image_Header, plans: Family_Plans, a, b: ^rs.Family_Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (head: ^rs.Family_Workspace, stamp: Stamp, status: Status) {
	status.phase = .Read
	live: ^rs.Workspace
	if owner != nil {live = owner.workspace}
	retired := false
	defer if status.reason != .None {
		if a != nil && (retired || &a.parent != live) {mem.zero_explicit(a, size_of(rs.Family_Workspace))}
		if b != nil && b != a && (retired || &b.parent != live) {mem.zero_explicit(b, size_of(rs.Family_Workspace))}
	}
	if bound := validate_owner_binding(owner, token); bound != .None {status.reason = bound; return}
	invalidate_cursor(owner)
	retired = true
	if a == nil || b == nil || a == b || !family_image_header_valid(expected) || !family_plans_match(plans, expected.family) || !family_pins_match_owner(owner, expected.pins) {
		status.reason = .Invalid; return
	}
	run_id := expected.family.root.identity.run_id
	dir, opened := open_run_directory(owner, token, run_id)
	if opened.reason != .None {status = opened; return}
	image: i32 = -1
	candidate, summary, read := family_rebuilt(owner, token, expected, plans, a, b, cancel, cancel_ctx, dir, &image)
	// Both descriptors are closed before the cursor exists.
	status = settle_read(read, image, dir, release, release_ctx)
	if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	if status.reason != .None {return}
	installed, install_reason := install_family_cursor(owner, token, i32(posix.getpid()), candidate, summary)
	if install_reason != .None {
		if install_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
		status.reason = install_reason
		return
	}
	owner.plan = plans.parent
	owner.recovery_required = family_needs_recovery(candidate)
	head, stamp = candidate, installed
	status.revision = summary.revision
	return
}

// The family replay below the opened run directory. It opens the image into
// image^, which the caller closes, closes neither descriptor itself and
// installs nothing.
@(private = "file")
family_rebuilt :: proc(owner: ^Owner, token: u64, expected: Family_Image_Header, plans: Family_Plans, a, b: ^rs.Family_Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, dir: i32, image: ^i32) -> (head: ^rs.Family_Workspace, summary: Summary, status: Status) {
	status.phase = .Read
	run_id := expected.family.root.identity.run_id
	fd, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid, .Family_Image)
	if image_reason != .None {status.reason = image_reason; return}
	image^ = fd
	status.phase = .Validate
	header, selected, valid := validate_family_selected(dir, fd, owner.root_device, owner.root_uid, cancel, cancel_ctx)
	if valid != .None {status.reason = valid; return}
	if header != expected {status.reason = .Identity_Mismatch; return}
	if owner.cursor == max(u64) {status.reason = .Limit; return}
	meta, meta_ok := fd_metadata(fd)
	if !meta_ok {status.reason = .IO; return}
	replay := Family_Replay{parent = plans.parent, child = plans.child, cur = a, scratch = b}
	replayed_header, replayed, replay_reason := validate_family_stream(fd, meta.size, 0, nil, 0, nil, &replay, cancel, cancel_ctx)
	if replay_reason != .None {status.reason = replay_reason; return}
	if replayed_header != header || replayed != selected {status.reason = .Corrupt; return}
	candidate := replay.cur
	mem.zero_explicit(replay.scratch, size_of(rs.Family_Workspace))
	if bound := validate_owner_binding(owner, token); bound != .None {status.reason = bound; return}
	name, _ := run_name(run_id)
	raw: [17]u8
	copy(raw[:16], name[:])
	if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding(dir, fd, "journal", .Family_Image, owner.root_device, owner.root_uid) {
		status.reason = .Ownership_Lost; return
	}
	after, found := fd_metadata(fd)
	if !found || !same_inode(meta, after) || meta.size != after.size {status.reason = .Ownership_Lost; return}
	if cancel != nil && cancel(cancel_ctx) {status.reason = .Cancelled; return}
	head, summary = candidate, selected.summary
	return
}

// Resolve an uncertain initial family selection. A missing journal stays
// Incomplete and confers no authority. Later frames keep the initial digest.
resolve_family_initial :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
	return resolve_family(owner, token, identity, 1, proposed, 0, {}, cancel, cancel_ctx)
}

@(private)
resolve_family_initial_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
	return resolve_family_through(owner, token, identity, 1, proposed, 0, {}, cancel, cancel_ctx, release, release_ctx)
}

// With a nonzero proposed revision the previous and proposed digests must both
// match the selected prefix. A zero proposed revision checks only the first.
// No verdict is published before both descriptors are closed.
resolve_family :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
	return resolve_family_through(owner, token, identity, previous_revision, previous, proposed_revision, proposed, cancel, cancel_ctx, native_release, nil)
}

@(private)
resolve_family_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
	status.phase = .Validate
	initial := proposed_revision == 0
	if previous_revision == 0 || previous_revision >= rs.MAX_REVISION || (!initial && proposed_revision != previous_revision+1) {status.reason = .Invalid; return}
	dir, opened := open_run_directory(owner, token, identity.run_id)
	if opened.reason != .None {return .Unresolved, opened}
	image: i32 = -1
	found, read := family_resolved(owner, token, identity, previous_revision, previous, proposed_revision, proposed, cancel, cancel_ctx, dir, &image)
	return settle_resolution(owner, found, read, image, dir, release, release_ctx)
}

// The family resolution below the opened run directory, like family_rebuilt.
@(private = "file")
family_resolved :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, dir: i32, image: ^i32) -> (outcome: Resolution, status: Status) {
	status.phase = .Validate
	initial := proposed_revision == 0
	fd, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid, .Family_Image)
	if image_reason != .None {status.reason = image_reason; return}
	image^ = fd
	header, selected, valid := validate_family_selected(dir, fd, owner.root_device, owner.root_uid, cancel, cancel_ctx)
	if valid != .None {status.reason = valid; return}
	if header.family.root.identity != identity || !family_pins_match_owner(owner, header.pins) {status.reason = .Identity_Mismatch; return}
	if selected.summary.revision < previous_revision {status.reason = .Corrupt; return}
	meta, meta_ok := fd_metadata(fd)
	if !meta_ok {status.reason = .IO; return}
	old_digest, new_digest: Digest
	again_header, again, checked := validate_family_stream(fd, meta.size, previous_revision, &old_digest, proposed_revision, &new_digest)
	if checked != .None {status.reason = checked; return}
	if again_header != header || again != selected {status.reason = .Corrupt; return}
	if bound := validate_owner_binding(owner, token); bound != .None {status.reason = bound; return}
	name, _ := run_name(identity.run_id)
	raw: [17]u8
	copy(raw[:16], name[:])
	if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding(dir, fd, "journal", .Family_Image, owner.root_device, owner.root_uid) {
		status.reason = .Ownership_Lost; return
	}
	status.revision = selected.summary.revision
	switch {
	case old_digest != previous: outcome = .Conflict
	case initial: outcome = .Selected
	case selected.summary.revision == previous_revision: outcome = .Not_Selected
	case new_digest != proposed: outcome = .Conflict
	case: outcome = .Selected
	}
	return
}

// Read a selected family without taking the writer lock or issuing a sync. The
// final check runs while every store descriptor is pinned, immediately before
// the journal name check. A version one journal returns Unsupported so the
// caller can fall back to the singleton read. No create, repair or lock. A
// read whose descriptors do not close is an I/O failure and publishes nothing.
family_committed :: proc(root: i32, id: u64, final_check: Cancel_Check = nil, ctx: rawptr = nil, observe: Family_Observer = nil, observe_ctx: rawptr = nil, durable := false) -> (header: Family_Image_Header, head: Family_Head, status: Status) {
	return family_committed_releasing(root, id, final_check, ctx, observe, observe_ctx, durable, native_release, nil)
}

@(private)
family_committed_releasing :: proc(root: i32, id: u64, final_check: Cancel_Check, ctx: rawptr, observe: Family_Observer, observe_ctx: rawptr, durable: bool, release: Release, release_ctx: rawptr) -> (header: Family_Image_Header, head: Family_Head, status: Status) {
	status.phase = .Read
	name, valid := run_name(id)
	if root < 0 || !valid {status.reason = .Invalid; return}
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
	before_name: Metadata
	found_name := false
	for attempt in 0..=16 {
		entry: posix.stat_t
		if sys_lstatat(posix.FD(root), path, &entry) == .OK {
			before_name, found_name = stat_metadata(entry)
			if !found_name {status.reason = .Policy; return}
			break
		}
		err := io_errno()^
		if err == 2 {status.reason = .Missing; return}
		if err != 4 || attempt == 16 {status.reason = .IO; return}
	}
	if !found_name {status.reason = .IO; return}
	if !private_metadata(before_name, .Directory, meta.device, uid, true) {status.reason = .Policy; return}
	dir := sys_openat(posix.FD(root), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if dir < 0 {status.reason = checked_open_error(io_errno()^, true); return}
	image: i32 = -1
	h, s, read := family_selected_read(root, id, i32(dir), path, meta, before_name, uid, &image, final_check, ctx, observe, observe_ctx, durable)
	status = settle_read(read, image, i32(dir), release, release_ctx)
	if status.reason != .None {return}
	header, head = h, s
	status.revision = s.summary.revision
	return
}

// The read below the opened run directory. It opens the image into image^,
// which the caller closes, and closes neither descriptor itself.
@(private = "file")
family_selected_read :: proc(root: i32, id: u64, dir: i32, path: cstring, meta, before_name: Metadata, uid: u32, image: ^i32, final_check: Cancel_Check, ctx: rawptr, observe: Family_Observer, observe_ctx: rawptr, durable: bool) -> (header: Family_Image_Header, head: Family_Head, status: Status) {
	status.phase = .Read
	opened, opened_ok := fd_metadata(dir)
	if !opened_ok {status.reason = .IO; return}
	if !same_inode(before_name, opened) {status.reason = .Ownership_Lost; return}
	binding := named_binding_reason(root, dir, path, .Directory, meta.device, uid)
	if binding != .None {status.reason = binding; return}
	fd, image_reason := open_selected_image(dir, meta.device, uid, .Family_Image)
	if image_reason != .None {status.reason = image_reason; return}
	image^ = fd
	before, found := fd_metadata(fd)
	if !found {status.reason = .IO; return}
	if durable {
		status.phase = .Sync
		if synced := sync_selected(fd, dir); synced != .None {status.reason = synced; return}
	}
	status.phase = .Validate
	h, s, read_reason := validate_family_stream(fd, before.size, 0, nil, 0, nil, nil, nil, nil, observe, observe_ctx)
	if read_reason != .None {status.reason = read_reason; return}
	if h.family.root.identity.run_id != id {status.reason = .Identity_Mismatch; return}
	after, still_found := fd_metadata(fd)
	root_after, root_found := fd_metadata(root)
	if !still_found || !same_inode(before, after) || before.size != after.size || !root_found || !same_inode(meta, root_after) || !private_metadata(root_after, .Directory, meta.device, uid, fd_acl_private(root)) || !private_named_binding(root, dir, path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
	if final_check != nil && !final_check(ctx) {status.reason = .Ownership_Lost; return}
	root_final, root_final_found := fd_metadata(root)
	if !root_final_found || !same_inode(meta, root_final) || !private_metadata(root_final, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Ownership_Lost; return}
	final_meta, final_found := fd_metadata(fd)
	if !final_found || !same_inode(before, final_meta) || final_meta.size != before.size || !private_named_binding(root, dir, path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
	if !private_named_binding_size(dir, fd, "journal", .Family_Image, meta.device, uid, before.size) {status.reason = .Ownership_Lost; return}
	header, head = h, s
	return
}
