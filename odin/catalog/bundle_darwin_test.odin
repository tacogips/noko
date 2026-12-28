#+test
package catalog

import "core:testing"
import "core:mem"
import "core:crypto/sha2"
import fp "../flowplan"
import "core:sys/posix"
import "core:strings"
import host "../planhost"

BUNDLE_SIMPLE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
BUNDLE_AUTHOR :: Caller{principal = "fixture", read = true, source = true, author = true, delete = true}

bundle_test_body :: proc(root: string, asset: string, executable := false, path := "payload", directory := "") -> ([]u8, Error) {
 entries := [?]Bundle_Entry{
  {path = directory, kind = .Directory},
  {path = path, kind = .File, bytes = transmute([]u8)asset, executable = executable},
  {path = BUNDLE_ROOT, kind = .File, bytes = transmute([]u8)root},
 }
 return encode_bundle(entries[1 if directory == "" else 0:],MAX_ITEM_BYTES,context.allocator)
}

bundle_test_apply :: proc(o: ^Owner, intent: Intent, item: Change_Item, request: u8, a := context.allocator) -> Error {
 items := [?]Change_Item{item}
 receipt, err := apply(o,BUNDLE_AUTHOR,{0 = request},{intent = intent, items = items[:], reason = "bundle test"},a)
 release_receipt(&receipt)
 return err
}

@(test)
bundle_inventory_exact_keys_pairs_and_restore :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 a := context.allocator
 original := Snapshot{authority = owner.root.authority, id = "demo", sequence = 1}
 previous := original
 pairs: [5]Digest_Pair
 bodies: [5][]u8
 defer for body in bodies { delete(body) }
 revisions := [?]struct { asset, path, directory: string, execute: bool }{
  {"a", "payload", "", false}, {"b", "payload", "", false}, {"b", "payload", "", true},
  {"b", "renamed", "", true}, {"b", "renamed", "empty", true},
 }
 for revision,i in revisions {
  body, err := bundle_test_body(BUNDLE_SIMPLE,revision.asset,revision.execute,revision.path,revision.directory)
  if !testing.expect_value(t,err,Error.None) { return }
  bodies[i] = body
  item := Change_Item{id = "demo", expected = previous, bytes = transmute([]u8)string(BUNDLE_SIMPLE), bundle_body = body}
  if !testing.expect_value(t,bundle_test_apply(&owner,.Update,item,u8(10+i)),Error.None) { return }
  testing.expect_value(t,bundle_test_apply(&owner,.Update,item,u8(10+i)),Error.None)
  previous.sequence += 1
  detail, de := detail_inputs(&owner,BUNDLE_AUTHOR,"demo",previous,false,{},a)
  defer release_detail(&detail)
  if !testing.expect_value(t,de,Error.None) { return }
  pairs[i] = {detail.revision,detail.instance}
  testing.expect(t, detail.view.revision == detail.revision && detail.view.instance == detail.instance)
  for earlier in pairs[:i] { testing.expect(t,earlier.revision != detail.revision && earlier.instance != detail.instance) }
  exported, ee := detail_inputs(&owner,BUNDLE_AUTHOR,"demo",previous,true,{},a)
  testing.expect(t,ee == .Unsupported && exported.bytes == nil)
  release_detail(&exported)
 }
 for revision,i in revisions {
  key := original
  key.sequence = i64(i+2)
  good, err := inventory_inputs(&owner,BUNDLE_AUTHOR,key,pairs[i],{},a)
  defer release_inventory(&good)
  if !testing.expect_value(t,err,Error.None) { return }
  slot := 1 if revision.directory != "" else 0
  testing.expect(t,good.entries[slot].path == revision.path && string(good.entries[slot].bytes) == revision.asset &&
                   good.entries[slot].executable == revision.execute && string(good.entries[slot+1].bytes) == BUNDLE_SIMPLE)
  other, refusal := inventory_inputs(&owner,BUNDLE_AUTHOR,key,pairs[(i+1)%len(pairs)],{},a)
  testing.expect(t,refusal == .Conflict && other.entries == nil)
  release_inventory(&other)
 }
 restored := original
 restored.sequence = 2
 if !testing.expect_value(t,bundle_test_apply(&owner,.Restore,{id = "demo",expected = previous,target = restored},20),Error.None) { return }
 previous.sequence += 1
 for reader in ([?]Caller{{principal = "fixture", read = true},{principal = "fixture", source = true},{read = true, source = true}}) {
  refused, err := inventory_inputs(&owner,reader,previous,pairs[0],{},a)
  testing.expect(t, err == .Unauthorized && refused.entries == nil)
  release_inventory(&refused)
 }
 for key in ([?]Snapshot{{}, {authority = {0 = 9}, id = "demo", sequence = previous.sequence}, {authority = original.authority,id = "../demo",sequence = previous.sequence}, {authority = original.authority,id = "unknown",sequence = previous.sequence}}) {
  refused, err := inventory_inputs(&owner,BUNDLE_AUTHOR,key,pairs[0],{},a)
  testing.expect(t,err == (.Missing if key.id == "unknown" else .Invalid_Input) && refused.entries == nil)
  release_inventory(&refused)
 }
 inventory, err := inventory_inputs(&owner,BUNDLE_AUTHOR,previous,pairs[0],{},a)
 testing.expect_value(t,err,Error.None)
 if len(inventory.entries) == 2 { testing.expect_value(t,string(inventory.entries[0].bytes),"a") }
 release_inventory(&inventory)
 testing.expect_value(t,bundle_test_apply(&owner,.Delete,{id = "demo", expected = previous},21),Error.None)
 previous.sequence += 1
 deleted, tomb := inventory_inputs(&owner,BUNDLE_AUTHOR,previous,pairs[0],{},a)
 testing.expect(t,tomb == .Missing && deleted.entries == nil)
 release_inventory(&deleted)
}

