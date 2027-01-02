package catalog

import "core:mem"
import "core:strings"
import fp "../flowplan"
import host "../planhost"

@(private)
Loaded_Snapshot :: struct {
 kind: Intent,
 parent, restore, commit: i64,
 tag: u8,
 content_kind: Content_Kind,
 revision, instance: Digest,
 bytes, body: []u8,
 allocator: mem.Allocator,
}

@(private)
release_snapshot :: proc(s: ^Loaded_Snapshot) {
 if s == nil { return }
 wipe_bundle_bytes(s.bytes,s.allocator)
 wipe_bundle_bytes(s.body,s.allocator)
 s^ = {}
}

@(private)
same_content :: proc(left, right: Loaded_Snapshot) -> bool {
 return left.tag == right.tag && string(left.bytes) == string(right.bytes) &&
        (left.tag != 2 || string(left.body) == string(right.body))
}

// Check stored framing, content length and source hash. No parameter is bound
// and no plan is compiled. The caller owns a transaction and the result.
@(private)
read_snapshot_frame :: proc(o: ^Owner, key: Snapshot, a: mem.Allocator) -> (Loaded_Snapshot, Error) {
 if o == nil || o.db == nil || key.authority != o.root.authority || !valid_id(key.id) || key.sequence <= 0 { return {}, .Invalid_Input }
 if e := sql_check_authority(o.db, key.authority); e != .None { return {}, e }
 stmt, e := sql_prepare(o.db, "SELECT parent, kind, restore_seq, commit_id, tag, digest, size FROM history WHERE id=?1 AND seq=?2")
 if e != .None { return {}, e }
 defer if stmt != nil { _ = sql_finish(stmt) }
 e = sql_bind_text(stmt, 1, key.id)
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 2, key.sequence)) }
 if e != .None { return {}, e }
 rc := sqlite3_step(stmt)
 if rc == SQLITE_DONE { return {}, .Missing }
 if rc != SQLITE_ROW { return {}, sql_error(rc) }
 for col in ([3]i32{1, 3, 6}) { if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return {}, .Corrupt } }
 kind := sqlite3_column_int64(stmt, 1)
 commit := sqlite3_column_int64(stmt, 3)
 size := sqlite3_column_int64(stmt, 6)
 parent: i64
 restore: i64
 if sqlite3_column_type(stmt, 0) == SQLITE_INTEGER { parent = sqlite3_column_int64(stmt, 0) } else if sqlite3_column_type(stmt, 0) != SQLITE_NULL { return {}, .Corrupt }
 if sqlite3_column_type(stmt, 2) == SQLITE_INTEGER { restore = sqlite3_column_int64(stmt, 2) } else if sqlite3_column_type(stmt, 2) != SQLITE_NULL { return {}, .Corrupt }
 if kind < 1 || kind > 5 || commit <= 0 || size < 0 || size > 1024*1024 || parent != key.sequence-1 || (kind == 3 && (restore <= 0 || restore >= key.sequence)) || (kind != 3 && restore != 0) { return {}, .Corrupt }
 tag: [1]u8
 digests: [64]u8
 n, te := sql_column_blob(stmt, 4, tag[:])
 m, de := sql_column_blob(stmt, 5, digests[:])
 if te != .None || de != .None || n != 1 || (tag[0] != 1 && tag[0] != 2) || m != 64 { return {}, .Damaged_Snapshot }
 if sqlite3_step(stmt) != SQLITE_DONE { return {}, .Corrupt }
 result := Loaded_Snapshot{kind = Intent(kind-1), parent = parent, restore = restore, commit = commit, tag = tag[0], allocator = a}
 copy(result.revision[:], digests[:32]); copy(result.instance[:], digests[32:])
 finished := sql_finish(stmt)
 stmt = nil
 if finished != .None { return {}, finished }
 content, ce := sql_prepare(o.db, "SELECT bytes FROM content WHERE id=?1 AND seq=?2")
 if ce != .None { return {}, ce }
 defer if content != nil { _ = sql_finish(content) }
 ce = sql_bind_text(content, 1, key.id)
 if ce == .None { ce = sql_error(sqlite3_bind_int64(content, 2, key.sequence)) }
 if ce != .None { return {}, ce }
 rc = sqlite3_step(content)
 if result.kind == .Delete {
  if rc != SQLITE_DONE || size != 0 || result.tag != 1 { return {}, .Damaged_Snapshot }
  finished = sql_finish(content)
  content = nil
  if finished != .None { return {}, finished }
  return result, .None
 }
 if rc != SQLITE_ROW || sqlite3_column_type(content, 0) != SQLITE_BLOB || i64(sqlite3_column_bytes(content, 0)) != size { return {}, .Damaged_Snapshot }
 bytes, alloc_err := make([]u8, int(size), a)
 if alloc_err != nil { return {}, .Out_Of_Memory }
 // The frame contains the root and body, which are independently owned after decode.
 defer if bytes != nil { wipe_bundle_bytes(bytes,a) }
 success := false
 defer if !success { release_snapshot(&result) }
 _, ce = sql_column_blob(content, 0, bytes)
 if ce != .None || sqlite3_step(content) != SQLITE_DONE { return {}, .Damaged_Snapshot }
 // The source hash is checked before any caller binding is applied, so a
 // binding failure below can never be mistaken for damage.
 finished = sql_finish(content)
 content = nil
 if finished != .None { return {}, finished }
 if result.tag == 2 {
  body, root, valid := unframe_bundle(bytes,key,commit,result.revision,result.instance)
  if !valid { return {}, .Damaged_Snapshot }
  owned_root, re := make([]u8,len(root),a)
  if re != nil { return {}, .Out_Of_Memory }
  copy(owned_root,root)
  result.bytes = owned_root
  owned_body, be := make([]u8,len(body),a)
  if be != nil { return {}, .Out_Of_Memory }
  copy(owned_body,body)
  result.body = owned_body
 } else {
  // Valid legacy JSON contains no raw NUL. Both bundle encodings do, even
  // when a damaged row labels the bytes as legacy and rehashes them.
  if strings.index_byte(string(bytes),0) >= 0 || bundle_hash(bytes) != result.revision { return {}, .Damaged_Snapshot }
  result.bytes = bytes
  bytes = nil
 }
 success = true
 return result, .None
}

