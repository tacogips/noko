package catalog

// Audited publications that start a new definition branch. One transaction
// upgrades the store to the audit layout, publishes the snapshot and records its
// event. catalog.apply stays unmarked. See
// docs/migration/noko-definition-history-query.md.

import "core:crypto/sha2"
import "core:mem"
import "core:time"
import host "../planhost"

// Ordered as the stored event operations from SEED_OPERATION.
Publication_Kind :: enum u8 { Seed, Patch, Restore, Force }

// Strings and bytes are borrowed for the call. version and revision fence the
// live cursor and head and are zero for a seed. target is the restored sequence.
// document is empty for a restore.
Definition_Publication :: struct {
 kind: Publication_Kind,
 id: string,
 version, revision, target: i64,
 request: Request_ID,
 document: []u8,
 reason, actor, actor_kind, evidence: string,
 inputs: host.Inputs,
}

@(private = "file")
publication_change :: proc(authority: [16]u8, req: Definition_Publication, items: []Change_Item) -> Change {
 items[0] = {id = req.id, inputs = req.inputs}
 intent := Intent.Update
 switch req.kind {
 case .Seed:
  intent = .Import
  items[0].bytes = req.document
 case .Patch, .Force:
  items[0].expected = {authority = authority, id = req.id, sequence = req.revision}
  items[0].bytes = req.document
 case .Restore:
  intent = .Restore
  items[0].expected = {authority = authority, id = req.id, sequence = req.revision}
  items[0].target = {authority = authority, id = req.id, sequence = req.target}
 }
 return {intent = intent, items = items, reason = req.reason}
}

// Rights and syntax first, then a fingerprint over every admitted input.
@(private = "file")
publication_fingerprint :: proc(authority: [16]u8, caller: Caller, req: Definition_Publication, change: Change) -> (out: Digest, err: Error) {
 if !caller.read { return {}, .Unauthorized }
 base := change_fingerprint(authority, caller, req.request, change) or_return
 if !valid_edit_labels(req.reason, req.actor, req.actor_kind, req.evidence) { return {}, .Invalid_Input }
 if req.kind == .Seed {
  if req.version != 0 || req.revision != 0 { return {}, .Invalid_Input }
 } else if req.version <= 0 || req.revision <= 0 {
  return {}, .Invalid_Input
 }
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-publication-1"))
 base_copy := base
 sha2.update(&ctx, base_copy[:])
 kind := [1]u8{u8(req.kind) + 1}
 sha2.update(&ctx, kind[:])
 hash_u64(&ctx, u64(req.version))
 hash_u64(&ctx, u64(req.revision))
 for part in ([3]string{req.actor, req.actor_kind, req.evidence}) { hash_bytes(&ctx, transmute([]u8)part) }
 sha2.final(&ctx, out[:])
 return
}

// The named cursor version and head revision must both be current.
@(private = "file")
check_publication_fence :: proc(o: ^Owner, req: Definition_Publication, a: mem.Allocator) -> (err: Error) {
 head, exists := query_head(o, req.id) or_return
 if req.kind == .Seed { return .Conflict if exists else .None }
 if !exists || !head.live { return .Missing }
 if !head.user_owned || head.claimed { return .Reserved }
 if head.key.sequence != req.revision { return .Conflict }
 branch := load_branch(o, head, a) or_return
 defer delete(branch.entries, a)
 return .None if branch.entries[branch.index] == req.version else .Conflict
}

// Publish once. An exact retry returns the original version and revision and
// writes nothing. document is present only with the source right.
publish_definition :: proc(o: ^Owner, caller: Caller, req: Definition_Publication, a: mem.Allocator) -> (result: Definition_Result, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 items: [1]Change_Item
 change := publication_change(o.root.authority, req, items[:])
 fingerprint := publication_fingerprint(o.root.authority, caller, req, change) or_return
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 guard_check(&guard) or_return
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 sql_execute(o.db, "BEGIN IMMEDIATE") or_return
 active := true
 prepared := [1]Prepared_Revision{{fence = -1, allocator = a}}
 candidate, failure := publish_definition_in_transaction(o, caller, req, change, fingerprint, a, &guard, &active, prepared[:])
 completion := Error.None
 if active { completion = sql_rollback(o.db) }
 release_prepared(prepared[:])
 if completion != .None {
  o.quarantined = true
  release_definition_result(&candidate)
  return {}, .Unknown
 }
 if failure != .None { release_definition_result(&candidate); return {}, failure }
 return candidate, .None
}

@(private)
publish_definition_in_transaction :: proc(o: ^Owner, caller: Caller, req: Definition_Publication, change: Change, fingerprint: Digest, a: mem.Allocator, guard: ^Operation_Guard, active: ^bool, prepared: []Prepared_Revision) -> (result: Definition_Result, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 version, revision, found := replay_event(o, caller.principal, req.request, fingerprint) or_return
 if found {
  content := load_member(o, req.id, version, req.inputs, a) or_return
  defer release_snapshot(&content)
  result.version, result.revision, result.replayed = version, revision, true
  copy_document(&result, caller, content.bytes, a) or_return
  return result, .None
 }
 check_publication_fence(o, req, a) or_return
 ids: i64 = 1 if req.kind == .Seed else 0
 limits := load_limits(o.db, 1, ids) or_return
 pin_identity := File_Identity{device = o.root.device, inode = o.root.inode}
 prepare_change(o, change, limits.max_ordinal + 1, o.root.store_fd, pin_identity, prepared, a) or_return
 heads := [1]Head{prepared[0].head}
 receipt := receipt_from_heads(req.request, change.intent, limits.high_water + 1, heads[:], a) or_return
 defer release_receipt(&receipt)
 from := layout_of(o.db) or_return
 if !from.audit {
  // Missing extensions and retention records come first.
  if !from.retention {
   upgrade_activation(o.db, o.root.authority, from, RETENTION_LAYOUT, true) or_return
   from = RETENTION_LAYOUT
  }
  upgrade_activation(o.db, o.root.authority, from, AUDIT_LAYOUT, true) or_return
 }
 sequence := prepared[0].head.key.sequence
 result.version, result.revision = sequence, sequence
 copy_document(&result, caller, prepared[0].bytes, a) or_return
 publish_prepared(o, caller, change, fingerprint, prepared, receipt, limits.high_water) or_return
 insert_definition_event(o, {
  principal = caller.principal, actor = req.actor, actor_kind = req.actor_kind, annotation = req.evidence,
  id = req.id, commit = receipt.commit, sequence = sequence, operation = SEED_OPERATION + i64(req.kind),
  prior = req.version, version = sequence, prior_revision = req.revision,
 }) or_return
 check_layout(o.db, o.root.authority) or_return
 commit_publication(o, guard, active) or_return
 o.activation = true
 return result, .None
}