@(test)
bundle_command_inventory_never_pins :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 a := context.allocator
 root := transmute([]u8)string(`{"format":"noko-plan-2","id":"demo","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"n","nodeFile":"node"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"c","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`)
 node := transmute([]u8)string(`{"id":"n","kind":"command","command":{"argv":["/usr/bin/true"],"output":"status"},"executable":"app","contextPath":"ctx"}`)
 entries := [?]Bundle_Entry{
  {path = "app", kind = .File, executable = true, bytes = {0,1,2}},
  {path = "ctx", kind = .Directory},
  {path = "node", kind = .File, bytes = node},
  {path = BUNDLE_ROOT, kind = .File, bytes = root},
 }
 body, be := encode_bundle(entries[:],MAX_ITEM_BYTES,a)
 if !testing.expect_value(t,be,Error.None) { return }
 defer delete(body)
 old := Snapshot{authority = owner.root.authority,id = "demo",sequence = 1}
 change := Change_Item{id = "demo", expected = old, bytes = root, bundle_body = body}
 if !testing.expect_value(t,bundle_test_apply(&owner,.Update,change,31),Error.None) { return }
 var_key := old
 var_key.sequence = 2
 meta, de := detail(&owner,BUNDLE_AUTHOR,"demo",var_key,false,a)
 defer release_detail(&meta)
 if !testing.expect_value(t,de,Error.None) { return }
 pair := Digest_Pair{meta.revision,meta.instance}
 info, ie := inventory_inputs(&owner,BUNDLE_AUTHOR,var_key,pair,{},a)
 testing.expect(t,ie == .None && len(info.entries) == 4)
 release_inventory(&info)
 selected, se := select_plan_inputs(&owner,BUNDLE_AUTHOR,var_key,pair.revision,pair.instance,{},a)
 testing.expect(t,se == .Unsupported && selected.plan == nil && selected.slot == 0)
 durable, dre := select_durable(&owner,BUNDLE_AUTHOR,var_key,pair,{},a)
 testing.expect(t,dre == .Unsupported && !durable.live)
 registry, re := registry_detail(&owner,BUNDLE_AUTHOR,"demo",true,a,require_complete_file = true)
 testing.expect(t,re == .Unsupported && registry.bytes == nil)
 release_registry_detail(&registry,a)
 loaded, le := load_snapshot(&owner,var_key,a,nil,host.Inputs{})
 testing.expect(t,le == .None && loaded.tag == 2)
 release_snapshot(&loaded)

 edit := Definition_Request{action = .Update,id = "demo",version = 2,revision = 2,request = {0 = 32},
                            node = "seed",text = "changed",actor = "fixture",reason = "edit the inline seed"}
 edited, edit_err := edit_definition(&owner,BUNDLE_AUTHOR,edit,a)
 defer release_definition_result(&edited)
 if !testing.expect(t,edit_err == .None && edited.revision == 3) { return }
 var_key.sequence = 3
 after, after_error := load_snapshot(&owner,var_key,a)
 defer release_snapshot(&after)
 if !testing.expect(t,after_error == .None && after.tag == 2 && after.revision != pair.revision) { return }
 parsed: [BUNDLE_MAX_ENTRIES]Bundle_Entry
 n, index, valid := parse_bundle(after.body,&parsed)
 testing.expect(t,valid && n == 4 && index == 3 && string(parsed[2].bytes) == string(node) &&
                  strings.contains(string(after.bytes),`"nodeFile":"node"`) &&
                  strings.contains(string(after.bytes),`"text":"changed"`))
}