// Used by historical and registry source readers that do not bind ordinary
// plans. Worker definitions have a fixed instance and always get full checks.
@(private)
read_snapshot :: proc(o: ^Owner, key: Snapshot, a: mem.Allocator, validate_worker := true) -> (Loaded_Snapshot, Error) {
 if !validate_worker { return read_snapshot_frame(o,key,a) }
 scratch: Definition_Scratch
 arena := definition_scratch_open(&scratch,a)
 defer _ = definition_scratch_close(&scratch)
 snapshot, _, err := load_definition(o,key,{},a,arena,true)
 if !definition_scratch_close(&scratch) {
  if err == .None { release_snapshot(&snapshot) }
  return {}, .Out_Of_Memory
 }
 return snapshot, err
}

// The caller owns serialization (or a read transaction). A worker graph
// borrows the returned snapshot bytes and the caller's parse arena.
@(private)
load_definition :: proc(o: ^Owner, key: Snapshot, inputs: host.Inputs, a, arena: mem.Allocator, source_only := false) -> (Loaded_Snapshot, Compiled_Definition, Error) {
 result, read_error := read_snapshot_frame(o,key,a)
 if read_error != .None { return {}, {}, read_error }
 if result.kind == .Delete { return result, {}, .None }
 success := false
 defer if !success { release_snapshot(&result) }
 definition, diagnostic, compile_err := compile_definition(key.id,result.bytes,result.body,inputs,a,arena,source_only)
 if compile_err != .None {
  if compile_err == .Unsupported { return {}, {}, .Unsupported }
  if diagnostic.code == .Out_Of_Memory { return {}, {}, .Out_Of_Memory }
  if diagnostic.code == .Denied { return {}, {}, .Unauthorized }
  if host.caller_diagnostic(diagnostic) { return {}, {}, .Invalid_Input }
  return {}, {}, .Damaged_Snapshot
 }
 defer if !success && definition.plan != nil { fp.release(&definition.plan) }
 if !source_only || definition.kind == .Inbound_Worker {
  if definition.revision != result.revision { return {}, {}, .Damaged_Snapshot }
  // A different resolved instance can be damage or different inputs.
  if definition.instance != result.instance { return {}, {}, .Conflict }
 }
 result.content_kind = definition.kind
 success = true
 return result, definition, .None
}

