#+test
package catalog

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import host "../planhost"
import task "../taskcommand"

@(private = "file")
INBOUND_CALLER :: Caller{principal = "local", read = true, source = true, author = true, delete = true, activate = true, deactivate = true}

@(private = "file")
INBOUND_FIRST :: `{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"Synthetic reply"}}],"steps":[{"id":"reply","nodeId":"reply"}]}`

@(private = "file")
INBOUND_COMPOSE :: `{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","config":{"textTemplate":"Answer: {{ inbox.latest.output.payload.replyText }}"}},{"id":"prepare","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"replyText":"{{message}}"}}}],"steps":[{"id":"start","nodeId":"prepare","transitions":[{"toStepId":"end"}]},{"id":"end","nodeId":"reply"},{"id":"unused","nodeId":"prepare"}]}`

@(private = "file")
Inbound_Fixture :: struct {
 path: [4096]u8,
 fd: posix.FD,
 root: Verified_Root,
 owner: Owner,
}

@(private = "file")
inbound_fixture_open :: proc(t: ^testing.T, f: ^Inbound_Fixture) -> bool {
 f.fd = -1
 tmp := posix.getenv("TMPDIR")
 if !testing.expect(t, tmp != nil) { return false }
 suffix := "/catalog-inbound.XXXXXX"
 path := string(tmp)
 if !testing.expect(t, len(path)+len(suffix) < len(f.path)) { return false }
 copy(f.path[:],path)
 copy(f.path[len(path):],suffix)
 if !testing.expect(t, posix.mkdtemp(&f.path[0]) != nil) { f.path[0] = 0; return false }
 f.fd = posix.open(cstring(&f.path[0]),{.DIRECTORY,.NOFOLLOW})
 if !testing.expect(t, f.fd >= 0) { return false }
 st: posix.stat_t
 if !testing.expect(t, posix.fstat(f.fd,&st) == {}) { return false }
 f.root = {
  store_fd = i32(f.fd), config_fd = i32(f.fd), device = u64(st.st_dev), inode = u64(st.st_ino),
  config_device = u64(st.st_dev), config_inode = u64(st.st_ino),
 }
 err: Error
 f.owner, err = open(f.root,.Init,context.allocator)
 return testing.expect_value(t,err,Error.None)
}

@(private = "file")
inbound_fixture_close :: proc(t: ^testing.T, f: ^Inbound_Fixture) {
 if f.owner.db != nil { testing.expect_value(t,close(&f.owner),Error.None) }
 if f.fd >= 0 { testing.expect(t,posix.close(f.fd) == {}) }
 if f.path[0] != 0 { testing.expect(t,os.remove_all(string(cstring(&f.path[0]))) == nil) }
}

@(private = "file")
inbound_apply :: proc(o: ^Owner, req: u8, intent: Intent, item: Change_Item) -> (Snapshot, Error) {
 receipt, error := apply(o,INBOUND_CALLER,Request_ID{0 = req},{intent = intent, items = {item}, reason = "inbound fixture"},context.allocator)
 defer release_receipt(&receipt)
 if error != .None { return {}, error }
 if len(receipt.items) != 1 || receipt.items[0].key.id != item.id { return {}, .Corrupt }
 key := receipt.items[0].key
 key.id = item.id
 return key, .None
}

@(private = "file")
inbound_test_sha256 :: proc(source: []u8) -> (digest: Digest) {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx,source)
 sha2.final(&ctx,digest[:])
 return
}

@(private = "file")
inbound_expected :: proc(source: string) -> Digest_Pair {
 revision := inbound_test_sha256(transmute([]u8)source)
 prefix :: "noko/inbound-chat-reply/v1\x00"
 input: [len(prefix)+32]u8
 copy(input[:],prefix)
 copy(input[len(prefix):],revision[:])
 return {revision,inbound_test_sha256(input[:])}
}

