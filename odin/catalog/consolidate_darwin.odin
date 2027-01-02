package catalog

import "core:crypto/sha2"
import "core:mem"
import "core:time"
import fp "../flowplan"
import host "../planhost"

CONSOLIDATE_REASON :: "consolidated"

Consolidate_Source :: struct { id: string, expected: Snapshot }

// Sources and bytes are borrowed for the call. Deactivation is the only retire
// mode. The replacement ID comes from the admitted plan.
Consolidation :: struct {
 sources: []Consolidate_Source,
 bytes: []u8,
 activate: bool,
}

@(private)
consolidation_fingerprint :: proc(authority: [16]u8, principal, replacement: string, request: Consolidation) -> Digest {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-catalog-consolidate-1"))
 authority_copy := authority
 sha2.update(&ctx, authority_copy[:])
 hash_bytes(&ctx, transmute([]u8)principal)
 hash_u32(&ctx, u32(len(request.sources)))
 for source in request.sources {
  hash_bytes(&ctx, transmute([]u8)source.id)
  expected := source.expected.authority
  sha2.update(&ctx, expected[:])
  hash_u64(&ctx, u64(source.expected.sequence))
 }
 hash_bytes(&ctx, transmute([]u8)replacement)
 hash_bytes(&ctx, request.bytes)
 // Retire mode deactivate, then the requested activation.
 flags := [2]u8{1, u8(int(request.activate))}
 sha2.update(&ctx, flags[:])
 hash_bytes(&ctx, transmute([]u8)string(CONSOLIDATE_REASON))
 out: Digest
 sha2.final(&ctx, out[:])
 return out
}

@(private)
consolidation_error :: proc(refusal: Consolidation_Refusal) -> Error {
 switch refusal {
 case .None: return .None
 case .Denied: return .Unauthorized
 case .Bad_Count, .Invalid_Id, .Duplicate, .Overlap: return .Invalid_Input
 case .Reserved: return .Reserved
 case .Full: return .Full
 case .Missing: return .Missing
 case .Conflict: return .Conflict
 }
 return .Corrupt
}

@(private)
Admitted_Replacement :: struct {
 id: [MAX_ID_BYTES]u8,
 id_len: int,
 revision, instance: Digest,
}

// Registration admission with the exact empty inputs. No plan is launched.
@(private)
admit_replacement :: proc(bytes: []u8, a: mem.Allocator) -> (Admitted_Replacement, Error) {
 if len(bytes) == 0 || len(bytes) > MAX_ITEM_BYTES { return {}, .Invalid_Input }
 result: Admitted_Replacement
 {
  plan, diagnostic := host.open_inputs(bytes, {}, candidate_caps(), a)
  if diagnostic.code != .None { return {}, .Out_Of_Memory if diagnostic.code == .Out_Of_Memory else .Invalid_Input }
  defer fp.release(&plan)
  summary, ok := fp.summary(&plan)
  if !ok || !valid_id(summary.id) { return {}, .Invalid_Input }
  result.id_len = len(summary.id)
  copy(result.id[:], summary.id)
 }
 plan, diagnostic, err := compile_candidate_inputs(string(result.id[:result.id_len]), bytes, {}, candidate_caps(), a)
 if err != .None { return {}, .Out_Of_Memory if diagnostic.code == .Out_Of_Memory else err }
 defer fp.release(&plan)
 summary, ok := fp.summary(&plan)
 if !ok { return {}, .Invalid_Input }
 result.revision = summary.revision
 result.instance = summary.instance
 return result, .None
}

