package catalog

import "core:mem"
import host "../planhost"

// Entry paths and contents borrow from this owner until release_inventory.
Inventory :: struct {
 id: [MAX_ID_BYTES]u8,
 id_len: int,
 authority: [16]u8,
 sequence, commit: i64,
 revision, instance: Digest,
 entries: []Bundle_Entry,
 allocator: mem.Allocator,
 backing: []u8,
}

release_inventory :: proc(inventory: ^Inventory) {
 if inventory == nil { return }
 if inventory.entries != nil { delete(inventory.entries,inventory.allocator) }
 wipe_bundle_bytes(inventory.backing,inventory.allocator)
 inventory^ = {}
}

// All authority and content checks precede transfer of the result. The
// caller's key and inputs are only borrowed during this call.
inventory_inputs :: proc(o: ^Owner, caller: Caller, key: Snapshot, pair: Digest_Pair, inputs: host.Inputs, a: mem.Allocator) -> (Inventory, Error) {
 if !valid_principal(caller.principal) || !caller.read || !caller.source { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || key.authority != o.root.authority || !valid_id(key.id) || key.sequence <= 0 { return {}, .Invalid_Input }
 if e := sql_execute(o.db,"BEGIN"); e != .None { return {}, e }
 owned, failure := inventory_in_transaction(o,key,pair,inputs,a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_inventory(&owned)
  return {}, .Unknown
 }
 if failure != .None { release_inventory(&owned); return {}, failure }
 return owned, .None
}

@(private)
inventory_in_transaction :: proc(o: ^Owner, key: Snapshot, pair: Digest_Pair, inputs: host.Inputs, a: mem.Allocator) -> (Inventory, Error) {
 if e := check_layout(o.db,key.authority); e != .None { return {}, e }
 loaded, err := load_snapshot(o,key,a,nil,inputs)
 if err != .None { return {}, err }
 defer release_snapshot(&loaded)
 if loaded.kind == .Delete { return {}, .Missing }
 if loaded.revision != pair.revision || loaded.instance != pair.instance { return {}, .Conflict }
 parsed: [BUNDLE_MAX_ENTRIES]Bundle_Entry
 n := 1
 if loaded.tag == 2 {
  count, _, ok := parse_bundle(loaded.body,&parsed)
  if !ok { return {}, .Damaged_Snapshot }
  n = count
 } else {
  parsed[0] = {path = BUNDLE_ROOT, kind = .File, length = len(loaded.bytes), digest = loaded.revision, bytes = loaded.bytes}
 }
 entries, ae := make([]Bundle_Entry,n,a)
 if ae != nil { return {}, .Out_Of_Memory }
 copy(entries,parsed[:n])
 result := Inventory{
  id_len = len(key.id), authority = key.authority, sequence = key.sequence, commit = loaded.commit,
  revision = loaded.revision, instance = loaded.instance, allocator = a, entries = entries,
 }
 copy(result.id[:],key.id)
 if loaded.tag == 2 {
  result.backing, loaded.body = loaded.body, nil
 } else {
  result.backing, loaded.bytes = loaded.bytes, nil
 }
 return result, .None
}