@(test)
inbound_catalog_restore_pin_and_offline_prefix :: proc(t: ^testing.T) {
 f: Inbound_Fixture
 defer inbound_fixture_close(t,&f)
 if !inbound_fixture_open(t,&f) { return }
 a := context.allocator
 first, ie := inbound_apply(&f.owner,1,.Import,{id = "chat-test", bytes = transmute([]u8)string(INBOUND_FIRST)})
 if !testing.expect_value(t,ie,Error.None) { return }
 initial := inbound_expected(INBOUND_FIRST)
 stored, re := registry_detail(&f.owner,INBOUND_CALLER,first.id,true,a,require_complete_file = true)
 defer release_registry_detail(&stored,a)
 testing.expect(t,re == .None && stored.content_kind == .Inbound_Worker && stored.head.active)
 testing.expect(t,stored.revision == initial.revision && stored.instance == initial.instance && string(stored.bytes) == INBOUND_FIRST)
 meta, me := registry_detail(&f.owner,INBOUND_CALLER,first.id,false,a)
 defer release_registry_detail(&meta,a)
 testing.expect(t,me == .None && meta.content_kind == .Invalid && meta.bytes == nil)
 _, pe := select_plan(&f.owner,INBOUND_CALLER,first,initial.revision,initial.instance,a)
 testing.expect_value(t,pe,Error.Unsupported)
 _, de := select_durable(&f.owner,INBOUND_CALLER,first,initial,{},a)
 testing.expect_value(t,de,Error.Unsupported)
 no_source := INBOUND_CALLER
 no_source.source = false
 _, ue := select_inbound(&f.owner,no_source,first,initial,a)
 testing.expect_value(t,ue,Error.Unauthorized)
 wrong := first
 wrong.authority[0] ~= 1
 _, we := select_inbound(&f.owner,INBOUND_CALLER,wrong,initial,a)
 testing.expect_value(t,we,Error.Invalid_Input)

 second, update := inbound_apply(&f.owner,2,.Update,{id = first.id, expected = first, bytes = transmute([]u8)string(INBOUND_COMPOSE)})
 if !testing.expect_value(t,update,Error.None) { return }
 composed := inbound_expected(INBOUND_COMPOSE)
 view, inspect_error := inspect(&f.owner,INBOUND_CALLER,first.id,second,a)
 testing.expect(t,inspect_error == .None && view.entry == 0 && view.max_issues == 2)
 testing.expect(t,view.node_count == 2 && view.step_count == 3 && view.node_steps[0] == 1 && view.node_steps[1] == 2)
 testing.expect(t,view.step_node[0] == 1 && view.step_node[1] == 0 && view.edge_count == 1 && view.edge_from[0] == 0 && view.edge_to[0] == 1)
 _, inactive := set_activation(&f.owner,INBOUND_CALLER,{id = first.id, active = false},a)
 testing.expect_value(t,inactive,Error.None)
 _, refusal := select_inbound(&f.owner,INBOUND_CALLER,second,composed,a)
 testing.expect_value(t,refusal,Error.Inactive)
 _, active := set_activation(&f.owner,INBOUND_CALLER,{id = first.id, active = true},a)
 testing.expect_value(t,active,Error.None)

 selected, se := select_inbound(&f.owner,INBOUND_CALLER,second,composed,a)
 if !testing.expect_value(t,se,Error.None) { return }
 defer if selected != {} { testing.expect_value(t,finish_inbound(&selected),Error.None) }
 stale := selected
 testing.expect_value(t,close(&f.owner),Error.None)
 held, good := inbound_view(selected)
 if !testing.expect(t,good && held.key == second && string(held.bytes) == INBOUND_COMPOSE) { return }
 scratch: mem.Dynamic_Arena
 mem.dynamic_arena_init(&scratch,a,a)
 defer mem.dynamic_arena_destroy(&scratch)
 arena := mem.dynamic_arena_allocator(&scratch)
 input, parsed := task.json_parse(`{"message":"hello","replyText":"discarded"}`,arena)
 testing.expect(t,parsed)
 terminal, advanced := task.inbound_reply_input(held.graph,input,{},a,arena)
 reply := held.graph.nodes[held.graph.steps[held.graph.reply_step].node]
 text_buffer: [task.INBOUND_MAX_REPLY_BYTES]u8
 text, rendered := task.inbound_reply_text(reply.text_template,terminal,text_buffer[:])
 testing.expect(t,advanced && rendered && text == "Answer: hello")

 reopen: Error
 f.owner, reopen = open(f.root,.Existing,a)
 if !testing.expect_value(t,reopen,Error.None) { return }
 testing.expect_value(t,check_inbound(&f.owner,INBOUND_CALLER,selected,a),Error.None)
 _, in_use := inbound_apply(&f.owner,3,.Delete,{id = first.id, expected = second})
 testing.expect_value(t,in_use,Error.In_Use)
 third, restored := inbound_apply(&f.owner,4,.Restore,{id = first.id, expected = second, target = first})
 if !testing.expect_value(t,restored,Error.None) { return }
 testing.expect_value(t,check_inbound(&f.owner,INBOUND_CALLER,selected,a),Error.Conflict)
 _, stale_grant := select_inbound(&f.owner,INBOUND_CALLER,first,initial,a)
 testing.expect_value(t,stale_grant,Error.Conflict)
 _, wrong_pair := select_inbound(&f.owner,INBOUND_CALLER,third,composed,a)
 testing.expect_value(t,wrong_pair,Error.Conflict)
 restored_detail, dre := detail(&f.owner,INBOUND_CALLER,first.id,third,true,a)
 defer release_detail(&restored_detail)
 testing.expect(t,dre == .None && restored_detail.restore == 1 && restored_detail.sequence == 3 && restored_detail.parent == 2)
 testing.expect(t,restored_detail.revision == initial.revision && restored_detail.instance == initial.instance && string(restored_detail.bytes) == INBOUND_FIRST)
 compare, compared := compare_snapshots(&f.owner,INBOUND_CALLER,first,third,a)
 defer release_comparison(&compare)
 testing.expect(t,compared == .None && len(compare.removed) == 0 && len(compare.inserted) == 0)
 testing.expect_value(t,finish_inbound(&selected),Error.None)

 selected, se = select_inbound(&f.owner,INBOUND_CALLER,third,initial,a)
 if !testing.expect_value(t,se,Error.None) { return }
 testing.expect_value(t,finish_inbound(&stale),Error.Invalid_Input)
 _, still_alive := inbound_view(selected)
 testing.expect(t,still_alive)
 testing.expect_value(t,finish_inbound(&selected),Error.None)
 fourth, deleted := inbound_apply(&f.owner,3,.Delete,{id = first.id, expected = third})
 if !testing.expect_value(t,deleted,Error.None) { return }
 _, missing := select_inbound(&f.owner,INBOUND_CALLER,fourth,initial,a)
 testing.expect_value(t,missing,Error.Missing)
 _, reopened := inbound_apply(&f.owner,5,.Restore,{id = first.id, expected = fourth, target = second})
 testing.expect_value(t,reopened,Error.None)
 fifth := fourth
 fifth.sequence += 1
 _, invalid := inbound_apply(&f.owner,6,.Restore,{id = first.id, expected = fifth, target = fourth})
 testing.expect_value(t,invalid,Error.Invalid_Target)
}

