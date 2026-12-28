package catalog

import "core:mem"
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
 if snapshot.tag == 2 { return {}, .Unsupported }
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

// durable_check, and also the rule of a listing: the selected head is still
// user owned and unclaimed. For a caller that selected without enumerating.
durable_publishable :: proc(s: ^Durable_Selection) -> Error {
 if e := durable_check(s); e != .None { return e }
 head, exists, err := query_head(s.owner, string(s.id_buf[:s.id_len]))
 if err != .None { return err }
 return .None if exists && publishable(head) else .Missing
}

// durable_release_checked for a caller that does not act on the owner state.
// Fails for a pin that did not close and for an owner that is retained; a
// descriptor error after SQLite has closed is not reported here.
durable_release :: proc(s: ^Durable_Selection) -> Error {
 state, pin_released, err := durable_release_with(s, release_descriptor, nil)
 if state == .Cleanup_Failed && pin_released { return .None }
 return err
}

// Wipes the copy, closes the pin and the owner. This is the single release
// point: the selection is consumed whatever fails, so a second call changes
// nothing and reports invalid input, and no close is retried here. state says
// what became of the owner. Retained means that its SQLite is still open and it
// still holds every descriptor, so its roots must stay open until close_checked
// closes it; it is quarantined. err is set for any failure, also of the pin
// alone. A call for a selection that holds nothing returns Retained with
// Invalid_Input.
durable_release_checked :: proc(s: ^Durable_Selection) -> (state: Close_State, err: Error) {
 state, _, err = durable_release_with(s, release_descriptor, nil)
 return
}

// release is the seam of the tests. It is called once per descriptor, the pin
// first.
@(private)
durable_release_with :: proc(s: ^Durable_Selection, release: proc(fd: i32, data: rawptr) -> bool, data: rawptr) -> (state: Close_State, pin_released: bool, err: Error) {
 if s == nil || !s.live { return .Retained, false, .Invalid_Input }
 if s.bytes != nil { mem.zero_slice(s.bytes); delete(s.bytes, s.allocator) }
 pin_released = release(s.pin_fd, data)
 state = .Closed
 if o := s.owner; o != nil {
  state, err = close_with(o, release, data)
  if state == .Retained { o.quarantined = true }
 }
 if !pin_released { err = .Write_Failed }
 s^ = {}
 return
}