// consolidate publishes one replacement, deactivates every selected source and
// records one receipt in a single transaction. The receipt lists the
// replacement first and then the sources in submitted order.
consolidate :: proc(o: ^Owner, caller: Caller, key: Request_ID, request: Consolidation, a: mem.Allocator) -> (Receipt, Error) {
 if !valid_principal(caller.principal) || !caller.author || !caller.consolidate { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || key == (Request_ID{}) { return {}, .Invalid_Input }
 count := len(request.sources)
 if count < CONSOLIDATE_MIN_SOURCES || count > CONSOLIDATE_MAX_SOURCES { return {}, .Invalid_Input }
 for source, i in request.sources {
  if !valid_id(source.id) || source.expected.id != source.id || source.expected.authority != o.root.authority || source.expected.sequence < 0 { return {}, .Invalid_Input }
  for previous in request.sources[:i] { if previous.id == source.id { return {}, .Invalid_Input } }
 }
 replacement, admit_err := admit_replacement(request.bytes, a)
 if admit_err != .None { return {}, admit_err }
 replacement_id := string(replacement.id[:replacement.id_len])
 for source in request.sources { if source.id == replacement_id { return {}, .Invalid_Input } }
 fingerprint := consolidation_fingerprint(o.root.authority, caller.principal, replacement_id, request)
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 if err := guard_check(&guard); err != .None { return {}, err }
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 loaded: [CONSOLIDATE_MAX_SOURCES]Loaded_Snapshot
 defer for &snapshot in loaded { release_snapshot(&snapshot) }
 _ = durability_fault("consolidate-before-begin-v1")
 if err := sql_execute(o.db, "BEGIN IMMEDIATE"); err != .None { return {}, err }
 active := true
 defer if active { if sql_rollback(o.db) != .None { o.quarantined = true } }
 if err := sql_check_authority(o.db, o.root.authority); err != .None { return {}, err }
 if err := check_layout(o.db, o.root.authority); err != .None { return {}, err }
 // The request lookup precedes every head comparison, so an exact retry
 // returns the original receipt after later edits.
 replay, replay_err := query_receipt(o, caller, key, &fingerprint, a)
 if replay_err == .None {
  if sql_rollback(o.db) != .None { o.quarantined = true; release_receipt(&replay); active = false; return {}, .Unknown }
  active = false
  return replay, .None
 }
 if replay_err != .Missing { return {}, replay_err }
 limits, limit_err := load_limits(o.db, i64(count)+1, 1)
 if limit_err != .None { return {}, limit_err }
 states: [CONSOLIDATE_MAX_SOURCES]Consolidation_Source_State
 // Sequence zero is a stable origin. It binds the head under this lock. A
 // supplied sequence is never replaced, and the receipt keeps what was sent.
 bound: [CONSOLIDATE_MAX_SOURCES]Snapshot
 for source, i in request.sources {
  head, exists, err := query_head(o, source.id)
  if err != .None { return {}, err }
  bound[i] = source.expected
  if source.expected.sequence == 0 && exists { bound[i] = head.key }
  states[i] = {expected = bound[i], head = head, exists = exists}
 }
 _, replacement_exists, head_err := query_head(o, replacement_id)
 if head_err != .None { return {}, head_err }
 decision := decide_consolidation({
  authority = o.root.authority, granted = true,
  replacement_id = replacement_id, replacement_exists = replacement_exists,
  ordinal = limits.max_ordinal+1, history = limits.history_count, identities = limits.id_count,
  sources = states[:count],
 })
 if decision.refusal != .None { return {}, consolidation_error(decision.refusal) }
 // Every source must be intact before any row changes.
 total := len(request.bytes)
 for source, i in request.sources {
  snapshot, err := load_snapshot(o, bound[i], a)
  if err != .None { return {}, err }
  loaded[i] = snapshot
  if snapshot.tag == 2 { return {}, .Unsupported }
  if snapshot.kind == .Delete { return {}, .Missing }
  total += len(snapshot.bytes)
  if total > default_limits().max_total_bytes { return {}, .Full }
  if _, err2 := load_facts(o.db, source.id, bound[i].sequence); err2 != .None { return {}, err2 }
 }
 heads: [CONSOLIDATE_MAX_SOURCES+1]Head
 heads[0] = decision.replacement
 copy(heads[1:], decision.retired[:count])
 commit := limits.high_water+1
 receipt, receipt_err := receipt_from_heads(key, .Consolidate, commit, heads[:count+1], a)
 if receipt_err != .None { return {}, receipt_err }
 success := false
 defer if !success { release_receipt(&receipt) }
 // A base store becomes version 2. A store with another extension becomes joint.
 from, from_err := layout_of(o.db)
 if from_err != .None { return {}, from_err }
 target := layout_after(from, .Consolidation)
 if err := upgrade_activation(o.db, o.root.authority, from, target, true); err != .None { return {}, err }
 if err := append_snapshot(o, heads[0], .Consolidate, 0, commit, replacement.revision, replacement.instance, request.bytes); err != .None { return {}, err }
 if err := insert_activation(o.db, replacement_id, 1, request.activate, .Replacement, commit); err != .None { return {}, err }
 if target.marker {
  if err := set_head_active(o.db, replacement_id, request.activate); err != .None { return {}, err }
 }
 _ = durability_fault("consolidate-after-replacement-v1")
 for i in 0..<count {
  head := heads[i+1]
  if err := guard_check(&guard); err != .None { return {}, err }
  if err := append_snapshot(o, head, .Consolidate, 0, commit, loaded[i].revision, loaded[i].instance, loaded[i].bytes); err != .None { return {}, err }
  if err := insert_activation(o.db, head.key.id, head.key.sequence, false, .Retired, commit); err != .None { return {}, err }
  if target.marker {
   if err := set_head_active(o.db, head.key.id, false); err != .None { return {}, err }
  }
  _ = durability_fault("consolidate-between-sources-v1")
 }
 if err := advance_commit(o.db, limits.high_water); err != .None { return {}, err }
 _ = durability_fault("consolidate-before-receipt-v1")
 if err := insert_receipt(o, caller.principal, fingerprint, CONSOLIDATE_REASON, receipt); err != .None { return {}, err }
 _ = durability_fault("consolidate-after-receipt-v1")
 if err := guard_check(&guard); err != .None { return {}, err }
 if err := check_layout(o.db, o.root.authority); err != .None { return {}, err }
 if err := sql_check_authority(o.db, o.root.authority); err != .None { return {}, err }
 _ = sqlite3_commit_hook(o.db, sql_commit_hook, &guard)
 defer _ = sqlite3_commit_hook(o.db, nil, nil)
 _ = durability_fault("consolidate-before-commit-v1")
 if err := sql_execute(o.db, "COMMIT"); err != .None { o.quarantined = true; _ = sql_rollback(o.db); active = false; return {}, .Unknown }
 active = false
 o.activation = target.marker
 _ = durability_fault("consolidate-after-commit-v1")
 success = true
 return receipt, .None
}