@(private = "file")
inbound_replace :: proc(source, before, after: string, a: mem.Allocator) -> string {
 i := strings.index(source,before)
 if i < 0 { return "" }
 replaced, err := strings.concatenate({source[:i],after,source[i+len(before):]},a)
 return replaced if err == nil else ""
}

@(test)
inbound_catalog_refuses_invalid_candidates_and_inputs :: proc(t: ^testing.T) {
 f: Inbound_Fixture
 defer inbound_fixture_close(t,&f)
 if !inbound_fixture_open(t,&f) { return }
 a := context.allocator
 scratch: mem.Dynamic_Arena
 mem.dynamic_arena_init(&scratch,a,a)
 defer mem.dynamic_arena_destroy(&scratch)
 arena := mem.dynamic_arena_allocator(&scratch)
 for invalid, i in ([?]struct{source, before, after: string}{
  {INBOUND_FIRST, `"id":"chat-test"`, `"f\u006frmat":"noko-local-v1","id":"chat-test"`},
  {INBOUND_FIRST, `"version":"1"`, `"version":"2"`},
  {INBOUND_FIRST, `"version":"1"`, `"version":"1","versi\u006fn":"1"`},
  {INBOUND_FIRST, `"config":{"textTemplate":"Synthetic reply"}`, `"config":{"textTemplate":"{{input..text}}"}`},
  {INBOUND_FIRST, `"config":{"textTemplate":"Synthetic reply"}`, `"config":{"textTemplate":"ok","destination":"other"}`},
  {INBOUND_COMPOSE, `"id":"unused","nodeId":"prepare"`, `"id":"unused","nodeId":"prepare","transitions":[{"toStepId":"unused"}]`},
  {INBOUND_COMPOSE, `"id":"unused","nodeId":"prepare"`, `"id":"unused","nodeId":"reply"`},
  {INBOUND_COMPOSE, `"id":"unused","nodeId":"prepare"`, `"id":"unused","nodeId":"missing"`},
  {INBOUND_FIRST, `"nodes":[`, `"nodes":[{"id":"unused","kind":"plugin","pluginId":"noko/handover-request","version":"1","config":{}},`},
  {INBOUND_FIRST, `"nodes":[`, `"nodes":[{"id":"unused","kind":"plugin","pluginId":"noko/chat-reply-worker","config":{"textTemplate":"bye"}},`},
 }) {
  source := inbound_replace(invalid.source,invalid.before,invalid.after,arena)
  if !testing.expect(t,source != "") { continue }
  _, error := inbound_apply(&f.owner,u8(i+1),.Import,{id = "chat-test", bytes = transmute([]u8)source})
  testing.expect_value(t,error,Error.Invalid_Input)
 }
 source := transmute([]u8)string(INBOUND_FIRST)
 large, le := make([]u8,MAX_ITEM_BYTES+1,arena)
 if !testing.expect(t,le == nil) { return }
 copy(large,source)
 _, too_large := inbound_apply(&f.owner,29,.Import,{id = "chat-test", bytes = large})
 testing.expect_value(t,too_large,Error.Invalid_Input)
 bundle, be := encode_bundle({{path = "workflow.json", kind = .File, length = len(source), bytes = source}},MAX_ITEM_BYTES,arena)
 if !testing.expect_value(t,be,Error.None) { return }
 _, bundled := inbound_apply(&f.owner,30,.Import,{id = "chat-test", bytes = source, bundle_body = bundle})
 testing.expect_value(t,bundled,Error.Invalid_Input)
 for inputs in ([?]host.Inputs{{bindings = {{name = "extra", value = "text"}}}, {dependencies = {"other"}}}) {
  _, error := inbound_apply(&f.owner,31,.Import,{id = "chat-test", bytes = source, inputs = inputs})
  testing.expect_value(t,error,Error.Invalid_Input)
 }
 testing.expect_value(t,sql_scalar(f.owner.db,"SELECT count(*) FROM receipts",0),Error.None)
 key, error := inbound_apply(&f.owner,32,.Import,{id = "chat-test", bytes = source})
 if !testing.expect_value(t,error,Error.None) { return }
 second, updated := inbound_apply(&f.owner,33,.Update,{id = key.id, expected = key, bytes = source})
 if !testing.expect_value(t,updated,Error.None) { return }
 for inputs in ([?]host.Inputs{{bindings = {{name = "extra", value = "text"}}}, {dependencies = {"other"}}}) {
  _, ie := inspect_inputs(&f.owner,INBOUND_CALLER,key.id,key,inputs,a)
  testing.expect_value(t,ie,Error.Invalid_Input)
  _, se := select_inbound(&f.owner,INBOUND_CALLER,second,inbound_expected(INBOUND_FIRST),a,inputs)
  testing.expect_value(t,se,Error.Invalid_Input)
  _, re := inbound_apply(&f.owner,34,.Restore,{id = key.id, expected = second, target = key, inputs = inputs})
  testing.expect_value(t,re,Error.Invalid_Input)
 }
 testing.expect_value(t,sql_scalar(f.owner.db,"SELECT count(*) FROM receipts",2),Error.None)
}

