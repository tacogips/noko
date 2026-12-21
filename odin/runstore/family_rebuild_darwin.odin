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
	status.phase = .Read
	live: ^rs.Workspace
	if owner != nil {live = owner.workspace}
	retired := false
	defer if status.reason != .None {
		if a != nil && (retired || &a.parent != live) {mem.zero_explicit(a, size_of(rs.Family_Workspace))}
		if b != nil && b != a && (retired || &b.parent != live) {mem.zero_explicit(b, size_of(rs.Family_Workspace))}
		head = nil
		stamp = {}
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
	defer if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	defer posix.close(posix.FD(dir))
	fd, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid, .Family_Image)
	if image_reason != .None {status.reason = image_reason; return}
	defer posix.close(posix.FD(fd))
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
	installed, install_reason := install_family_cursor(owner, token, i32(posix.getpid()), candidate, selected.summary)
	if install_reason != .None {status.reason = install_reason; return}
	owner.plan = plans.parent
	owner.recovery_required = family_needs_recovery(candidate)
	stamp = installed
	head = candidate
	status.revision = selected.summary.revision
	return
}

// Resolve an uncertain initial family selection. A missing journal stays
// Incomplete and confers no authority. Later frames keep the initial digest.
resolve_family_initial :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
	return resolve_family(owner, token, identity, 1, proposed, 0, {}, cancel, cancel_ctx)
}

// With a nonzero proposed revision the previous and proposed digests must both
// match the selected prefix. A zero proposed revision checks only the first.
resolve_family :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
	status.phase = .Validate
	initial := proposed_revision == 0
	if previous_revision == 0 || previous_revision >= rs.MAX_REVISION || (!initial && proposed_revision != previous_revision+1) {status.reason = .Invalid; return}
	dir, opened := open_run_directory(owner, token, identity.run_id)
	if opened.reason != .None {return .Unresolved, opened}
	defer if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
	defer posix.close(posix.FD(dir))
	fd, image_reason := open_selected_image(dir, owner.root_device, owner.root_uid, .Family_Image)
	if image_reason != .None {status.reason = image_reason; return}
	defer posix.close(posix.FD(fd))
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
	if old_digest != previous {return .Conflict, status}
	if initial {return .Selected, status}
	if selected.summary.revision == previous_revision {return .Not_Selected, status}
	if new_digest != proposed {return .Conflict, status}
	return .Selected, status
}

// Read a selected family without taking the writer lock or issuing a sync. The
// final check runs while every store descriptor is pinned, immediately before
// the journal name check. A version one journal returns Unsupported so the
// caller can fall back to the singleton read. No create, repair or lock.
family_committed :: proc(root: i32, id: u64, final_check: Cancel_Check = nil, ctx: rawptr = nil, observe: Family_Observer = nil, observe_ctx: rawptr = nil, durable := false) -> (header: Family_Image_Header, head: Family_Head, status: Status) {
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
		if posix.fstatat(posix.FD(root), path, &entry, {.SYMLINK_NOFOLLOW}) == .OK {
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
	dir := posix.openat(posix.FD(root), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if dir < 0 {status.reason = checked_open_error(io_errno()^, true); return}
	defer posix.close(dir)
	opened, opened_ok := fd_metadata(i32(dir))
	if !opened_ok {status.reason = .IO; return}
	if !same_inode(before_name, opened) {status.reason = .Ownership_Lost; return}
	binding := named_binding_reason(root, i32(dir), path, .Directory, meta.device, uid)
	if binding != .None {status.reason = binding; return}
	fd, image_reason := open_selected_image(i32(dir), meta.device, uid, .Family_Image)
	if image_reason != .None {status.reason = image_reason; return}
	defer posix.close(posix.FD(fd))
	before, found := fd_metadata(fd)
	if !found {status.reason = .IO; return}
	if durable {
		status.phase = .Sync
		if synced := sync_selected(fd, i32(dir)); synced != .None {status.reason = synced; return}
	}
	status.phase = .Validate
	h, s, read_reason := validate_family_stream(fd, before.size, 0, nil, 0, nil, nil, nil, nil, observe, observe_ctx)
	if read_reason != .None {status.reason = read_reason; return}
	if h.family.root.identity.run_id != id {status.reason = .Identity_Mismatch; return}
	after, still_found := fd_metadata(fd)
	root_after, root_found := fd_metadata(root)
	if !still_found || !same_inode(before, after) || before.size != after.size || !root_found || !same_inode(meta, root_after) || !private_metadata(root_after, .Directory, meta.device, uid, fd_acl_private(root)) || !private_named_binding(root, i32(dir), path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
	if final_check != nil && !final_check(ctx) {status.reason = .Ownership_Lost; return}
	root_final, root_final_found := fd_metadata(root)
	if !root_final_found || !same_inode(meta, root_final) || !private_metadata(root_final, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Ownership_Lost; return}
	final_meta, final_found := fd_metadata(fd)
	if !final_found || !same_inode(before, final_meta) || final_meta.size != before.size || !private_named_binding(root, i32(dir), path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
	if !private_named_binding_size(i32(dir), fd, "journal", .Family_Image, meta.device, uid, before.size) {status.reason = .Ownership_Lost; return}
	header, head = h, s
	status.revision = s.summary.revision
	return
}
