package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"
import "core:sys/posix"

// Public entry points of a window image (docs/migration/noko-window-durable.md).
// A window image is created with `create` and a binding whose mode is Window.
// The same journal, publication, selection and receipt reads then apply. The
// store only checks the structure. The runstate window fold supplies two
// callbacks, one that proves a proposed record and builds the successor head,
// and one that folds a selected prefix. Neither callback can publish anything.

// Proves one proposed record against the current head and applies it into the
// unpublished scratch head. The callback must not reenter the owner.
Window_Validate :: #type proc(ctx: rawptr, current: ^rs.Workspace, record: rs.Record, scratch: ^rs.Workspace) -> Reason

// Folds the selected prefix of a window image into one of the two workspaces.
// The reader is the streaming frame reader and ends with exactly one End.
Window_Replay :: #type proc(ctx: rawptr, a, b: ^rs.Workspace, plan: ^fc.Plan, header: rs.Header, expected: rs.Identity, revision: u64, read: rs.Read_Record, read_ctx: rawptr) -> (head: ^rs.Workspace, ok: bool)

@(private)
validate_window_transition :: proc(current: ^rs.Workspace, binding: Binding, record: rs.Record, validate: Window_Validate, ctx: rawptr, scratch: ^rs.Workspace) -> (reason: Reason) {
 if current == nil || scratch == nil || current == scratch || validate == nil {return .Invalid}
 defer if reason != .None {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if binding.plan == nil || binding.identity != current.header.identity {return .Invalid}
 if record.identity != binding.identity {return .Identity_Mismatch}
 if record.expected != current.revision {return .Stale}
 if current.terminal.cause != .None {return .Frozen}
 if current.revision >= rs.MAX_REVISION {return .Limit}
 if reason = validate(ctx, current, record, scratch); reason != .None {return reason}
 // The successor must be exactly the record, or the cursor cannot be installed.
 if scratch.revision != record.revision || scratch.header != current.header {return .Invalid}
 return .None
}

// Appends one record of a window image. `request` is the event the host asked
// for, which keeps the Recover and Exhausted fences of `append`. Recovery uses
// window_recover. A failure never publishes a successor.
window_append :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, request: rs.Event, record: rs.Record, validate: Window_Validate, validate_ctx: rawptr, scratch: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if validate == nil || binding.mode != .Window || request.op == .Recover || request.reason == .Exhausted {result.status = {reason = .Invalid, phase = .Validate}; return}
 return append_internal(owner, token, stamp, current, binding, {}, rs.Command{event = request}, record, nil, nil, scratch, false, cancel, cancel_ctx, nil, validate, validate_ctx)
}

// Commits the one record that replaces reserved attempts after a takeover. The
// fence of the owner is released only after the record is selected.
window_recover :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, record: rs.Record, validate: Window_Validate, validate_ctx: rawptr, scratch: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Recovery_Result, successor: Stamp) {
 result.status.phase = .Validate
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {
  mem.zero_explicit(scratch, size_of(rs.Workspace))
  successor = {}
 }
 if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
 if binding.plan == nil || binding.plan != owner.plan || binding.mode != .Window || validate == nil {result.status.reason = .Invalid; return}
 // A takeover may also commit the higher-priority terminal stop or poll that
 // the decision chose instead of the plain recovery record.
 terminal_stop := record.terminal.cause != .None && (record.event.op == .Stop || record.event.op == .Poll)
 if record.event.op != .Recover && !terminal_stop {result.status.reason = .Invalid; return}
 if !owner.recovery_required {result.status.reason = .Invalid; return}
 result.commit, successor = append_internal(owner, token, stamp, current, binding, {}, rs.Command{event = {op = .Recover}}, record, nil, nil, scratch, true, cancel, cancel_ctx, nil, validate, validate_ctx)
 if result.status.reason == .None {owner.recovery_required = false; result.outcome = .Committed}
 return
}

// The window fold found nothing to replace. Revalidate the selected head and
// release the takeover fence without writing, as recover does for idle.
window_recover_idle :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Recovery_Result, successor: Stamp) {
 result.status.phase = .Validate
 if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
 if binding.plan == nil || binding.plan != owner.plan || binding.mode != .Window || !owner.recovery_required {result.status.reason = .Invalid; return}
 selected, checked := inspect(owner, token, stamp.identity, 0, {}, cancel, cancel_ctx)
 if checked.reason != .None {result.status = checked; return}
 if selected.mode != .Window {result.status.reason = .Identity_Mismatch; return}
 if reason := compare_head(stamp, selected); reason != .None {result.status.reason = reason; return}
 owner.recovery_required = false
 result.status.revision = stamp.revision
 result.revision, result.digest = stamp.revision, stamp.digest
 result.outcome = .Idle
 successor = stamp
 return
}

// Reopens a selected window image through the same checks as `rebuild`. The
// fold decides every semantic fact. A missing fold or a mode that differs from
// the selected image is refused before any workspace is exposed.
window_rebuild :: proc(owner: ^Owner, token: u64, expected: rs.Header, binding: Binding, checkpoint_revision: u64, checkpoint: Digest, reader: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, replay: Window_Replay, replay_ctx: rawptr, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Workspace, stamp: Stamp, status: Status) {
 checked := binding
 // Without a fold the shared core sees a window binding and a missing fold.
 if replay == nil {checked.mode = .Window}
 return rebuild_core(owner, token, expected, checked, checkpoint_revision, checkpoint, reader, ctx, a, b, cancel, cancel_ctx, nil, replay, replay_ctx)
}