@(test)
inbound_catalog_refuses_corrupt_body_identity_and_digests :: proc(t: ^testing.T) {
 for change in ([?]struct{sql: cstring, expected: Error}{
  {"UPDATE content SET bytes=CAST(replace(CAST(bytes AS TEXT),'Synthetic','synthetIC') AS BLOB)", .Damaged_Snapshot},
  {"UPDATE history SET digest=CAST(zeroblob(32)||substr(digest,33) AS BLOB)", .Damaged_Snapshot},
  {"UPDATE history SET digest=CAST(substr(digest,1,32)||zeroblob(32) AS BLOB)", .Conflict},
  {"UPDATE history SET tag=x'03'", .Damaged_Snapshot},
  {nil, .Invalid_Input},
 }) {
  f: Inbound_Fixture
  defer inbound_fixture_close(t,&f)
  if !inbound_fixture_open(t,&f) { return }
  a := context.allocator
  first, error := inbound_apply(&f.owner,1,.Import,{id = "chat-test", bytes = transmute([]u8)string(INBOUND_FIRST)})
  if !testing.expect_value(t,error,Error.None) { return }
  second, updated := inbound_apply(&f.owner,2,.Update,{id = first.id, expected = first, bytes = transmute([]u8)string(INBOUND_FIRST)})
  if !testing.expect_value(t,updated,Error.None) { return }
  if change.expected == .Invalid_Input {
   // Rehash exact bytes under a different embedded ID, isolating the ID
   // check from source and instance integrity checks.
   changed :: `{"id":"wrong-id","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"Synthetic reply"}}],"steps":[{"id":"reply","nodeId":"reply"}]}`
   pair := inbound_expected(changed)
   hashes: [64]u8
   copy(hashes[:32],pair.revision[:])
   copy(hashes[32:],pair.instance[:])
   source_stmt, ss := sql_prepare(f.owner.db,"UPDATE content SET bytes=?1")
   if !testing.expect_value(t,ss,Error.None) { return }
   testing.expect_value(t,sql_bind_blob(source_stmt,1,transmute([]u8)string(changed)),Error.None)
   testing.expect_value(t,sql_error(sqlite3_step(source_stmt)),Error.None)
   testing.expect_value(t,sql_finish(source_stmt),Error.None)
   hash_stmt, hs := sql_prepare(f.owner.db,"UPDATE history SET digest=?1, size=?2")
   if !testing.expect_value(t,hs,Error.None) { return }
   testing.expect_value(t,sql_bind_blob(hash_stmt,1,hashes[:]),Error.None)
   testing.expect_value(t,sql_error(sqlite3_bind_int64(hash_stmt,2,i64(len(changed)))),Error.None)
   testing.expect_value(t,sql_error(sqlite3_step(hash_stmt)),Error.None)
   testing.expect_value(t,sql_finish(hash_stmt),Error.None)
  } else {
   testing.expect_value(t,sql_execute(f.owner.db,change.sql),Error.None)
  }
  expected := .Damaged_Snapshot if change.expected == .Invalid_Input else change.expected
  _, ie := inspect(&f.owner,INBOUND_CALLER,second.id,second,a)
  testing.expect_value(t,ie,expected)
  stored, re := registry_detail(&f.owner,INBOUND_CALLER,second.id,true,a,require_complete_file = true)
  defer release_registry_detail(&stored,a)
  testing.expect(t,re == expected && stored.bytes == nil)
  selection, se := select_inbound(&f.owner,INBOUND_CALLER,second,inbound_expected(INBOUND_FIRST),a)
  testing.expect(t,se == expected && selection == {})
  _, restore := inbound_apply(&f.owner,3,.Restore,{id = first.id, expected = second, target = first})
  testing.expect_value(t,restore,expected)
  testing.expect_value(t,sql_scalar(f.owner.db,"SELECT count(*) FROM receipts",2),Error.None)
 }
}

