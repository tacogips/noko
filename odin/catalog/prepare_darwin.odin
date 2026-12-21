package catalog

import "core:mem"
import "core:time"
import "core:sys/posix"
import fp "../flowplan"

@(private)
Prepared_Revision :: struct {
 head: Head,
 restore: i64,
 revision, instance: Digest,
 bytes: []u8,
 fence: i32,
 allocator: mem.Allocator,
}

@(private)
release_prepared :: proc(items: []Prepared_Revision) {
 for &item in items {
  if item.bytes != nil { mem.zero_slice(item.bytes); delete(item.bytes, item.allocator) }
  if item.fence >= 0 { _ = posix.close(posix.FD(item.fence)) }
  item = Prepared_Revision{fence = -1}
 }
}

@(private)
prepare_decision_error :: proc(e: Decision_Error) -> Error {
 switch e {
 case .None: return .None
 case .Reserved: return .Reserved
 case .Missing: return .Missing
 case .Conflict: return .Conflict
 case .Pinned: return .In_Use
 case .Invalid_Target: return .Invalid_Target
 case .Full: return .Full
 }
 return .Corrupt
}

// Caller holds writer serialization and supplies the next available ordinal and
// trusted pin directory. The output slice has one entry per submitted item.
@(private)
prepare_change :: proc(o: ^Owner, change: Change, first_ordinal: i64, pin_parent: i32, pin_identity: File_Identity, out: []Prepared_Revision, a: mem.Allocator) -> Error {
 if o == nil || o.db == nil || o.quarantined || validate_change(change) != .None || len(out) != len(change.items) { return .Invalid_Input }
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 sqlite3_progress_handler(o.db, 1000, sql_progress, &guard)
 defer sqlite3_progress_handler(o.db, 0, nil, nil)
 if err := guard_check(&guard); err != .None { return err }
 if change.intent == .Import && (first_ordinal <= 0 || first_ordinal > 4096 || i64(len(change.items)) > 4097-first_ordinal) { return .Full }
 for item in change.items {
  if change.intent != .Import && (item.expected.authority != o.root.authority || item.expected.id != item.id || item.expected.sequence <= 0) { return .Invalid_Input }
 }
 for &item in out { item = Prepared_Revision{fence = -1, allocator = a} }
 // Resolve every head and transition before compiling any candidate.
 for item, i in change.items {
  if err := guard_check(&guard); err != .None { return err }
  head, exists, err := query_head(o, item.id)
  if err != .None { if guard.failure != .None { return guard.failure }; return err }
  expected := item.expected
  if change.intent == .Import { expected = Snapshot{authority = o.root.authority, id = item.id} }
  facts := Facts{exists = exists, ordinal = first_ordinal + i64(i), exclusive_fence = true, target_content_exists = true}
  decision := decide(head, change.intent, expected, facts)
  if decision.error != .None { return prepare_decision_error(decision.error) }
  out[i].head = decision.next
  if change.intent == .Restore {
   if item.target.authority != o.root.authority || item.target.id != item.id || item.target.sequence <= 0 { return .Invalid_Target }
   // Restore validates the target's content against the supplied inputs.
   loaded, le := load_snapshot(o, item.target, a, nil, item.inputs)
   if le == .Missing { return .Invalid_Target }
   if le != .None { return le }
   if loaded.kind == .Delete { release_snapshot(&loaded); return .Invalid_Target }
   out[i].bytes = loaded.bytes
   loaded.bytes = nil
   release_snapshot(&loaded)
   out[i].restore = item.target.sequence
  }
  if change.intent == .Delete {
   fd, pe := acquire_pin(pin_parent, pin_identity, head.ordinal, true)
   if pe != .None { return pe }
   out[i].fence = fd
  }
 }
 for item, i in change.items {
  if err := guard_check(&guard); err != .None { return err }
  if change.intent == .Delete { continue }
  if change.intent != .Restore {
   bytes, err := make([]u8, len(item.bytes), a)
   if err != nil { return .Out_Of_Memory }
   copy(bytes, item.bytes)
   out[i].bytes = bytes
  }
  plan, diagnostic, err := compile_candidate_inputs(item.id, out[i].bytes, item.inputs, candidate_caps(), a)
  if err != .None {
   if diagnostic.code == .Out_Of_Memory { return .Out_Of_Memory }
   return err
  }
  summary, ok := fp.summary(&plan)
  if ok { out[i].revision = summary.revision; out[i].instance = summary.instance }
  fp.release(&plan)
  if !ok { return .Invalid_Input }
 }
 return .None
}