// Only ordinary plans may leave through admitted. Worker graphs leave through
// inbound selection, while inspect and detail can take their numeric view.
@(private)
load_snapshot :: proc(o: ^Owner, key: Snapshot, a: mem.Allocator, admitted: ^fp.Plan = nil, inputs: host.Inputs = {}, view: ^host.View = nil) -> (Loaded_Snapshot, Error) {
 scratch: Definition_Scratch
 arena := definition_scratch_open(&scratch,a)
 defer _ = definition_scratch_close(&scratch)
 result, definition, err := load_definition(o,key,inputs,a,arena)
 if err != .None { return {}, err }
 success := false
 defer if !success { release_snapshot(&result) }
 defer if definition.plan != nil { fp.release(&definition.plan) }
 if result.kind == .Delete && admitted != nil { return {}, .Damaged_Snapshot }
 if result.kind != .Delete {
  if admitted != nil && definition.kind != .Plan { return {}, .Unsupported }
  if view != nil {
   if e := project_definition(&definition,view); e != .None { return {}, e }
  }
 }
 if !definition_scratch_close(&scratch) { return {}, .Out_Of_Memory }
 if admitted != nil { admitted^, definition.plan = definition.plan, nil }
 success = true
 return result, .None
}

// Caller has validated the revision and owns the transaction, including rollback.
@(private)
append_snapshot :: proc(o: ^Owner, head: Head, kind: Intent, restore, commit: i64, revision, instance: Digest, bytes: []u8, body: []u8 = nil, a := context.allocator) -> Error {
 if o == nil || o.db == nil { return .Invalid_Input }
 key := head.key
 tag := [1]u8{1}
 stored := bytes
 frame: []u8
 if body != nil {
  if kind == .Delete { return .Invalid_Input }
  frame_err: Error
  frame, frame_err = frame_bundle(key,commit,revision,instance,bytes,body,a)
  if frame_err != .None { return frame_err }
  stored = frame
  tag[0] = 2
 }
 defer wipe_bundle_bytes(frame,a)
 stmt: rawptr
 err: Error
 if key.sequence == 1 {
  stmt, err = sql_prepare(o.db, "INSERT INTO heads(id,seq,ordinal,live,ownership,claim) VALUES(?1,?2,?3,?4,?5,?6)")
 } else {
  stmt, err = sql_prepare(o.db, "UPDATE heads SET seq=?2,live=?4 WHERE id=?1 AND seq=?3")
 }
 if err != .None { return err }
 err = sql_bind_text(stmt, 1, key.id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, key.sequence)) }
 third := key.sequence-1
 if key.sequence == 1 { third = head.ordinal }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 3, third)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 4, i64(int(head.live)))) }
 if key.sequence == 1 {
  if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 5, i64(int(head.user_owned)))) }
  if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 6, i64(int(head.claimed)))) }
 }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 changed := sqlite3_changes(o.db)
 finished := sql_finish(stmt)
 if err != .None { return err }
 if finished != .None { return finished }
 if changed != 1 { return .Conflict }
 _ = durability_fault("snapshot-after-head-v1")
 stmt, err = sql_prepare(o.db, "INSERT INTO history(id,seq,parent,kind,restore_seq,commit_id,tag,digest,size) VALUES(?1,?2,NULLIF(?3,0),?4,NULLIF(?5,0),?6,?7,?8,?9)")
 if err != .None { return err }
 digest: [64]u8
 rev := revision; inst := instance
 copy(digest[:32], rev[:]); copy(digest[32:], inst[:])
 err = sql_bind_text(stmt, 1, key.id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, key.sequence)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 3, key.sequence-1)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 4, i64(kind)+1)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 5, restore)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 6, commit)) }
 if err == .None { err = sql_bind_blob(stmt, 7, tag[:]) }
 if err == .None { err = sql_bind_blob(stmt, 8, digest[:]) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 9, i64(len(stored)))) }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 finished = sql_finish(stmt)
 if err != .None { return err }
 if finished != .None { return finished }
 _ = durability_fault("snapshot-after-history-v1")
 // Consolidation writes its own activation facts after this call.
 if kind != .Consolidate {
  if err = carry_activation(o.db, key.id, key.sequence, commit); err != .None { return err }
 }
 if kind == .Delete { return .None }
 stmt, err = sql_prepare(o.db, "INSERT INTO content(id,seq,bytes) VALUES(?1,?2,?3)")
 if err != .None { return err }
 err = sql_bind_text(stmt, 1, key.id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, key.sequence)) }
 if err == .None { err = sql_bind_blob(stmt, 3, stored) }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 finished = sql_finish(stmt)
 if err != .None { return err }
 if finished == .None { _ = durability_fault("snapshot-after-blob-v1") }
 return finished
}