@(test)
bundle_allocation_failures_leave_no_partial_revision_or_inventory :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 a := context.allocator
 body, err := bundle_test_body(BUNDLE_SIMPLE,"binary")
 if !testing.expect_value(t,err,Error.None) { return }
 defer delete(body)
 key := Snapshot{authority = owner.root.authority,id = "demo",sequence = 1}
 item := Change_Item{id = "demo",expected = key,bytes = transmute([]u8)string(BUNDLE_SIMPLE),bundle_body = body}
 done := false
 for allowance in 0..<512 {
  audit: Sized
  bundle_audit(&audit,allowance,a)
  why := bundle_test_apply(&owner,.Update,item,51,{sized_proc,&audit})
  check_bundle_audit(t,&audit)
  if why == .None { done = true; break }
  testing.expect_value(t,why,Error.Out_Of_Memory)
  testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM history",1),Error.None)
  testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM receipts",1),Error.None)
 }
 if !testing.expect(t,done) { return }
 key.sequence = 2
 meta, me := detail(&owner,BUNDLE_AUTHOR,"demo",key,false,a)
 defer release_detail(&meta)
 if !testing.expect_value(t,me,Error.None) { return }
 pair := Digest_Pair{meta.revision,meta.instance}
 done = false
 for allowance in 0..<512 {
  audit: Sized
  bundle_audit(&audit,allowance,a)
  inv, why := inventory_inputs(&owner,BUNDLE_AUTHOR,key,pair,{}, {sized_proc,&audit})
  if why != .None {
   testing.expect(t,why == .Out_Of_Memory && inv.entries == nil && inv.sequence == 0)
  }
  release_inventory(&inv)
  release_inventory(&inv)
  check_bundle_audit(t,&audit)
  if why == .None { done = true; break }
 }
 testing.expect(t,done && !owner.quarantined)
}

bundle_audit :: proc(audit: ^Sized, allowance: int, a: mem.Allocator) {
 audit.left = allowance
 mem.tracking_allocator_init(&audit.track,a)
 audit.track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
}

check_bundle_audit :: proc(t: ^testing.T, audit: ^Sized) {
 testing.expect(t,audit.wrong == 0 && len(audit.track.allocation_map) == 0 && len(audit.track.bad_free_array) == 0)
 mem.tracking_allocator_destroy(&audit.track)
}

