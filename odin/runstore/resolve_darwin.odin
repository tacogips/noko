package runstore

import rs "../runstate"

// Resolution is metadata only. The caller must retain the exact predecessor
// and proposed digests from the indeterminate operation and reacquire first.
Resolution :: enum u8 {Unresolved, Not_Selected, Selected, Conflict}

// Resolve an uncertain initial selection without treating an empty reserved
// directory as reusable. A missing journal remains Incomplete and confers no
// authority. Later committed frames retain the initial digest as a prefix.
// No verdict leaves either resolution before both descriptors are closed. One
// that does not close is Unresolved.
resolve_initial :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
 return resolve_initial_through(owner, token, identity, proposed, cancel, cancel_ctx, native_release, nil)
}

@(private)
resolve_initial_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
 status.phase = .Validate
 dir, opened := open_run_directory(owner, token, identity.run_id)
 if opened.reason != .None {return .Unresolved, opened}
 image: i32 = -1
 found, read := initial_opened(owner, token, identity, proposed, cancel, cancel_ctx, dir, &image)
 return settle_resolution(owner, found, read, image, dir, release, release_ctx)
}

// Publishes a verdict only after its descriptors closed. Ownership loss still
// revokes the owner's cursor.
@(private)
settle_resolution :: proc(owner: ^Owner, found: Resolution, read: Status, image, dir: i32, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
 status = settle_read(read, image, dir, release, release_ctx)
 if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
 if status.reason != .None {return}
 outcome = found
 return
}

// The initial resolution below the opened run directory. It opens the image into
// image^, which the caller closes, and closes neither descriptor itself.
@(private = "file")
initial_opened :: proc(owner: ^Owner, token: u64, identity: rs.Identity, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, dir: i32, image: ^i32) -> (outcome: Resolution, status: Status) {
 status.phase = .Validate
 fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {status.reason = reason; return}
 image^ = fd
 header, selected, valid := validate_selected(dir, fd, owner.root_device, owner.root_uid, 0, {}, cancel, cancel_ctx)
 if valid != .None {status.reason = valid; return}
 if header.identity != identity {status.reason = .Identity_Mismatch; return}
 meta, ok := fd_metadata(fd)
 if !ok {status.reason = .IO; return}
 initial: Digest
 h2, s2, checked := validate_stream_prefixes_checked(fd, meta.size, 0, {}, 1, &initial, 0, nil, native_transfer)
 if checked != .None {status.reason = checked; return}
 if h2 != header || s2 != selected {status.reason = .Corrupt; return}
 if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 name, _ := run_name(identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) || !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
 status.revision = selected.revision
 outcome = .Conflict if initial != proposed else .Selected
 return
}

resolve :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (outcome: Resolution, status: Status) {
 return resolve_through(owner, token, identity, previous_revision, previous, proposed_revision, proposed, cancel, cancel_ctx, native_release, nil)
}

@(private)
resolve_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, release: Release, release_ctx: rawptr) -> (outcome: Resolution, status: Status) {
 status.phase = .Validate
 if previous_revision == 0 || previous_revision >= rs.MAX_REVISION || proposed_revision != previous_revision+1 {status.reason = .Invalid; return}
 dir, opened := open_run_directory(owner, token, identity.run_id)
 if opened.reason != .None {return .Unresolved, opened}
 image: i32 = -1
 found, read := appended_opened(owner, token, identity, previous_revision, previous, proposed_revision, proposed, cancel, cancel_ctx, dir, &image)
 return settle_resolution(owner, found, read, image, dir, release, release_ctx)
}

// The append resolution below the opened run directory, like initial_opened.
@(private = "file")
appended_opened :: proc(owner: ^Owner, token: u64, identity: rs.Identity, previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, dir: i32, image: ^i32) -> (outcome: Resolution, status: Status) {
 status.phase = .Validate
 fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {status.reason = reason; return}
 image^ = fd
 header, selected, valid := validate_selected(dir, fd, owner.root_device, owner.root_uid, 0, {}, cancel, cancel_ctx)
 if valid != .None {status.reason = valid; return}
 if header.identity != identity {status.reason = .Identity_Mismatch; return}
 if selected.revision < previous_revision {status.reason = .Corrupt; return}
 meta, ok := fd_metadata(fd)
 if !ok {status.reason = .IO; return}
 old_digest, new_digest: Digest
 h2, s2, checked := validate_stream_prefixes_checked(fd, meta.size, 0, {}, previous_revision, &old_digest, proposed_revision, &new_digest, native_transfer)
 if checked != .None {status.reason = checked; return}
 if h2 != header || s2 != selected {status.reason = .Corrupt; return}
 if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 name, _ := run_name(identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) || !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
 status.revision = selected.revision
 switch {
 case old_digest != previous: outcome = .Conflict
 case selected.revision == previous_revision: outcome = .Not_Selected
 case new_digest != proposed: outcome = .Conflict
 case: outcome = .Selected
 }
 return
}
