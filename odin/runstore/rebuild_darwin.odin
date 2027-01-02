package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"
import "core:sys/posix"

// Binding is supplied by the trusted host after independently hashing the
// frozen definition and policy associated with the admitted plan.
Binding :: struct {
 plan: ^fc.Plan,
 identity: rs.Identity,
 mode: Image_Mode, // must equal the version of the selected image
 // Must equal the contract in the hashed image header. The zero value is the
 // original version one contract, so existing bindings are unchanged.
 contract: Contract,
}

// The contract a workspace was created or rebuilt under.
@(private)
workspace_contract :: proc "contextless" (s: ^rs.Workspace) -> Contract {
 return .V2 if s != nil && s.pause_uncertain else .V1
}

// Rebuild exposes a cursor only after the selected image, replay, owner and
// directory bindings have all been checked. The host retains the plan and both
// workspaces unchanged for the cursor lifetime.
rebuild :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Workspace, stamp: Stamp, status: Status) {
 return rebuild_core(owner, token, expected, binding, checkpoint_revision, checkpoint, reader, ctx, a, b, cancel, cancel_ctx, nil, nil, nil)
}

// Reopen a derived journal. The seed is replayed through the same checked
// initializer as creation, so changed evidence is refused as corrupt. The
// seed input is borrowed for the call only.
rebuild_derived :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding, seed: rs.Seed, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Workspace, stamp: Stamp, status: Status) {
 checked := seed
 return rebuild_core(owner, token, expected, binding, checkpoint_revision, checkpoint, reader, ctx, a, b, cancel, cancel_ctx, &checked, nil, nil)
}

// Shared by rebuild, rebuild_derived and window_rebuild. A normal binding has
// no window fold and a window binding must bring one. Window journals never mix
// with derived or monitored ones. The selected image version has to agree.
@(private)
rebuild_core :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, seed: ^rs.Seed, window: Window_Replay, window_ctx: rawptr, release: Release = native_release, release_ctx: rawptr = nil) -> (head: ^rs.Workspace, stamp: Stamp, status: Status) {
 status.phase = .Read
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 retired := false
 defer if status.reason != .None {
  if a != nil && (retired || a != active) {mem.zero_explicit(a, size_of(rs.Workspace))}
  if b != nil && b != a && (retired || b != active) {mem.zero_explicit(b, size_of(rs.Workspace))}
 }
 if reason := validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 invalidate_cursor(owner)
 retired = true
 if a == nil || b == nil || a == b || binding.plan == nil || binding.identity != expected.identity || (binding.mode == .Window) != (window != nil) ||
    !format_valid(binding.contract, binding.mode, expected.monitored, expected.commands) {
  status.reason = .Invalid; return
 }
 // Mixed modes are refused before the store is read.
 if seed != nil && (binding.mode == .Window || expected.monitored || binding.contract != .V1) {
  status.reason = .Invalid; return
 }
 dir, opened := open_run_directory(owner, token, expected.identity.run_id)
 if opened.reason != .None {status = opened; return}
 image: i32 = -1
 candidate, summary, read := rebuild_opened(owner, token, expected, binding, checkpoint_revision, checkpoint, reader, ctx, a, b, cancel, cancel_ctx, seed, window, window_ctx, dir, &image)
 // Both descriptors are closed before the cursor exists.
 status = settle_read(read, image, dir, release, release_ctx)
 if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
 if status.reason != .None {return}
 installed, reason := install_cursor(owner, token, i32(posix.getpid()), candidate, summary)
 if reason != .None {
  if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  status.reason = reason
  return
 }
 owner.plan = binding.plan
 owner.recovery_required = candidate.terminal.cause == .None
 // A fresh owner never issued the open dispatch it finds, so the effect is
 // uncertain until one explicit decision or a stop closes the run.
 owner.paused_uncertain = rs.project(candidate) == .Paused_Uncertain
 head, stamp = candidate, installed
 status.revision = summary.revision
 return
}

// The replay below the opened run directory. It opens the image into image^,
// which the caller closes, closes neither descriptor itself and installs nothing.
@(private = "file")
rebuild_opened :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check, cancel_ctx: rawptr, seed: ^rs.Seed, window: Window_Replay, window_ctx: rawptr, dir: i32, image: ^i32) -> (head: ^rs.Workspace, summary: Summary, status: Status) {
 status.phase = .Read
 fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {status.reason = reason; return}
 image^ = fd
 status.phase = .Validate
 header, selected, valid := validate_selected(dir, fd, owner.root_device, owner.root_uid, checkpoint_revision, checkpoint, cancel, cancel_ctx)
 if valid != .None {status.reason = valid; return}
 if header != expected || selected.mode != binding.mode || selected.contract != binding.contract {status.reason = .Identity_Mismatch; return}
 // No cursor can be installed once the sequence is exhausted. Avoid calling
 // the result reader or replaying a journal whose head cannot be exposed.
 if owner.cursor == max(u64) {status.reason = .Limit; return}
 meta, ok := fd_metadata(fd)
 if !ok {status.reason = .IO; return}
 candidate, replayed_summary, replayed := replay_stream(fd, meta.size, expected, binding.plan, checkpoint_revision, checkpoint, native_transfer, reader, ctx, a, b, cancel, cancel_ctx, seed, window, window_ctx)
 if replayed != .None {status.reason = replayed; return}
 if replayed_summary != selected {status.reason = .Corrupt; return}
 if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 name, _ := run_name(expected.identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {
  status.reason = .Ownership_Lost; return
 }
 after, found := fd_metadata(fd)
 if !found || !same_inode(meta, after) || meta.size != after.size {status.reason = .Ownership_Lost; return}
 if cancel != nil && cancel(cancel_ctx) {status.reason = .Cancelled; return}
 head, summary = candidate, replayed_summary
 return
}
