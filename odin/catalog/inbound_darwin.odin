package catalog

import "core:mem"
import "core:sync"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"
import task "../taskcommand"

// A handle to one slot-owned worker. Copies share the same pin and serial.
// The zero handle is invalid.
Inbound_Selection :: struct {
 slot, serial: u64,
}

// Borrows immutable slot storage until finish_inbound. The owner must drain
// every borrower before finishing. The caller must treat graph and bytes as read-only.
Inbound_View :: struct {
 key: Snapshot,
 digests: Digest_Pair,
 bytes: []u8,
 graph: task.Inbound_Workflow,
}

@(private = "file")
Inbound_Storage :: struct {
 snapshot: Loaded_Snapshot,
 arena: mem.Dynamic_Arena,
 id: [MAX_ID_BYTES]u8,
 view: Inbound_View,
 fd: i32,
}

@(private = "file")
Inbound_Slot :: struct {serial: u64, storage: ^Inbound_Storage}

@(private = "file")
inbound_slots: [16]Inbound_Slot
@(private = "file")
inbound_mutex: sync.Mutex

@(private = "file")
inbound_head :: proc(o: ^Owner, caller: Caller, expected: Snapshot) -> (Head, Error) {
 if o == nil || o.db == nil || o.writer_fd < 0 || o.quarantined ||
    !caller.read || !caller.source || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if expected.authority != o.root.authority || !valid_id(expected.id) || expected.sequence <= 0 { return {}, .Invalid_Input }
 if e := sql_check_authority(o.db,expected.authority); e != .None { return {}, e }
 if e := check_layout(o.db,expected.authority); e != .None { return {}, e }
 head, exists, error := query_head(o,expected.id)
 if error != .None { return {}, error }
 if !exists || !head.live || !head.user_owned { return {}, .Missing }
 if head.key != expected { return {}, .Conflict }
 if head.inactive { return {}, .Inactive }
 return head, .None
}

// The catalog owner holds writer serialization. Close that owner before
// execution. a must outlive the handle and support the allocation and release
// threads chosen by the caller. Neither the owner nor inputs is retained.
select_inbound :: proc(o: ^Owner, caller: Caller, expected: Snapshot, digests: Digest_Pair, a: mem.Allocator, inputs: host.Inputs = {}) -> (Inbound_Selection, Error) {
 head, he := inbound_head(o,caller,expected)
 if he != .None { return {}, he }
 storage, ae := new(Inbound_Storage,a)
 if ae != nil { return {}, .Out_Of_Memory }
 mem.dynamic_arena_init(&storage.arena,a,a)
 registered := false
 defer if !registered {
  mem.dynamic_arena_destroy(&storage.arena)
  release_snapshot(&storage.snapshot)
  free(storage,a)
 }
 snapshot, definition, se := load_definition(o,expected,inputs,a,mem.dynamic_arena_allocator(&storage.arena))
 if se != .None { return {}, se }
 storage.snapshot, snapshot = snapshot, {}
 if definition.plan != nil { fp.release(&definition.plan) }
 if storage.snapshot.kind == .Delete { return {}, .Damaged_Snapshot }
 if definition.kind != .Inbound_Worker { return {}, .Unsupported }
 if storage.snapshot.revision != digests.revision || storage.snapshot.instance != digests.instance { return {}, .Conflict }
 fd, pe := acquire_pin(o.root.store_fd,File_Identity{device = o.root.device, inode = o.root.inode},head.ordinal,false)
 if pe != .None { return {}, pe }
 copy(storage.id[:],expected.id)
 storage.view = {
  key = {authority = expected.authority, id = string(storage.id[:len(expected.id)]), sequence = expected.sequence},
  digests = digests, bytes = storage.snapshot.bytes, graph = definition.worker,
 }
 storage.fd = fd

 sync.mutex_lock(&inbound_mutex)
 defer sync.mutex_unlock(&inbound_mutex)
 for &slot, i in inbound_slots {
  if slot.storage == nil && slot.serial < max(u64) {
   slot.serial += 1
   slot.storage = storage
   registered = true
   return {slot = u64(i+1), serial = slot.serial}, .None
  }
 }
 if posix.close(posix.FD(fd)) != {} { return {}, .Write_Failed }
 return {}, .Full
}

// Requires the caller to keep the live handle through use of the returned
// read-only borrow, including any work issued to another thread.
inbound_view :: proc(selection: Inbound_Selection) -> (Inbound_View, bool) {
 sync.mutex_lock(&inbound_mutex)
 defer sync.mutex_unlock(&inbound_mutex)
 storage := inbound_slot(selection)
 if storage == nil { return {}, false }
 return storage.view, true
}

@(private = "file")
inbound_slot :: proc(selection: Inbound_Selection) -> ^Inbound_Storage {
 if selection.slot == 0 || selection.slot > u64(len(inbound_slots)) { return nil }
 slot := &inbound_slots[int(selection.slot-1)]
 return slot.storage if slot.serial == selection.serial else nil
}

// Recheck the same head and digest pair under a newly opened owner just before
// issue. The caller also checks its independent live reply grant and custody.
check_inbound :: proc(o: ^Owner, caller: Caller, selection: Inbound_Selection, a: mem.Allocator) -> Error {
 view, valid := inbound_view(selection)
 if !valid { return .Invalid_Input }
 if _, e := inbound_head(o,caller,view.key); e != .None { return e }
 snapshot, error := read_snapshot(o,view.key,a)
 if error != .None { return error }
 defer release_snapshot(&snapshot)
 if snapshot.content_kind != .Inbound_Worker { return .Damaged_Snapshot }
 if snapshot.revision != view.digests.revision || snapshot.instance != view.digests.instance { return .Conflict }
 return .None
}

// Drain borrowers first. A copied or stale token cannot release a reused slot.
finish_inbound :: proc(selection: ^Inbound_Selection) -> Error {
 if selection == nil { return .Invalid_Input }
 sync.mutex_lock(&inbound_mutex)
 storage := inbound_slot(selection^)
 if storage == nil {
  sync.mutex_unlock(&inbound_mutex)
  return .Invalid_Input
 }
 inbound_slots[int(selection.slot-1)].storage = nil
 sync.mutex_unlock(&inbound_mutex)
 selection^ = {}

 a := storage.snapshot.allocator
 mem.dynamic_arena_destroy(&storage.arena)
 release_snapshot(&storage.snapshot)
 closed := posix.close(posix.FD(storage.fd))
 free(storage,a)
 if closed != {} { return .Write_Failed }
 return .None
}

// The canonical grant origin spelling. The result borrows the caller's buffer.
catalog_origin :: proc(authority: [16]u8, id: string, buffer: []u8) -> (string, bool) {
 if !valid_id(id) || authority == ([16]u8{}) || len(buffer) < 33+len(id) { return "", false }
 digits := "0123456789abcdef"
 for byte, index in authority {
  buffer[2*index], buffer[2*index+1] = digits[byte >> 4], digits[byte & 15]
 }
 buffer[32] = '/'
 n := copy(buffer[33:],id)
 return string(buffer[:33+n]), true
}
