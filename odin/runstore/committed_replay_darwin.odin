package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"
import "core:sys/posix"

// Replay one selected committed journal for a read-only export. This takes no
// owner, lock or sync and never writes. The checkpoint is a valid prefix the
// caller already confirmed, and the replay must reach exactly that revision
// and digest. The head lives in one of the two caller workspaces. On any failure
// both are wiped and no head is returned. final_check runs while every store
// descriptor is pinned, immediately before the last named binding checks.
committed_replay :: proc{committed_replay_seeded, committed_replay_window}

// A normal image, derived when a seed is given.
committed_replay_seeded :: proc(root: i32, expected: rs.Header, plan: ^fc.Plan, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, rctx: rawptr, a, b: ^rs.Workspace, final_check: Cancel_Check = nil, ctx: rawptr = nil, seed: ^rs.Seed = nil) -> (head: ^rs.Workspace, summary: Summary, status: Status) {
 return committed_replay_core(root, expected, plan, checkpoint_revision, checkpoint, reader, rctx, a, b, final_check, ctx, seed, nil, nil)
}

// A window image, folded by the caller's window replay. It never takes a seed.
committed_replay_window :: proc(root: i32, expected: rs.Header, plan: ^fc.Plan, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, rctx: rawptr, a, b: ^rs.Workspace, final_check: Cancel_Check, ctx: rawptr, window: Window_Replay, window_ctx: rawptr) -> (head: ^rs.Workspace, summary: Summary, status: Status) {
 return committed_replay_core(root, expected, plan, checkpoint_revision, checkpoint, reader, rctx, a, b, final_check, ctx, nil, window, window_ctx)
}

@(private)
committed_replay_core :: proc(root: i32, expected: rs.Header, plan: ^fc.Plan, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, rctx: rawptr, a, b: ^rs.Workspace, final_check: Cancel_Check, ctx: rawptr, seed: ^rs.Seed, window: Window_Replay, window_ctx: rawptr, release: Release = native_release, release_ctx: rawptr = nil) -> (head: ^rs.Workspace, summary: Summary, status: Status) {
 status.phase = .Read
 defer if status.reason != .None {
  if a != nil {mem.zero_explicit(a, size_of(rs.Workspace))}
  if b != nil && b != a {mem.zero_explicit(b, size_of(rs.Workspace))}
 }
 id := expected.identity.run_id
 name, valid := run_name(id)
 if root < 0 || !valid || plan == nil || a == nil || b == nil || a == b || checkpoint_revision == 0 {status.reason = .Invalid; return}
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
 entry: posix.stat_t
 if sys_lstatat(posix.FD(root), path, &entry) != .OK {
  if io_errno()^ == 2 {status.reason = .Missing} else {status.reason = .IO}
  return
 }
 before_name, found_name := stat_metadata(entry)
 if !found_name || !private_metadata(before_name, .Directory, meta.device, uid, true) {status.reason = .Policy; return}
 dir := sys_openat(posix.FD(root), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if dir < 0 {status.reason = checked_open_error(io_errno()^, true); return}
 image: i32 = -1
 candidate, s, read := committed_replayed(root, expected, plan, checkpoint_revision, checkpoint, reader, rctx, a, b, final_check, ctx, seed, window, window_ctx, i32(dir), path, meta, before_name, uid, &image)
 status = settle_read(read, image, i32(dir), release, release_ctx)
 if status.reason != .None {return}
 head, summary = candidate, s
 return
}

// The replay below the opened run directory. It opens the image into image^,
// which the caller closes, and closes neither descriptor itself.
@(private = "file")
committed_replayed :: proc(root: i32, expected: rs.Header, plan: ^fc.Plan, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, rctx: rawptr, a, b: ^rs.Workspace, final_check: Cancel_Check, ctx: rawptr, seed: ^rs.Seed, window: Window_Replay, window_ctx: rawptr, dir: i32, path: cstring, meta, before_name: Metadata, uid: u32, image: ^i32) -> (head: ^rs.Workspace, summary: Summary, status: Status) {
 status.phase = .Read
 opened, opened_ok := fd_metadata(dir)
 if !opened_ok {status.reason = .IO; return}
 if !same_inode(before_name, opened) {status.reason = .Ownership_Lost; return}
 if reason := named_binding_reason(root, dir, path, .Directory, meta.device, uid); reason != .None {status.reason = reason; return}
 fd, image_reason := open_selected_image(dir, meta.device, uid)
 if image_reason != .None {status.reason = image_reason; return}
 image^ = fd
 before, found := fd_metadata(fd)
 if !found {status.reason = .IO; return}
 status.phase = .Validate
 candidate, s, replayed := replay_stream(fd, before.size, expected, plan, checkpoint_revision, checkpoint, native_transfer, reader, rctx, a, b, nil, nil, seed, window, window_ctx)
 if replayed != .None {status.reason = replayed; return}
 if s.identity != expected.identity {status.reason = .Identity_Mismatch; return}
 if s.revision != checkpoint_revision || s.digest != checkpoint {status.reason = .Stale; return}
 after, still_found := fd_metadata(fd)
 root_after, root_found := fd_metadata(root)
 if !still_found || !same_inode(before, after) || before.size != after.size || !root_found || !same_inode(meta, root_after) || !private_metadata(root_after, .Directory, meta.device, uid, fd_acl_private(root)) || !private_named_binding(root, dir, path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
 if final_check != nil && !final_check(ctx) {status.reason = .Ownership_Lost; return}
 root_final, root_final_found := fd_metadata(root)
 if !root_final_found || !same_inode(meta, root_final) || !private_metadata(root_final, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Ownership_Lost; return}
 final_meta, final_found := fd_metadata(fd)
 if !final_found || !same_inode(before, final_meta) || final_meta.size != before.size || !private_named_binding(root, dir, path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
 if !private_named_binding_size(dir, fd, "journal", .Image, meta.device, uid, before.size) {status.reason = .Ownership_Lost; return}
 head, summary = candidate, s
 status.revision = s.revision
 return
}
