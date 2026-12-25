package catalog

import "core:mem"
import host "../planhost"

// Comparison owns both source buffers; splice slices borrow those buffers.
Comparison :: struct {
 id: [MAX_ID_BYTES]u8,
 id_len: int,
 authority: [16]u8,
 left_sequence, right_sequence: i64,
 left_revision, left_instance, right_revision, right_instance: Digest,
 prefix, suffix: int,
 removed, inserted: []u8,
 left_bytes, right_bytes: []u8,
 allocator: mem.Allocator,
}

release_comparison :: proc(c: ^Comparison) {
 if c == nil { return }
 if c.left_bytes != nil { mem.zero_slice(c.left_bytes); delete(c.left_bytes, c.allocator) }
 if c.right_bytes != nil { mem.zero_slice(c.right_bytes); delete(c.right_bytes, c.allocator) }
 c^ = {}
}

compare_snapshots :: proc(o: ^Owner, caller: Caller, left, right: Snapshot, a: mem.Allocator) -> (Comparison, Error) {
 return compare_snapshots_inputs(o, caller, left, right, {}, {}, a)
}

// Each side validates against its own independent inputs.
compare_snapshots_inputs :: proc(o: ^Owner, caller: Caller, left, right: Snapshot, left_inputs, right_inputs: host.Inputs, a: mem.Allocator) -> (result: Comparison, err: Error) {
 if !caller.read || !caller.source || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || !valid_id(left.id) || left.id != right.id || left.authority != o.root.authority || right.authority != o.root.authority || left.sequence <= 0 || right.sequence <= 0 { return {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 local, failure := compare_snapshots_in_transaction(o, left, right, left_inputs, right_inputs, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_comparison(&local)
  return {}, .Unknown
 }
 if failure != .None { release_comparison(&local); return {}, failure }
 return local, .None
}

@(private)
compare_snapshots_in_transaction :: proc(o: ^Owner, left, right: Snapshot, left_inputs, right_inputs: host.Inputs, a: mem.Allocator) -> (result: Comparison, err: Error) {
 l, e := load_snapshot(o, left, a, nil, left_inputs)
 if e != .None { return {}, e }
 defer release_snapshot(&l)
 if l.kind == .Delete { return {}, .Missing }
 r, re := load_snapshot(o, right, a, nil, right_inputs)
 if re != .None { return {}, re }
 defer release_snapshot(&r)
 if r.kind == .Delete { return {}, .Missing }
 result.allocator = a
 copy(result.id[:], left.id); result.id_len = len(left.id)
 result.authority = left.authority; result.left_sequence = left.sequence; result.right_sequence = right.sequence
 result.left_revision = l.revision; result.left_instance = l.instance
 result.right_revision = r.revision; result.right_instance = r.instance
 result.left_bytes = l.bytes; l.bytes = nil
 result.right_bytes = r.bytes; r.bytes = nil
 result.prefix, result.suffix, result.removed, result.inserted = compare_bytes(result.left_bytes, result.right_bytes)
 return result, .None
}
