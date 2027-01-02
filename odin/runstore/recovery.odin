package runstore

import rs "../runstate"
import "core:mem"

// Compute the mandatory takeover decision from the committed head. A prepared
// decision is only a proposal: it must be committed before the gate opens.
// Idle is safe only when runstate confirms that no active entries remain.
@(private)
prepare_recovery :: proc(current: ^rs.Workspace, binding: Binding, sample: rs.Sample, scratch: ^rs.Workspace) -> (decision: rs.Decision, reason: Reason) {
 if current == nil || scratch == nil || current == scratch {return {}, .Invalid}
 defer if reason != .None || decision.status != .Prepared {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if binding.plan == nil {return {}, .Invalid}
 if current.header.identity != binding.identity {return {}, .Identity_Mismatch}
 decision = rs.prepare(current, binding.plan, binding.identity, current.revision, sample, {event = {op = .Recover}}, scratch)
 #partial switch decision.status {
 case .Prepared: return decision, .None
 case .Idle:
  // A pending durable question parks its sole reservation. Recovery is Idle.
  // A version two open dispatch stays pending. Takeover writes nothing for it
  // and rebuild already fenced scheduling through the owner.
  if current.active_n != 0 && current.wait.phase != .Pending && rs.project(current) != .Paused_Uncertain {return {}, .Invalid}
  return decision, .None
 case .Frozen: return decision, .Frozen
 case: return {}, .Invalid
 }
}