@(private = "file")
Inbound_Fail_Allocator :: struct {tracking: mem.Tracking_Allocator, remaining: int}

@(private = "file")
inbound_fail_alloc :: proc(
 user: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
 old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
 state := (^Inbound_Fail_Allocator)(user)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  if state.remaining == 0 { return nil, .Out_Of_Memory }
  state.remaining -= 1
 }
 return mem.tracking_allocator_proc(&state.tracking,mode,size,alignment,old,old_size,loc)
}

@(test)
inbound_selection_allocation_failures_leave_no_slot_or_pin :: proc(t: ^testing.T) {
 f: Inbound_Fixture
 defer inbound_fixture_close(t,&f)
 if !inbound_fixture_open(t,&f) { return }
 key, imported := inbound_apply(&f.owner,1,.Import,{id = "chat-test", bytes = transmute([]u8)string(INBOUND_COMPOSE)})
 if !testing.expect_value(t,imported,Error.None) { return }
 pair := inbound_expected(INBOUND_COMPOSE)
 completed := false
 for budget in 0 ..< 128 {
  failure := Inbound_Fail_Allocator{remaining = budget}
  mem.tracking_allocator_init(&failure.tracking,context.allocator)
  defer mem.tracking_allocator_destroy(&failure.tracking)
  a := mem.Allocator{inbound_fail_alloc,&failure}
  selection, error := select_inbound(&f.owner,INBOUND_CALLER,key,pair,a)
  if error == .None {
   completed = true
   testing.expect_value(t,finish_inbound(&selection),Error.None)
  } else {
   testing.expect(t,error == .Out_Of_Memory && selection == {})
  }
  testing.expect(t,len(failure.tracking.allocation_map) == 0)
  if completed { break }
 }
 testing.expect(t,completed)
 _, deleted := inbound_apply(&f.owner,2,.Delete,{id = key.id, expected = key})
 testing.expect_value(t,deleted,Error.None)
}
