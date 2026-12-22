package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Recovery never authorizes a launch. A non-idle decision opens the gate only
// after its record has passed the same publication barriers as any append.
recover :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, scratch: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Recovery_Result, successor: Stamp) {
 result.status.phase = .Validate
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 // Do not expose stale provisional data on early rejection, but never wipe
 // either the caller's current head or the owner's actual live head.
 defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {
  mem.zero_explicit(scratch, size_of(rs.Workspace))
  successor = {}
 }
 if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
 if binding.plan == nil || binding.plan != owner.plan || binding.mode != .Normal {result.status.reason = .Invalid; return}
 if !owner.recovery_required {result.status.reason = .Invalid; return}
 decision, reason := prepare_recovery(current, binding, sample, scratch)
 if reason != .None {result.status.reason = reason; return}
 // A prepared workspace is provisional until publication succeeds. Even if
 // append rejects before its own cleanup is installed, it must not escape.
 defer if decision.status == .Prepared && result.outcome != .Committed {
  mem.zero_explicit(scratch, size_of(rs.Workspace))
 }
 if decision.status == .Idle {
  // Revalidate the selected head before releasing the takeover fence. A
  // cursor describes the earlier rebuild, not a fresh check of the journal.
  selected, checked := inspect(owner, token, stamp.identity, 0, {}, cancel, cancel_ctx)
  if checked.reason != .None {result.status = checked; return}
  if reason = compare_head(stamp, selected); reason != .None {result.status.reason = reason; return}
  owner.recovery_required = false
  result.status.revision = stamp.revision
  result.revision, result.digest = stamp.revision, stamp.digest
  result.outcome = .Idle
  successor = stamp
  return
 }
 result.commit, successor = append_internal(owner, token, stamp, current, binding, sample, {event = {op = .Recover}}, decision.record, nil, nil, scratch, true, cancel, cancel_ctx)
 if result.status.reason == .None {owner.recovery_required = false; result.outcome = .Committed}
 return
}
