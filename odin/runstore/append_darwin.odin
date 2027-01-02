package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Only the consumer that tests/publication_link.py builds sets this. No shipped
// or checked package build does.
RUNSTORE_CUT_PAUSE :: #config(RUNSTORE_CUT_PAUSE, false)

when RUNSTORE_CUT_PAUSE {
 // When the environment names this point and revision, say so on standard
 // output and wait to be killed. The process never goes on: a release or an
 // end of input exits, so a cut that was not a kill is seen as one.
 cut_pause :: proc(point: string, revision: u64) {
  asked := posix.getenv("RUNSTORE_CUT")
  if asked == nil {return}
  want: [64]u8
  n := copy(want[:], point)
  want[n] = ' '
  n += 1
  digits: [20]u8
  at := len(digits)
  for value := revision;; value /= 10 {
   at -= 1
   digits[at] = '0'+u8(value%10)
   if value < 10 {break}
  }
  n += copy(want[n:], digits[at:])
  if string(asked) != string(want[:n]) {return}
  line: [80]u8
  m := copy(line[:], "paused ")
  m += copy(line[m:], want[:n])
  line[m] = '\n'
  if posix.write(1, raw_data(line[:]), uint(m+1)) != m+1 {posix._exit(71)}
  b: [1]u8
  for posix.read(0, raw_data(b[:]), 1) < 0 && posix.errno() == .EINTR {}
  posix._exit(70)
 }
}

// Selection is rename plus both post-rename barriers. Package tests inject
// failures through this seam; production always uses native_select. The type
// is private so no external importer can substitute a no-op selection.
@(private)
Select_Fn :: #type proc "contextless" (dir, pinned: i32) -> Reason

@(private)
native_select :: proc "contextless" (dir, pinned: i32) -> Reason {
 if posix.renameat(posix.FD(dir), "pending", posix.FD(dir), "journal") != .OK {return .IO}
 when RUNHOST_DRIVER {
  probe_cut("select_renamed")
  if probe_fault("select_sync") {return .IO}
 }
 if posix.fsync(posix.FD(dir)) != .OK {return .IO}
 when RUNHOST_DRIVER {probe_cut("select_directory")}
 if fullsync(pinned) != .None {return .IO}
 when RUNHOST_DRIVER {probe_cut("select_volume")}
 return .None
}

// Append publishes only the exact transition recomputed from the live cursor.
// On an indeterminate selection the owner is poisoned; reopening is required.
append :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, command: rs.Command, record: rs.Record, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if command.event.op == .Recover || command.event.op == .Reconcile || command.event.reason == .Exhausted {result.status = {reason = .Invalid, phase = .Validate}; return}
 return append_internal(owner, token, stamp, current, binding, sample, command, record, reader, ctx, scratch, false, cancel, cancel_ctx)
}

