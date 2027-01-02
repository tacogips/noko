package catalog

import fp "../flowplan"
import "core:mem"
import "core:unicode/utf8"
import host "../planhost"

// Descriptors and the authority binding are supplied by the trusted host and
// remain valid until the owner is closed. They are never derived from SQLite.
Verified_Root :: struct {
 store_fd, config_fd: i32,
 device, inode: u64,
 config_device, config_inode: u64,
 authority: [16]u8,
}
Open_Mode :: enum { Init, Existing }
Request_ID :: [16]u8
Digest :: [32]u8
Caller :: struct { principal: string, read, source, author, delete, activate, deactivate, consolidate: bool }
Error :: enum {
 None, Invalid_Input, Invalid_Input_File, Unauthorized, Missing, Reserved,
 Conflict, In_Use, Invalid_Target, Invalid_Cursor, Stale_Cursor, Full,
 Busy, Corrupt, Damaged_Snapshot, Request_Conflict, Unknown, Write_Failed,
 Cancelled, Deadline, Unsupported, Out_Of_Memory, Inactive,
}
Limits :: struct {
 max_items, max_item_bytes, max_total_bytes, max_ids, max_history: int,
 max_page, max_selections, max_principal_bytes, max_path_bytes: int,
}
@(private)
MAX_PRINCIPAL_BYTES :: 128
@(private)
MAX_ID_BYTES :: 128
@(private)
MAX_REASON_BYTES :: 256
@(private)
MAX_PAGE_LIMIT :: 100

@(private)
MAX_ITEM_BYTES :: 1024 * 1024
@(private)
MAX_IDS :: 4096
@(private)
MAX_HISTORY :: 65536

default_limits :: proc() -> Limits {
 return {8, MAX_ITEM_BYTES, 4*1024*1024, MAX_IDS, MAX_HISTORY, MAX_PAGE_LIMIT, 16, MAX_PRINCIPAL_BYTES, 4096}
}

@(private)
valid_principal :: proc(principal: string) -> bool {
 return len(principal) != 0 && len(principal) <= MAX_PRINCIPAL_BYTES && utf8.valid_string(principal)
}
// inputs are borrowed for the apply call only. The zero value is the exact
// empty input, so older callers keep their behavior and fingerprints.
// bundle_body is optional canonical content borrowed alongside the root bytes.
Change_Item :: struct { id: string, expected, target: Snapshot, bytes, bundle_body: []u8, inputs: host.Inputs }
Change :: struct { intent: Intent, items: []Change_Item, reason: string }
Receipt_Item :: struct { key: Snapshot, ordinal: i64, live: bool }
// Receipt owns its items and their ID strings using allocator.
Receipt :: struct { key: Request_ID, action: Intent, commit: i64, items: []Receipt_Item, allocator: mem.Allocator }
// Selection owns the admitted plan and fence independently of the writer.
// The coordinator must join borrowers before releasing either resource.
Selection :: struct { key: Snapshot, revision, instance: Digest, plan: fp.Plan, pin_fd: i32, slot, serial: u64 }

valid_id :: proc(id: string) -> bool {
 if len(id) == 0 || len(id) > MAX_ID_BYTES { return false }
 for c, i in id {
  alnum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
  if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) { return false }
  if c == '.' && i > 0 && id[i-1] == '.' { return false }
 }
 return true
}

// Validate the entire submitted batch before acquiring the writer.
validate_change :: proc(change: Change) -> Error {
 limits := default_limits()
 switch change.intent {
 case .Import, .Update, .Restore, .Delete:
 // Consolidation has its own entry and never passes through apply.
 case .Consolidate: return .Invalid_Input
 case: return .Invalid_Input
 }
 if len(change.items) == 0 || len(change.items) > limits.max_items { return .Invalid_Input }
 if change.intent != .Import && len(change.items) != 1 { return .Invalid_Input }
 total := 0
 for item, i in change.items {
  if !valid_id(item.id) || len(item.bytes) > limits.max_item_bytes { return .Invalid_Input }
  // Bounded input syntax is checked here, before any receipt lookup or effect.
  if host.check_inputs(item.inputs) != .None { return .Invalid_Input }
  if change.intent == .Delete && !host.inputs_empty(item.inputs) { return .Invalid_Input }
  for previous in change.items[:i] { if previous.id == item.id { return .Invalid_Input } }
  if change.intent == .Delete || change.intent == .Restore {
   if len(item.bytes) != 0 { return .Invalid_Input }
  }
  if item.bundle_body != nil {
   if change.intent != .Import && change.intent != .Update { return .Invalid_Input }
   if len(item.bundle_body) > limits.max_item_bytes-bundle_header_size(item.id) { return .Invalid_Input }
   entries: [BUNDLE_MAX_ENTRIES]Bundle_Entry
   _, root, ok := parse_bundle(item.bundle_body,&entries)
   if !ok || string(entries[root].bytes) != string(item.bytes) { return .Invalid_Input }
  }
  total += bundle_cost(item.id,item.bytes,item.bundle_body)
  if total > limits.max_total_bytes { return .Invalid_Input }
 }
 return .None
}