@(test)
bundle_capture_allocation_failures_and_exact_frame_budget :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 root := posix.FD(fd)
 if !testing.expect(t,posix.mkdirat(root,"tree",transmute(posix.mode_t)u16(0o700)) == {}) { return }
 file := posix.openat(root,"tree/workflow.json",{.CREAT,.EXCL,.WRONLY,.NOFOLLOW},transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t,file >= 0) { return }
 text := string(BUNDLE_SIMPLE)
 testing.expect_value(t,int(posix.write(file,raw_data(text),uint(len(text)))),len(text))
 testing.expect(t,posix.close(file) == {})
 total := 100+len("demo")+13+4+4+len("workflow.json")+1+1+4+32+len(text)
 a := context.allocator
 too_small, too_small_err := read_change_source(fd,"tree",nil,a,item_id = "demo",remaining = total-1)
 testing.expect(t,too_small_err == .Invalid_Input_File && too_small.bytes == nil && too_small.bundle_body == nil)
 release_change_source(&too_small)
 done := false
 for allowance in 0..<64 {
  audit: Sized
  bundle_audit(&audit,allowance,a)
  source, err := read_change_source(fd,"tree",nil,{sized_proc,&audit},item_id = "demo",remaining = total)
  if err == .None {
   done = true
   testing.expect_value(t,change_item_size({id = "demo",bytes = source.bytes,bundle_body = source.bundle_body}),total)
   testing.expect_value(t,string(source.bytes),text)
  } else {
   testing.expect(t,err == .Out_Of_Memory && source.bytes == nil && source.bundle_body == nil)
  }
  release_change_source(&source)
  release_change_source(&source)
  check_bundle_audit(t,&audit)
  if done { break }
 }
 testing.expect(t,done)
 st: posix.stat_t
 testing.expect(t,posix.fstat(root,&st) == {})
}

@(test)
bundle_batch_refuses_bad_last_member_without_committing :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 a := context.allocator
 alpha, ae := strings.replace_all(BUNDLE_SIMPLE,`"demo"`,`"alpha"`,a)
 if !testing.expect(t,ae) { return }
 defer delete(alpha,a)
 beta, be := strings.replace_all(BUNDLE_SIMPLE,`"demo"`,`"beta"`,a)
 if !testing.expect(t,be) { return }
 defer delete(beta,a)
 bad, bad_error := strings.replace_all(alpha,`"kind":"literal","text":"a"`,`"nodeFile":"unavailable"`,a)
 if !testing.expect(t,bad_error) { return }
 defer delete(bad,a)
 invalid_body, ie := bundle_test_body(bad,"unused")
 if !testing.expect_value(t,ie,Error.None) { return }
 defer delete(invalid_body,a)
 valid_body, ve := bundle_test_body(alpha,"unused")
 if !testing.expect_value(t,ve,Error.None) { return }
 defer delete(valid_body,a)
 items := [?]Change_Item{{id = "beta",bytes = transmute([]u8)beta}, {id = "alpha",bytes = transmute([]u8)bad,bundle_body = invalid_body}}
 change := Change{intent = .Import,items = items[:],reason = "mixed"}
 refused, err := apply(&owner,BUNDLE_AUTHOR,{0 = 60},change,a)
 testing.expect(t,err == .Invalid_Input && refused.items == nil)
 release_receipt(&refused)
 testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM history",1),Error.None)
 testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM receipts",1),Error.None)
 items[1].bytes, items[1].bundle_body = transmute([]u8)alpha, valid_body
 accepted, success := apply(&owner,BUNDLE_AUTHOR,{0 = 60},change,a)
 defer release_receipt(&accepted)
 testing.expect(t,success == .None && len(accepted.items) == 2)
 changed, ce := bundle_test_body(alpha,"changed")
 if !testing.expect_value(t,ce,Error.None) { return }
 defer delete(changed,a)
 items[1].bundle_body = changed
 conflict, why := apply(&owner,BUNDLE_AUTHOR,{0 = 60},change,a)
 testing.expect(t,why == .Request_Conflict && conflict.items == nil)
 release_receipt(&conflict)
}

