package agentquota

import "core:sync"

// These private operations are shared by acquisition transports. The caller
// owns a claimed slot until finish, even after selection is revoked.
@(private)
claim :: proc(r: ^Reader, ticket: Ticket) -> (int, Code) {
 sync.atomic_mutex_lock(&r.mutex)
 defer sync.atomic_mutex_unlock(&r.mutex)
 if r.phase == .Empty || r.ticket != ticket { return -1, .Superseded }
 if r.claimed { return -1, .Already_Claimed }
 if r.cause == .Cancelled { return -1, .Cancelled }
 if r.phase != .Pending { return -1, .Already_Claimed }
 for i in 0..<len(r.slots) {
  if !r.slots[i].active {
   r.slots[i] = Slot{active = true, ticket = ticket, grant = r.grant, request = r.request, clock = r.clock, start_ms = r.start_ms, last_ms = r.last_ms}
   r.phase = .Running
   r.claimed = true
   return i, .Ok
  }
 }
 return -1, .Busy
}

// Sample while locked. The first stop reason wins until physical return.
@(private)
checkpoint_locked :: proc(r: ^Reader, slot: ^Slot, receipt: ^u64 = nil) -> Code {
 if r.phase == .Empty || r.ticket != slot.ticket { return .Superseded }
 if r.cause != .In_Progress { return r.cause }
 now, utc, ok := slot.clock.sample(slot.clock.ctx)
 code := Code.In_Progress
 if !ok || now < slot.last_ms || now < slot.start_ms { code = .Clock_Error
 } else if now >= slot.grant.expiry_ms { code = .Expired_Grant
 } else if now - slot.start_ms >= slot.request.budget_ms { code = .Timeout }
 if ok && now >= slot.last_ms { slot.last_ms = now }
 if code != .In_Progress { r.cause = code }
 if code == .In_Progress && receipt != nil { receipt^ = utc }
 return code
}

// Receipt and admission are sampled together under the same reader lock.
@(private)
receipt_checkpoint :: proc(r: ^Reader, index: int, ticket: Ticket) -> (u64, Code) {
 sync.atomic_mutex_lock(&r.mutex)
 defer sync.atomic_mutex_unlock(&r.mutex)
 if index < 0 || index >= len(r.slots) || !r.slots[index].active || r.slots[index].ticket != ticket { return 0, .Superseded }
 receipt: u64
 code := checkpoint_locked(r, &r.slots[index], &receipt)
 return receipt, code
}

@(private)
checkpoint :: proc(r: ^Reader, index: int, ticket: Ticket) -> Code {
 sync.atomic_mutex_lock(&r.mutex)
 defer sync.atomic_mutex_unlock(&r.mutex)
 if index < 0 || index >= len(r.slots) || !r.slots[index].active || r.slots[index].ticket != ticket { return .Superseded }
 return checkpoint_locked(r, &r.slots[index])
}

// Finish is called only after transport cleanup; a stale owner frees only its
// own slot and cannot affect the current selection.
@(private)
finish :: proc(r: ^Reader, index: int, ticket: Ticket, candidate: Outcome) -> Outcome {
 sync.atomic_mutex_lock(&r.mutex)
 defer sync.atomic_mutex_unlock(&r.mutex)
 if index < 0 || index >= len(r.slots) || !r.slots[index].active || r.slots[index].ticket != ticket { return Outcome{code = .Superseded, cleanup = candidate.cleanup} }
 code := checkpoint_locked(r, &r.slots[index])
 r.slots[index] = {}
 if code == .Superseded { return Outcome{code = code, cleanup = candidate.cleanup} }
 result := candidate
 if code != .In_Progress { result = Outcome{code = code, cleanup = candidate.cleanup} }
 if result.code == .Ok && (result.cleanup.lost || result.cleanup.overrun || result.cleanup.reap_failed) { result = Outcome{code = .Cleanup_Failed, cleanup = result.cleanup} }
 if result.code != .Ok { result.snapshot = {} }
 r.phase = .Terminal
 r.cause = result.code
 r.outcome = result
 return result
}

// Latch a detected transport failure before potentially lengthy cleanup.
@(private)
latch_failure :: proc(r: ^Reader, index: int, ticket: Ticket, code: Code) {
 sync.atomic_mutex_lock(&r.mutex)
 defer sync.atomic_mutex_unlock(&r.mutex)
 if index >= 0 && index < len(r.slots) && r.slots[index].active && r.slots[index].ticket == ticket && r.ticket == ticket && r.cause == .In_Progress {
  r.cause = code
 }
}

@(private)
remaining_wait :: proc(r: ^Reader, index: int, ticket: Ticket) -> u64 {
 sync.atomic_mutex_lock(&r.mutex)
 defer sync.atomic_mutex_unlock(&r.mutex)
 if index < 0 || index >= len(r.slots) || !r.slots[index].active || r.slots[index].ticket != ticket || r.ticket != ticket || r.cause != .In_Progress { return 0 }
 s := &r.slots[index]
 if s.last_ms < s.start_ms || s.last_ms >= s.grant.expiry_ms || s.last_ms - s.start_ms >= s.request.budget_ms { return 0 }
 return min(u64(10), min(s.grant.expiry_ms - s.last_ms, s.request.budget_ms - (s.last_ms - s.start_ms)))
}
