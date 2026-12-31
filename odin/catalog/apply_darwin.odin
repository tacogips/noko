package catalog

import "core:mem"
import "core:time"

// apply publishes a complete batch and its durable receipt in one transaction.
apply :: proc(o: ^Owner, caller: Caller, key: Request_ID, change: Change, a: mem.Allocator) -> (Receipt, Error) {
 return apply_expected_active(o, caller, key, change, nil, a)
}

// The desktop replacement uses the state it showed, even when activation
// changes at the same sequence. Receipt replays precede the precondition.
apply_expected_active :: proc(o: ^Owner, caller: Caller, key: Request_ID, change: Change, expected_active: Maybe(bool), a: mem.Allocator) -> (Receipt, Error) {
 if _, checked := expected_active.?; checked && (change.intent != .Update || len(change.items) != 1) { return {}, .Invalid_Input }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 fingerprint, err := change_fingerprint(o.root.authority, caller, key, change)
 if err != .None { return {}, err }
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 if err = guard_check(&guard); err != .None { return {}, err }
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 prepared: [8]Prepared_Revision
 for &p in prepared { p.fence = -1 }
 defer release_prepared(prepared[:len(change.items)])
 _ = durability_fault("apply-before-begin-v1")
 if err = sql_execute(o.db, "BEGIN IMMEDIATE"); err != .None { return {}, err }
 active := true
 defer if active { if sql_rollback(o.db) != .None { o.quarantined = true } }
 if err = sql_check_authority(o.db, o.root.authority); err != .None { return {}, err }
 if err = check_layout(o.db, o.root.authority); err != .None { return {}, err }
 replay, re := query_receipt(o, caller, key, &fingerprint, a)
 if re == .None {
  if sql_rollback(o.db) != .None { o.quarantined = true; release_receipt(&replay); active = false; return {}, .Unknown }
  active = false
  return replay, .None
 }
 if re != .Missing { return {}, re }
 if was_active, checked := expected_active.?; checked {
  head, exists, head_error := query_head(o, change.items[0].id)
  if head_error != .None { return {}, head_error }
  if !exists || !head.live || head.inactive == was_active { return {}, .Conflict }
 }
 ids: i64
 if change.intent == .Import { ids = i64(len(change.items)) }
 limits, le := load_limits(o.db, i64(len(change.items)), ids)
 if le != .None { return {}, le }
 // The store directory is the trusted parent for ordinal pin files.
 pin_identity := File_Identity{device = o.root.device, inode = o.root.inode}
 err = prepare_change(o, change, limits.max_ordinal+1, o.root.store_fd, pin_identity, prepared[:len(change.items)], a)
 if err != .None { return {}, err }
 heads: [8]Head
 for p, i in prepared[:len(change.items)] { heads[i] = p.head }
 receipt, rerr := receipt_from_heads(key, change.intent, limits.high_water+1, heads[:len(change.items)], a)
 if rerr != .None { return {}, rerr }
 success := false
 defer if !success { release_receipt(&receipt) }
 if err = publish_prepared(o, caller, change, fingerprint, prepared[:len(change.items)], receipt, limits.high_water); err != .None { return {}, err }
 if err = commit_publication(o, &guard, &active); err != .None { return {}, err }
 success = true
 return receipt, .None
}

// The single publication body. The caller holds BEGIN IMMEDIATE.
@(private)
publish_prepared :: proc(o: ^Owner, caller: Caller, change: Change, fingerprint: Digest, prepared: []Prepared_Revision, receipt: Receipt, high_water: i64) -> Error {
 for p in prepared {
  if err := append_snapshot(o, p.head, change.intent, p.restore, receipt.commit, p.revision, p.instance, p.bytes, p.body, p.allocator); err != .None { return err }
  _ = durability_fault("apply-between-items-v1")
 }
 if err := advance_commit(o.db, high_water); err != .None { return err }
 if err := store_receipt(o, caller, change, fingerprint, receipt); err != .None { return err }
 _ = durability_fault("apply-after-receipt-v1")
 return .None
}

// Commit under the identity, cancellation and deadline guard. active is cleared
// once no rollback is owed by the caller.
@(private)
commit_publication :: proc(o: ^Owner, guard: ^Operation_Guard, active: ^bool) -> Error {
 if err := guard_check(guard); err != .None { return err }
 if err := sql_check_authority(o.db, o.root.authority); err != .None { return err }
 _ = sqlite3_commit_hook(o.db, sql_commit_hook, guard)
 defer _ = sqlite3_commit_hook(o.db, nil, nil)
 _ = durability_fault("apply-before-commit-v1")
 if sql_execute(o.db, "COMMIT") != .None { o.quarantined = true; _ = sql_rollback(o.db); active^ = false; return .Unknown }
 active^ = false
 _ = durability_fault("apply-after-commit-v1")
 return .None
}