@(test)
bundle_inventory_rechecks_bindings_and_exact_permissions :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 a := context.allocator
 root :: `{"format":"noko-plan-1","id":"demo","entryStepId":"s","requires":["proof"],"parameters":[{"name":"p","type":"text"}],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}]}`
 body, be := bundle_test_body(root,"unreferenced")
 if !testing.expect_value(t,be,Error.None) { return }
 defer delete(body)
 old := Snapshot{authority = owner.root.authority,id = "demo",sequence = 1}
 legacy, le := detail(&owner,BUNDLE_AUTHOR,"demo",old,false,a)
 defer release_detail(&legacy)
 if !testing.expect_value(t,le,Error.None) { return }
 legacy_inventory, lie := inventory_inputs(&owner,BUNDLE_AUTHOR,old,{legacy.revision,legacy.instance},{},a)
 testing.expect(t,lie == .None && len(legacy_inventory.entries) == 1)
 if len(legacy_inventory.entries) == 1 {
  e := legacy_inventory.entries[0]
  testing.expect(t,e.path == "workflow.json" && e.kind == .File && !e.executable &&
                   e.digest == legacy.revision && string(e.bytes) == BUNDLE_SIMPLE)
 }
 release_inventory(&legacy_inventory)
 bindings := [?]fp.Binding{{name = "p",value = "one"}}
 permissions := [?]string{"proof"}
 inputs := host.Inputs{bindings = bindings[:],dependencies = permissions[:]}
 change := Change_Item{id = "demo",expected = old,bytes = transmute([]u8)string(root),bundle_body = body,inputs = inputs}
 if !testing.expect_value(t,bundle_test_apply(&owner,.Update,change,70),Error.None) { return }
 key := old
 key.sequence = 2
 // Independently apply the bundle instance domain to the ordinary compiler
 // instance for a root whose projection is byte-identical.
 plain, diagnostic := host.open_inputs(change.bytes,inputs,host.definition_caps(),a)
 defer fp.release(&plain)
 if !testing.expect_value(t,diagnostic.code,fp.Code.None) { return }
 ordinary, got := fp.summary(&plain)
 if !testing.expect(t,got) { return }
 hash: sha2.Context_256
 want: Digest_Pair
 sha2.init_256(&hash)
 sha2.update(&hash,body)
 sha2.final(&hash,want.revision[:])
 sha2.init_256(&hash)
 sha2.update(&hash,transmute([]u8)string("noko-bundle-instance-1"))
 sha2.update(&hash,want.revision[:])
 sha2.update(&hash,ordinary.instance[:])
 sha2.final(&hash,want.instance[:])
 inventory, err := inventory_inputs(&owner,BUNDLE_AUTHOR,key,want,inputs,a)
 defer release_inventory(&inventory)
 testing.expect(t,err == .None && inventory.revision == want.revision && inventory.instance == want.instance)
 for i in 0..<4 {
  attempt := inputs
  expected := Error.Invalid_Input
  altered := [?]fp.Binding{{name = "p",value = "two"}}
  surplus := [?]string{"proof","extra"}
  switch i {
  case 0: attempt.bindings = nil
  case 1: attempt.bindings = altered[:]; expected = .Conflict
  case 2: attempt.dependencies = nil; expected = .Unauthorized
  case 3: attempt.dependencies = surplus[:]; expected = .Unauthorized
  }
  refused, why := inventory_inputs(&owner,BUNDLE_AUTHOR,key,want,attempt,a)
  testing.expect_value(t,why,expected)
  testing.expect(t,refused.entries == nil && refused.sequence == 0)
  release_inventory(&refused)
 }
}
