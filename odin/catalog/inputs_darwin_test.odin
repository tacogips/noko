#+test
package catalog

import "core:testing"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"

@(private="file")
INPUT_SOURCE :: `{"format":"noko-plan-1","id":"demo","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

@(private="file")
Input_Fixture :: struct { fd: i32, root: Verified_Root, owner: Owner }

@(private="file")
open_input_fixture :: proc(t: ^testing.T, f: ^Input_Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-inputs.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return false }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return false }
 f.fd = i32(posix.open(cstring(&path[0]), {}))
 if f.fd < 0 { testing.expect(t, false); return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(f.fd), &st) != {} { testing.expect(t, false); return false }
 f.root = Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 err: Error
 f.owner, err = open(f.root, .Init, context.allocator)
 testing.expect(t, err == .None)
 return err == .None
}

@(private="file")
reopen_input_fixture :: proc(t: ^testing.T, f: ^Input_Fixture) -> bool {
 testing.expect(t, close(&f.owner) == .None)
 err: Error
 f.owner, err = open(f.root, .Existing, context.allocator)
 testing.expect(t, err == .None)
 return err == .None
}

@(test)
productivity_registration_requires_literal_entry :: proc(t: ^testing.T) {
 native_entry :: `{"format":"noko-plan-2","id":"read-doc","entryStepId":"use","nodes":[{"id":"target","kind":"native","native":{"op":"docs.document_get","version":1,"account":"dr","operands":{"document-id":"D1"}}}],"steps":[{"id":"use","nodeId":"target"}],"transitions":[]}`
 source :: `{"format":"noko-plan-2","id":"read-doc","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"start"},{"id":"target","kind":"native","native":{"op":"docs.document_get","version":1,"account":"dr","operands":{"document-id":"D1"}}}],"steps":[{"id":"start","nodeId":"seed"},{"id":"use","nodeId":"target"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"use"}}]}`
 f: Input_Fixture
 if !open_input_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 defer _ = close(&f.owner)
 a := context.allocator
 caller := Caller{principal = "local", author = true, read = true, source = true}
 key := Request_ID{0 = 1}
 items := [1]Change_Item{{id = "read-doc", bytes = transmute([]u8)string(native_entry)}}
 change := Change{intent = .Import, items = items[:], reason = "workflow register"}

 _, diagnostic, preview_error := preview_registration(items[0], a)
 testing.expect_value(t, preview_error, Error.Invalid_Input)
 testing.expect_value(t, diagnostic.code, fp.Code.Invalid_Entry)
 rejected, rejection := apply(&f.owner, caller, key, change, a)
 defer release_receipt(&rejected)
 testing.expect_value(t, rejection, Error.Invalid_Input)
 absent, absent_error := detail(&f.owner, caller, "read-doc", {}, false, a)
 defer release_detail(&absent)
 testing.expect_value(t, absent_error, Error.Missing)

 // Reuse the same request key after rejection. Preview must leave it free too.
 items[0].bytes = transmute([]u8)string(source)
 preview, _, err := preview_registration(items[0], a)
 if !testing.expect_value(t, err, Error.None) { return }
 want := bundle_hash(items[0].bytes)
 testing.expect(t, preview.natives == 1 && preview.content == .Plan && preview.digests.revision == want)
 receipt, published := apply(&f.owner, caller, key, change, a)
 defer release_receipt(&receipt)
 if !testing.expect(t, published == .None && receipt.commit == 1 && len(receipt.items) == 1) { return }
 if !reopen_input_fixture(t, &f) { return }
 snap := receipt.items[0].key
 testing.expect(t, snap.id == "read-doc" && snap.sequence == 1)
 stored, read_error := detail(&f.owner, caller, snap.id, snap, true, a)
 defer release_detail(&stored)
 testing.expect_value(t, read_error, Error.None)
 testing.expect(t, stored.current && stored.active && stored.revision == want && string(stored.bytes) == source)
 testing.expect_value(t, stored.view, preview.view)
}

@(private="file")
expected_instance :: proc(t: ^testing.T, bindings: []fp.Binding) -> (fp.Summary, bool) {
 plan, d := fp.compile(transmute([]u8)string(INPUT_SOURCE), bindings, context.allocator)
 testing.expect(t, d.code == .None)
 if d.code != .None { return {}, false }
 defer fp.release(&plan)
 s, ok := fp.summary(&plan)
 return s, ok
}