// Private publication core shared by append and recover. Package tests
// inject selection failures through select_fn; external callers can only
// reach it through append/recover, which enforce the Recover/Exhausted
// guards and the takeover recovery fence.
@(private)
append_internal :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, command: rs.Command, record: rs.Record, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace, recovery: bool, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, select_fn: Select_Fn = nil, window: Window_Validate = nil, window_ctx: rawptr = nil, watch: Watch_Append = {}) -> (result: Commit_Result, successor: Stamp) {
 result.status.phase = .Validate
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 // successor is assigned only on success. A defer cannot clear a returned value.
 defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
 watched := current.header.watch != .Off
 if watched != (watch.visit != nil) || binding.plan == nil || binding.plan != owner.plan ||
    (binding.mode == .Window) != (window != nil) ||
    (watched && !watch_binding_matches(current.header, binding)) ||
    (!watched && !format_valid(binding.contract, binding.mode, current.header.monitored, current.header.commands)) {
  result.status.reason = .Invalid; return
 }
 kind := Entry_Kind.Watch_Image if watched else Entry_Kind.Image
 if owner.cursor == max(u64) {result.status.reason = .Limit; return}
 if owner.recovery_required && !recovery && !(command.event.op == .Stop && command.event.reason == .Clock_Lost) {result.status.reason = .Invalid; return}
 // The binding, the workspace and the image must all name one contract.
 if binding.contract != workspace_contract(current) {result.status.reason = .Identity_Mismatch; return}
 // An open dispatch from an earlier owner is uncertain. Nothing may schedule,
 // progress or settle around it. Only a stop, recovery or the one reconcile
 // entry can commit. Reconcile reaches here only through reconcile().
 if owner.paused_uncertain && command.event.op != .Stop && command.event.op != .Recover && command.event.op != .Reconcile {result.status.reason = .Invalid; return}
 if command.event.op == .Reconcile && (!recovery || !owner.paused_uncertain) {result.status.reason = .Invalid; return}
 dir, opened := open_run_directory(owner, token, stamp.identity.run_id)
 if opened.reason != .None {result.status = opened; return}
 defer if result.status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
 defer owner_release_fd(owner, dir)
 source, reason := open_selected_image(dir, owner.root_device, owner.root_uid, kind)
 if reason != .None {result.status.reason = reason; return}
 defer owner_release_fd(owner, source)
 // Only an ordinary window append on the very cursor that verified it.
 known: Maybe(Verified_Tail)
 if tail := owner.verified; window != nil && !recovery && tail.live && tail.stamp == stamp && tail.head == current &&
    tail.header == current.header && tail.summary.mode == binding.mode && tail.summary.contract == binding.contract {
  known = tail
 }
 header := current.header
 selected: Summary
 pin: Window_Pin
 if watched {
  observed, why := inspect_watch_opened(owner, token, dir, source, header, accept_watch_envelope, nil, cancel, cancel_ctx)
  if why != .None {result.status.reason = why; return}
  selected = {identity = observed.identity, revision = observed.revision, digest = observed.digest, mode = binding.mode}
 } else {
  valid: Reason
  header, selected, pin, valid = validate_selected_once(dir, source, owner.root_device, owner.root_uid, cancel, cancel_ctx, known)
  if valid != .None {result.status.reason = valid; return}
  if header != current.header || selected.mode != binding.mode || selected.contract != binding.contract {result.status.reason = .Identity_Mismatch; return}
 }
 if reason = compare_head(stamp, selected); reason != .None {result.status.reason = reason; return}
 if window != nil {
  reason = validate_window_transition(current, binding, record, window, window_ctx, scratch)
 } else {
  reason = validate_append_transition(current, binding, sample, command, record, reader, ctx, scratch)
 }
 if reason != .None {result.status.reason = reason; return}
 meta, ok := fd_metadata(source)
 if !ok {result.status.reason = .IO; return}
 if reason = cleanup_pending(dir, source, owner.root_device, owner.root_uid, owner, token, stamp.identity.run_id, true, kind); reason != .None {
  if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = reason; return
 }
 result.status.phase = .Stage
 fd, created := create_pending(dir, owner.root_device, owner.root_uid)
 if created != .None {result.status.reason = created; return}
 writer_open := true
 defer if writer_open {_ = owner_close_fd(owner, fd)}
 summary: Summary
 staged: Reason
 if watched {
  summary, staged = stage_watch_append(source, fd, header, stamp, binding.mode, record, watch.evidence, cancel, cancel_ctx)
 } else {
  summary, staged = stage_append(source, fd, meta.size, selected, record, native_transfer, cancel, cancel_ctx, Scanned{header, pin})
 }
 if staged != .None {result.status.reason = staged; return}
 result.revision, result.digest = summary.revision, summary.digest
 result.status.phase = .Sync
 candidate_pin: Window_Pin
 // The facts of the live cursor also cover the prefix of the candidate. They
 // are the ones the selection above matched against the selected image.
 prior: Maybe(Verified_Tail)
 if tail, have := known.?; have && tail.summary == selected && tail.pin == pin {prior = tail}
 if reason = prepare_pending(dir, fd, owner.root_device, owner.root_uid, header, summary, cancel, cancel_ctx, pin_out = &candidate_pin, prior = prior, watch = watch); reason != .None {
  if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = reason; return
 }
 candidate, found := fd_metadata(fd)
 if !found {result.status.reason = .IO; return}
 written := owner_close_fd(owner, fd)
 writer_open = false
 if !written {result.status.reason = .IO; return}
 pinned, pin_reason := reopen_pending(dir)
 if pin_reason != .None {
  if pin_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = pin_reason; return
 }
 defer owner_release_fd(owner, pinned)
 pinned_meta, pinned_ok := fd_metadata(i32(pinned))
 name, _ := run_name(stamp.identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if reason = validate_owner_binding(owner, token); reason != .None {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = reason; return
 }
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) || !pinned_ok || !same_inode(candidate, pinned_meta) || candidate.size != pinned_meta.size ||
    !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, source, "journal", kind, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, i32(pinned), "pending", kind, owner.root_device, owner.root_uid) {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Ownership_Lost; return
 }
 // Cancellation is sampled until publication starts; once renameat is
 // attempted the commit outcome must be determined, never abandoned.
 if (cancel != nil && cancel(cancel_ctx)) || (watch.before_select != nil && watch.before_select(watch.select_ctx)) {
  result.status.phase = .Select; result.status.reason = .Cancelled; return
 }
 when RUNSTORE_CUT_PAUSE {cut_pause("staged", summary.revision)}
 result.status.phase = .Select
 if select_fn != nil {
  if select_fn(dir, i32(pinned)) != .None {
   owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
  }
 } else if native_select(dir, i32(pinned)) != .None {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
 }
 when RUNSTORE_CUT_PAUSE {cut_pause("selected", summary.revision)}
 result.status.phase = .Acknowledge
 installed, refused := install_cursor(owner, token, i32(posix.getpid()), scratch, summary)
 if refused != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
 owner.plan = binding.plan
 if !watched && summary.mode == .Window && summary.terminal.cause == .None {
  owner.verified = {live = true, stamp = installed, head = scratch, header = header, summary = summary, pin = candidate_pin}
 }
 if summary.terminal.cause != .None {owner.paused_uncertain = false}
 result.status.revision = summary.revision
 successor = installed
 return
}
