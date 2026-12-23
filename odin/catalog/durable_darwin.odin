package catalog

import "core:mem"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"

// Both digests the caller expects at the selected head.
Digest_Pair :: struct { revision, instance: Digest }

// A durable selection owns copies of the key and the exact loaded bytes. It
// also holds the opened owner, so the writer lock and the shared pin stay
// held until durable_release runs once. No pointer into the struct is kept.
Durable_Selection :: struct {
 id_buf: [MAX_ID_BYTES]u8,
 id_len: int,
 authority: [16]u8,
 sequence: i64,
 revision, instance: Digest,
 bytes: []u8,
 allocator: mem.Allocator,
 owner: ^Owner,
 pin_fd: i32,
 live: bool,
}

// The key borrows the selection and is valid until release.
durable_key :: proc(s: ^Durable_Selection) -> Snapshot {
 if s == nil || !s.live { return {} }
 return Snapshot{authority = s.authority, id = string(s.id_buf[:s.id_len]), sequence = s.sequence}
}

// Selects the exact live head under the held writer lock. Read and Source are
// both required because the bytes leave the catalog. On error nothing is held
// except the caller's owner, which the caller still closes.
select_durable :: proc(o: ^Owner, caller: Caller, expected: Snapshot, digests: Maybe(Digest_Pair), inputs: host.Inputs, a: mem.Allocator) -> (result: Durable_Selection, err: Error) {
 if o == nil || o.db == nil || o.quarantined || !caller.read || !caller.source || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if expected.authority != o.root.authority || !valid_id(expected.id) || expected.sequence <= 0 { return {}, .Invalid_Input }
 head, exists, he := query_head(o, expected.id)
 if he != .None { return {}, he }
 if !exists || !head.live { return {}, .Missing }
 if head.key.sequence != expected.sequence { return {}, .Conflict }
 plan: fp.Plan
 snapshot, se := load_snapshot(o, expected, a, &plan, inputs)
 if se != .None { return {}, se }
 defer release_snapshot(&snapshot)
 fp.release(&plan)
 if snapshot.kind == .Delete || len(snapshot.bytes) == 0 { return {}, .Damaged_Snapshot }
 if pair, ok := digests.?; ok && (snapshot.revision != pair.revision || snapshot.instance != pair.instance) { return {}, .Conflict }
 fd, pe := acquire_pin(o.root.store_fd, File_Identity{device = o.root.device, inode = o.root.inode}, head.ordinal, false)
 if pe != .None { return {}, pe }
 result = Durable_Selection{
  id_len = len(expected.id), authority = expected.authority, sequence = expected.sequence,
  revision = snapshot.revision, instance = snapshot.instance,
  bytes = snapshot.bytes, allocator = a, owner = o, pin_fd = fd, live = true,
 }
 copy(result.id_buf[:], expected.id)
 // The loader's wipe now sees no bytes, so the selection owns the only copy.
 snapshot.bytes = nil
 return result, .None
}

// Checks again, through the held owner, that the head is still the selected
// live key. A late mutation is a conflict and a tombstone is missing.
durable_check :: proc(s: ^Durable_Selection) -> Error {
 if s == nil || !s.live || s.owner == nil || s.owner.db == nil { return .Invalid_Input }
 o := s.owner
 if o.quarantined { return .Unknown }
 if s.authority != o.root.authority { return .Conflict }
 head, exists, err := query_head(o, string(s.id_buf[:s.id_len]))
 if err != .None { return err }
 if !exists || !head.live { return .Missing }
 if head.key.sequence != s.sequence { return .Conflict }
 return .None
}

// Wipes the copy, closes the pin and the owner. This is the single release
// point, so a second call changes nothing and reports invalid input. A failed
// close quarantines the owner and is never retried.
durable_release :: proc(s: ^Durable_Selection) -> Error {
 if s == nil || !s.live { return .Invalid_Input }
 if s.bytes != nil { mem.zero_slice(s.bytes); delete(s.bytes, s.allocator) }
 result := Error.None
 if posix.close(posix.FD(s.pin_fd)) != .OK { result = .Write_Failed }
 o := s.owner
 if o != nil {
  if ce := close(o); ce != .None {
   o.quarantined = true
   if result == .None { result = ce }
  }
 }
 s^ = {}
 return result
}