@(test)
inputs_register_reopen_and_read :: proc(t: ^testing.T) {
 f: Input_Fixture
 if !open_input_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 defer _ = close(&f.owner)
 caller := Caller{principal = "alice", author = true, read = true, source = true}
 key: Request_ID; key[0] = 1
 bindings := [1]fp.Binding{{"p", "se=cret=é"}}
 permissions := [1]string{"db"}
 inputs := host.Inputs{bindings = bindings[:], dependencies = permissions[:]}
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)string(INPUT_SOURCE)}}
 change := Change{intent = .Import, items = items[:], reason = "import"}

 // Missing, partial and surplus inputs refuse before any receipt or row.
 for refused in ([]host.Inputs{{}, {bindings = bindings[:]}, {dependencies = permissions[:]}, {bindings = bindings[:], dependencies = []string{"db", "extra"}}}) {
  items[0].inputs = refused
  _, e := apply(&f.owner, caller, key, change, context.allocator)
  testing.expect(t, e == .Invalid_Input)
 }
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM receipts", 0) == .None)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM history", 0) == .None)

 items[0].inputs = inputs
 receipt, e := apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)
 // Same request key with another value conflicts. An exact retry replays.
 other := [1]fp.Binding{{"p", "other"}}
 items[0].inputs.bindings = other[:]
 _, e = apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Request_Conflict)
 items[0].inputs = inputs
 replay, re := apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, re == .None)
 if re == .None { release_receipt(&replay) }

 want, ok := expected_instance(t, bindings[:])
 testing.expect(t, ok)
 if !reopen_input_fixture(t, &f) { return }
 snap := Snapshot{authority = f.owner.root.authority, id = "demo", sequence = 1}

 // Reads need the inputs again, including after reopen.
 _, de := detail_inputs(&f.owner, caller, "demo", snap, false, {}, context.allocator)
 testing.expect(t, de == .Invalid_Input)
 d, de2 := detail_inputs(&f.owner, caller, "demo", snap, true, inputs, context.allocator)
 testing.expect(t, de2 == .None && d.revision == want.revision && d.instance == want.instance && string(d.bytes) == INPUT_SOURCE)
 if de2 == .None { release_detail(&d) }

 // A different value is a different instance, so the load fails closed.
 _, ce := detail_inputs(&f.owner, caller, "demo", snap, false, host.Inputs{bindings = other[:], dependencies = permissions[:]}, context.allocator)
 testing.expect(t, ce == .Conflict)
 // A surplus permission is denied before any projection.
 surplus := host.Inputs{bindings = bindings[:], dependencies = []string{"db", "extra"}}
 _, se := inspect_inputs(&f.owner, caller, "demo", snap, surplus, context.allocator)
 testing.expect(t, se == .Unauthorized)
 view, ie := inspect_inputs(&f.owner, caller, "demo", snap, inputs, context.allocator)
 testing.expect(t, ie == .None)
 _ = view

 // Selection binds the same inputs and re-admission needs its own profile.
 selected, sel := select_head_plan_inputs(&f.owner, caller, snap, inputs, context.allocator)
 testing.expect(t, sel == .None && selected.instance == want.instance)
 if sel == .None {
  testing.expect(t, admit_selection(&selected, inputs, host.runtime_caps(false, inputs)).code == .None)
  testing.expect(t, admit_selection(&selected, {bindings = bindings[:]}, host.runtime_caps(false, {})).code == .Denied)
  testing.expect(t, finish(&selected) == .None)
 }
 _, sel = select_head_plan_inputs(&f.owner, caller, snap, {}, context.allocator)
 testing.expect(t, sel == .Invalid_Input)
}

