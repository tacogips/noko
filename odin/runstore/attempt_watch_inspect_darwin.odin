package runstore

import rs "../runstate"

// Inspect the selected journal using the watch binding already checked by
// the caller. The visitor may build provisional replay state. This function
// returns a head only after the whole image and the owner's name bindings
// are revalidated and both descriptors close successfully.
inspect_watch :: proc(owner: ^Owner, token: u64, expected: rs.Header, visit: Watch_Image_Visit, ctx: rawptr,
                     cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (Stamp, Status) {
	if expected.watch == .Off || !rs.header_valid(expected) || visit == nil {
		return {}, {reason = .Invalid, phase = .Validate}
	}
	dir, opened := open_run_directory(owner, token, expected.identity.run_id)
	if opened.reason != .None {return {}, opened}
	image, reason := open_selected_image(dir, owner.root_device, owner.root_uid, .Watch_Image)
	head: Stamp
	if reason == .None {
		head, reason = inspect_watch_opened(owner, token, dir, image, expected, visit, ctx, cancel, cancel_ctx)
	}
	status := settle_read({reason = reason, phase = .Read, revision = head.revision}, image, dir, native_release, nil)
	if status.reason == .Ownership_Lost {
		owner.poisoned = true
		invalidate_cursor(owner)
	}
	if status.reason != .None {return {}, status}
	return head, status
}

@(private)
read_watch_descriptor :: proc(ctx: rawptr, offset: u64, dst: []u8) -> Reason {
	fd := (^i32)(ctx)^
	_, reason := transfer_all_checked(fd, dst, offset, false, native_transfer)
	return reason
}

@(private = "file")
inspect_watch_opened :: proc(owner: ^Owner, token: u64, dir, fd: i32, expected: rs.Header,
                            visit: Watch_Image_Visit, ctx: rawptr, cancel: Cancel_Check,
                            cancel_ctx: rawptr) -> (Stamp, Reason) {
	before, found := fd_metadata(fd)
	if !found {return {}, .IO}
	image := fd
	head, reason := fold_watch_image_from(before.size, expected, read_watch_descriptor, &image, visit, ctx, cancel, cancel_ctx)
	if reason != .None {return {}, reason}
	if status := validate_owner_binding(owner, token); status != .None {return {}, status}
	name, _ := run_name(expected.identity.run_id)
	raw: [17]u8
	copy(raw[:16], name[:])
	if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
	   !private_named_binding_size(dir, fd, "journal", .Watch_Image, owner.root_device, owner.root_uid, before.size) {
		return {}, .Ownership_Lost
	}
	if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
	return head, .None
}