@(test)
inputs_update_restore_and_instance :: proc(t: ^testing.T) {
 f: Input_Fixture
 if !open_input_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 defer _ = close(&f.owner)
 caller := Caller{principal = "alice", author = true, read = true, source = true}
 first := [1]fp.Binding{{"p", "one"}}
 second := [1]fp.Binding{{"p", "two"}}
 permissions := [1]string{"db"}
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)string(INPUT_SOURCE), inputs = {first[:], permissions[:]}}}
 change := Change{intent = .Import, items = items[:], reason = "import"}
 key: Request_ID; key[0] = 1
 receipt, e := apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)

 // Update only the value. The revision is stable and the instance changes.
 snap1 := Snapshot{authority = f.owner.root.authority, id = "demo", sequence = 1}
 items[0].expected = snap1
 items[0].inputs.bindings = second[:]
 change.intent = .Update
 key[0] = 2
 receipt, e = apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)
 snap2 := Snapshot{authority = f.owner.root.authority, id = "demo", sequence = 2}
 a, ae := detail_inputs(&f.owner, caller, "demo", snap1, false, {first[:], permissions[:]}, context.allocator)
 b, be := detail_inputs(&f.owner, caller, "demo", snap2, false, {second[:], permissions[:]}, context.allocator)
 testing.expect(t, ae == .None && be == .None && a.revision == b.revision && a.instance != b.instance)

 // Stale expected head and bad inputs leave history unchanged.
 key[0] = 3
 _, e = apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Conflict)
 items[0].expected = snap2
 items[0].inputs = {}
 key[0] = 4
 _, e = apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Invalid_Input)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM history", 2) == .None)

 // Restore validates against its target, so the stored instance must match.
 change.intent = .Restore
 items[0].bytes = nil
 items[0].target = snap1
 items[0].inputs = {second[:], permissions[:]}
 key[0] = 5
 _, e = apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Conflict)
 items[0].inputs = {first[:], permissions[:]}
 receipt, e = apply(&f.owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e == .None { release_receipt(&receipt) }

 // Compare gives each side its own inputs.
 c, ce := compare_snapshots_inputs(&f.owner, caller, snap1, snap2, {first[:], permissions[:]}, {second[:], permissions[:]}, context.allocator)
 testing.expect(t, ce == .None && c.left_instance != c.right_instance)
 if ce == .None { release_comparison(&c) }
 _, ce = compare_snapshots_inputs(&f.owner, caller, snap1, snap2, {first[:], permissions[:]}, {first[:], permissions[:]}, context.allocator)
 testing.expect(t, ce == .Conflict)
}

@(test)
inputs_fingerprint_rules :: proc(t: ^testing.T) {
 authority: [16]u8; authority[0] = 1
 request: Request_ID; request[0] = 1
 caller := Caller{principal = "p", author = true}
 plain := [1]Change_Item{{id = "a", bytes = transmute([]u8)string("one")}}
 change := Change{intent = .Import, items = plain[:], reason = "edit"}
 original, err := change_fingerprint(authority, caller, request, change)
 testing.expect(t, err == .None)

 a := [2]fp.Binding{{"x", "1"}, {"y", "2"}}
 b := [2]fp.Binding{{"y", "2"}, {"x", "1"}}
 da := [2]string{"one", "two"}
 db := [2]string{"two", "one"}
 with := plain
 with[0].inputs = {a[:], da[:]}
 change.items = with[:]
 first, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, first != original)
 with[0].inputs = {b[:], db[:]}
 reordered, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, reordered == first)
 // Pairs and permissions are separate frames, so moving one changes it.
 changed := [2]fp.Binding{{"x", "1"}, {"y", "3"}}
 with[0].inputs = {changed[:], da[:]}
 value_change, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, value_change != first)
 with[0].inputs = {a[:], da[:1]}
 fewer, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, fewer != first)
 // The explicit empty set keeps the original fingerprint.
 with[0].inputs = {}
 empty, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, empty == original)
 // Over-limit sets are refused before any lookup.
 many: [65]fp.Binding
 for &m in many { m = {"n", "v"} }
 with[0].inputs = {many[:], nil}
 _, over := change_fingerprint(authority, caller, request, change)
 testing.expect(t, over == .Invalid_Input)
 // Delete takes no inputs.
 change.intent = .Delete
 with[0] = Change_Item{id = "a", expected = {authority = authority, id = "a", sequence = 1}, inputs = {a[:], nil}}
 _, del := change_fingerprint(authority, caller, request, change)
 testing.expect(t, del == .Unauthorized || del == .Invalid_Input)
}
