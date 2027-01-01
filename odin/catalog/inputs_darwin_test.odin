#+test
package catalog

import "core:testing"
import "core:mem"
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
 if posix.fstat(posix.FD(f.fd), &st) != {} {
  testing.expect(t, false)
  testing.expect(t, test_close(f.fd) == 0)
  return false
 }
 f.root = Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 err: Error
 f.owner, err = open(f.root, .Init, context.allocator)
 testing.expect(t, err == .None)
 if err != .None { testing.expect(t, test_close(f.fd) == 0) }
 return err == .None
}

@(private="file")
reopen_input_fixture :: proc(t: ^testing.T, f: ^Input_Fixture) -> bool {
 state, close_error := close_checked(&f.owner)
 if !testing.expect(t, state == .Closed && close_error == .None) { return false }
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
expected_instance :: proc(t: ^testing.T, bindings: []fp.Binding) -> (Digest_Pair, bool) {
 plan, d := fp.compile(transmute([]u8)string(INPUT_SOURCE), bindings, context.allocator)
 testing.expect(t, d.code == .None)
 if d.code != .None { return {}, false }
 defer fp.release(&plan)
 s, ok := fp.summary(&plan)
 return {s.revision, s.instance}, ok
}

@(private="file")
Input_Check :: struct {
 t: ^testing.T,
 calls: int,
 eligible: bool,
 want: Digest_Pair,
 id: string,
}

@(private="file")
input_check :: proc(ctx: rawptr, plan: ^fp.Plan) -> bool {
 probe := (^Input_Check)(ctx)
 probe.calls += 1
 summary, ok := fp.summary(plan)
 testing.expect(probe.t, ok && summary.id == probe.id)
 if probe.id == "demo" {
  testing.expect(probe.t, summary.parameters == 1 && summary.dependencies == 1)
 }
 testing.expect(probe.t, summary.revision == probe.want.revision && summary.instance == probe.want.instance)
 return probe.eligible
}

@(private="file")
expect_input_check :: proc(probe: ^Input_Check, o: ^Owner, caller: Caller, snap: Snapshot,
 inputs: host.Inputs, result: Head_Result, err: Error, calls: int,
 a := context.allocator, check: Head_Check = input_check, has_ctx := true, loc := #caller_location) -> bool {
 probe.calls = 0
 // lifetime: the probe and its test context are borrowed only during this synchronous call.
 got, pair, failure := check_head_inputs(o, caller, snap, inputs, a, check, rawptr(probe) if has_ctx else nil)
 matched := testing.expect_value(probe.t, got, result, loc = loc)
 matched = testing.expect_value(probe.t, failure, err, loc = loc) && matched
 matched = testing.expect_value(probe.t, pair, probe.want if err == .None else Digest_Pair{}, loc = loc) && matched
 return testing.expect_value(probe.t, probe.calls, calls, loc = loc) && matched
}

@(private="file")
expect_input_pin_absent :: proc(t: ^testing.T, dir: posix.FD, leaf: cstring = "0001", loc := #caller_location) -> bool {
 st: posix.stat_t
 status := posix.fstatat(dir, leaf, &st, {.SYMLINK_NOFOLLOW})
 return testing.expect(t, status != .OK && posix.errno() == .ENOENT, loc = loc)
}

@(private="file")
input_check_admission :: proc(probe: ^Input_Check, f: ^Input_Fixture, caller: Caller, snap: Snapshot, inputs, other, surplus: host.Inputs) {
 t := probe.t
 dir := posix.FD(f.fd)
 if !expect_input_pin_absent(t, dir) { return }
 probe.eligible = true

 foreign_snapshot := snap
 foreign_snapshot.authority[0] ~= 1
 stale := snap
 stale.sequence += 1
 missing := snap
 missing.id = "missing"
 expect_input_check(probe, nil, caller, snap, inputs, .Invalid, .Unauthorized, 0)
 expect_input_check(probe, &f.owner, {}, snap, inputs, .Invalid, .Unauthorized, 0)
 expect_input_check(probe, &f.owner, caller, foreign_snapshot, inputs, .Invalid, .Invalid_Input, 0)
 expect_input_check(probe, &f.owner, caller, stale, inputs, .Invalid, .Conflict, 0)
 expect_input_check(probe, &f.owner, caller, missing, inputs, .Invalid, .Missing, 0)
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Invalid_Input, 0, check = nil)
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Invalid_Input, 0, has_ctx = false)
 expect_input_check(probe, &f.owner, caller, snap, {}, .Invalid, .Invalid_Input, 0)
 expect_input_check(probe, &f.owner, caller, snap, other, .Invalid, .Conflict, 0)
 expect_input_check(probe, &f.owner, caller, snap, surplus, .Invalid, .Unauthorized, 0)

 f.owner.quarantined = true
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Unauthorized, 0)
 f.owner.quarantined = false

 // Each damage case uses the real reader, then rolls its fixture transaction back.
 for damage in ([?]cstring{"UPDATE content SET bytes=X'00'", "UPDATE content SET bytes=zeroblob(length(bytes))"}) {
  if !testing.expect_value(t, sql_execute(f.owner.db, "BEGIN"), Error.None) { return }
  if testing.expect_value(t, sql_execute(f.owner.db, damage), Error.None) {
   expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Damaged_Snapshot, 0)
  }
  if !testing.expect_value(t, sql_rollback(f.owner.db), Error.None) { return }
 }
 expect_input_pin_absent(t, dir)

 // Sweep the allocation budget through the first complete inspection. This
 // covers snapshot storage, the scratch arena and the admitted plan.
 probe.eligible = false
 for allowance in 0..<512 {
  audit: Sized
  bundle_audit(&audit, allowance, context.allocator)
  a := mem.Allocator{sized_proc, &audit}
  probe.calls = 0
  got, pair, err := check_head_inputs(&f.owner, caller, snap, inputs, a, input_check, probe)
  check_bundle_audit(t, &audit)
  if !expect_input_pin_absent(t, dir) { return }
  if err == .None {
   testing.expect(t, allowance > 0 && got == .Inspected && pair == probe.want && probe.calls == 1)
   return
  }
  if !testing.expect(t, err == .Out_Of_Memory && got == .Invalid && pair == (Digest_Pair{}) && probe.calls == 0) { return }
 }
 testing.expect(t, false, "inspection did not succeed within the allocation sweep")
}

@(private="file")
input_check_tag_two :: proc(probe: ^Input_Check, f: ^Input_Fixture) -> bool {
 t := probe.t
 source :: `{"format":"noko-local-v1","id":"bundle","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"bundled"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 body, err := bundle_test_body(source, "asset")
 if !testing.expect_value(t, err, Error.None) { return false }
 defer delete(body)
 item := Change_Item{id = "bundle", bytes = transmute([]u8)string(source), bundle_body = body}
 if !testing.expect_value(t, bundle_test_apply(&f.owner, .Import, item, 2), Error.None) { return false }
 key := Snapshot{authority = f.owner.root.authority, id = item.id, sequence = 1}
 refused := expect_input_check(probe, &f.owner, BUNDLE_AUTHOR, key, {}, .Invalid, .Unsupported, 0)
 return expect_input_pin_absent(t, posix.FD(f.fd), "0002") && refused
}

@(private="file")
input_check_bad_leaves :: proc(probe: ^Input_Check, f: ^Input_Fixture, caller: Caller, snap: Snapshot, inputs: host.Inputs) {
 t := probe.t
 dir := posix.FD(f.fd)
 if !expect_input_pin_absent(t, dir) { return }

 mode := transmute(posix.mode_t)u16(0o600)
 sentinel := posix.openat(dir, "sentinel", {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, mode)
 if !testing.expect(t, sentinel >= 0) { return }
 defer testing.expect(t, posix.unlinkat(dir, "sentinel", {}) == .OK)
 defer testing.expect(t, posix.close(sentinel) == .OK)
 data := [1]u8{42}
 if !testing.expect(t, posix.write(sentinel, &data[0], 1) == 1) { return }

 for leaf in ([?]cstring{"absent-target", "sentinel"}) {
  if !testing.expect(t, posix.symlinkat(leaf, dir, "0001") == .OK) { return }
  defer testing.expect(t, posix.unlinkat(dir, "0001", {}) == .OK)
  before, after: posix.stat_t
  if !testing.expect(t, posix.fstatat(dir, "0001", &before, {.SYMLINK_NOFOLLOW}) == .OK) { return }
  // Even an otherwise unusable pin name must not affect a policy refusal.
  probe.eligible = false
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Inspected, .None, 1)
  probe.eligible = true
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Invalid_Input, 1)
  if !testing.expect(t, posix.fstatat(dir, "0001", &after, {.SYMLINK_NOFOLLOW}) == .OK) { return }
  testing.expect(t, posix.S_ISLNK(after.st_mode) && before.st_ino == after.st_ino)
  expect_input_pin_absent(t, dir, "absent-target")
 }
 {
  if !testing.expect(t, posix.linkat(dir, "sentinel", dir, "0001", {}) == .OK) { return }
  defer testing.expect(t, posix.unlinkat(dir, "0001", {}) == .OK)
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Corrupt, 1)
  link, target: posix.stat_t
  if !testing.expect(t, posix.fstatat(dir, "0001", &link, {.SYMLINK_NOFOLLOW}) == .OK && posix.fstat(sentinel, &target) == .OK) { return }
  testing.expect(t, link.st_ino == target.st_ino && target.st_nlink == 2 && target.st_size == 1)
  // A refused open of this inode must not leave a shared fence behind.
  testing.expect(t, flock(i32(sentinel), LOCK_EX | LOCK_NB) == 0)
 }
 {
  // Move a fixture-owned inode through the ordinal name, then substitute a
  // different inode. The old descriptor must cease to validate for the name.
  if !testing.expect(t, posix.renameat(dir, "sentinel", dir, "0001") == .OK) { return }
  _, owned := validate_identity(f.fd, i32(sentinel), "0001", false)
  testing.expect(t, owned)
  if !testing.expect(t, posix.renameat(dir, "0001", dir, "sentinel") == .OK) { return }
  wrong_mode := posix.openat(dir, "0001", {.CREAT, .EXCL, .RDWR, .CLOEXEC}, mode)
  if !testing.expect(t, wrong_mode >= 0) { return }
  defer testing.expect(t, posix.unlinkat(dir, "0001", {}) == .OK)
  defer testing.expect(t, posix.close(wrong_mode) == .OK)
  _, replaced := validate_identity(f.fd, i32(sentinel), "0001", false)
  testing.expect(t, !replaced)
  if !testing.expect(t, posix.fchmodat(dir, "0001", {.IRUSR, .IWUSR, .IXUSR}, {}) == .OK) { return }
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Corrupt, 1)
  st: posix.stat_t
  if !testing.expect(t, posix.fstatat(dir, "0001", &st, {.SYMLINK_NOFOLLOW}) == .OK) { return }
  testing.expect(t, transmute(u16)st.st_mode & 0o7777 == 0o700)
 }
 {
  // RDWR open of a directory fails, and exclusive creation finds it occupied.
  if !testing.expect(t, posix.mkdirat(dir, "0001", transmute(posix.mode_t)u16(0o700)) == .OK) { return }
  defer testing.expect(t, posix.unlinkat(dir, "0001", {.REMOVEDIR}) == .OK)
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Invalid_Input, 1)
  st: posix.stat_t
  if !testing.expect(t, posix.fstatat(dir, "0001", &st, {.SYMLINK_NOFOLLOW}) == .OK) { return }
  testing.expect(t, posix.S_ISDIR(st.st_mode))
 }
 if !testing.expect(t, posix.lseek(sentinel, 0, .SET) == 0) { return }
 readback: [2]u8
 testing.expect(t, posix.read(sentinel, &readback[0], 2) == 1 && readback[0] == data[0])
}

@(private="file")
input_check_full :: proc(probe: ^Input_Check, f: ^Input_Fixture, caller: Caller, snap: Snapshot, inputs: host.Inputs) {
 t := probe.t
 source :: `{"format":"noko-local-v1","id":"other","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"other"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 item := Change_Item{id = "other", bytes = transmute([]u8)string(source)}
 preview, _, err := preview_registration(item, context.allocator)
 if !testing.expect_value(t, err, Error.None) { return }
 if !testing.expect_value(t, bundle_test_apply(&f.owner, .Import, item, 3), Error.None) { return }
 key := Snapshot{authority = f.owner.root.authority, id = item.id, sequence = 1}
 if !expect_input_pin_absent(t, posix.FD(f.fd), "0003") { return }

 // The catalog gates run this package serially. Fill slots through public
 // selection on this fixture and release only the selections acquired here.
 held: [16]Selection
 defer for &selection in held {
  if selection.slot != 0 { testing.expect_value(t, finish(&selection), Error.None) }
 }
 for &selection in held {
  selection, err = select_head_plan_inputs(&f.owner, caller, snap, inputs, context.allocator)
  if !testing.expect_value(t, err, Error.None) { return }
 }
 other := Input_Check{t = t, want = preview.digests, id = item.id}
 expect_input_check(&other, &f.owner, caller, key, {}, .Inspected, .None, 1)
 expect_input_pin_absent(t, posix.FD(f.fd), "0003")
 other.eligible = true
 audit: Sized
 bundle_audit(&audit, 512, context.allocator)
 expect_input_check(&other, &f.owner, caller, key, {}, .Invalid, .Full, 1, a = {sized_proc, &audit})
 check_bundle_audit(t, &audit)

 // Creation can precede Full. The permanent leaf remains, but the failed
 // registration must release its shared lock while the first head stays pinned.
 st: posix.stat_t
 if !testing.expect(t, posix.fstatat(posix.FD(f.fd), "0003", &st, {.SYMLINK_NOFOLLOW}) == .OK) { return }
 fence, fe := acquire_pin(f.fd, {f.root.device, f.root.inode}, 3, true)
 if testing.expect_value(t, fe, Error.None) { testing.expect(t, test_close(fence) == 0) }
}

@(private="file")
input_check_retained_owner :: proc(probe: ^Input_Check, f: ^Input_Fixture, caller: Caller, snap: Snapshot, inputs: host.Inputs) -> bool {
 t := probe.t
 stmt, prep := sql_prepare(f.owner.db, "SELECT 1")
 if !testing.expect_value(t, prep, Error.None) { return false }
 defer if stmt != nil { testing.expect_value(t, sql_finish(stmt), Error.None) }
 probe.eligible = false
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Inspected, .None, 1)
 db := f.owner.db
 fences := [3]i32{f.owner.candidate_fd, f.owner.writer_fd, f.owner.config_lock_fd}
 state, err := close_checked(&f.owner)
 if !testing.expect(t, state == .Retained && err == .Busy && f.owner.db == db) { return false }
 testing.expect_value(t, [3]i32{f.owner.candidate_fd, f.owner.writer_fd, f.owner.config_lock_fd}, fences)
 blocked, blocked_err := open(f.root, .Existing, context.allocator)
 testing.expect_value(t, blocked_err, Error.Busy)
 if blocked_err == .None { testing.expect_value(t, close(&blocked), Error.None) }
 finalized := sql_finish(stmt)
 stmt = nil
 if !testing.expect_value(t, finalized, Error.None) { return false }
 return reopen_input_fixture(t, f)
}

@(private="file")
input_check_pin_lifecycle :: proc(probe: ^Input_Check, f: ^Input_Fixture, caller: Caller, snap: Snapshot, inputs: host.Inputs) {
 t := probe.t
 dir := posix.FD(f.fd)
 if !expect_input_pin_absent(t, dir) { return }
 // Exact-pair re-selection must reject either changed digest before pinning.
 different_revision, different_instance := probe.want.revision, probe.want.instance
 different_revision[0] ~= 1
 different_instance[0] ~= 1
 for pair in ([2]Digest_Pair{{different_revision, probe.want.instance}, {probe.want.revision, different_instance}}) {
  selected, err := select_plan_inputs(&f.owner, caller, snap, pair.revision, pair.instance, inputs, context.allocator)
  testing.expect_value(t, err, Error.Conflict)
  if err == .None { testing.expect_value(t, finish(&selected), Error.None) }
  if !expect_input_pin_absent(t, dir) { return }
 }
 probe.eligible = true
 if !expect_input_check(probe, &f.owner, caller, snap, inputs, .Finished, .None, 1) { return }
 before: posix.stat_t
 if !testing.expect(t, posix.fstatat(dir, "0001", &before, {.SYMLINK_NOFOLLOW}) == .OK) { return }
 testing.expect(t, posix.S_ISREG(before.st_mode) && before.st_uid == posix.geteuid() &&
                   transmute(u16)before.st_mode & 0o7777 == 0o600 && before.st_nlink == 1)
 {
  // Exclusive reacquisition observes that the successful check finished its pin.
  fence, err := acquire_pin(f.fd, {f.root.device, f.root.inode}, 1, true)
  if !testing.expect_value(t, err, Error.None) { return }
  defer testing.expect(t, test_close(fence) == 0)
  probe.eligible = false
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Inspected, .None, 1)
  probe.eligible = true
  expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .In_Use, 1)
 }
 // With the leaf already present, use the public slot token to distinguish a
 // declined inspection from a pin-and-finish cycle. The slot is free between calls.
 first, err := select_head_plan_inputs(&f.owner, caller, snap, inputs, context.allocator)
 if !testing.expect_value(t, err, Error.None) { return }
 slot, serial := first.slot, first.serial
 if !testing.expect_value(t, finish(&first), Error.None) { return }
 probe.eligible = false
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Inspected, .None, 1)
 probe.eligible = true
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Finished, .None, 1)
 next, next_err := select_head_plan_inputs(&f.owner, caller, snap, inputs, context.allocator)
 if !testing.expect_value(t, next_err, Error.None) { return }
 testing.expect(t, next.slot == slot && next.serial == serial + 2)
 if !testing.expect_value(t, finish(&next), Error.None) { return }

 input_check_full(probe, f, caller, snap, inputs)
 inactive, ie := set_activation(&f.owner, {principal = "local", deactivate = true}, {id = "demo"}, context.allocator)
 if !testing.expect(t, ie == .None && !inactive.active && inactive.changed) { return }
 expect_input_check(probe, &f.owner, caller, snap, inputs, .Invalid, .Inactive, 0)
 active, ae := set_activation(&f.owner, {principal = "local", activate = true}, {id = "demo", active = true}, context.allocator)
 testing.expect(t, ae == .None && active.active && active.changed)
 after: posix.stat_t
 if !testing.expect(t, posix.fstatat(dir, "0001", &after, {.SYMLINK_NOFOLLOW}) == .OK) { return }
 testing.expect(t, before.st_ino == after.st_ino && before.st_dev == after.st_dev)
}

@(private="file")
input_close_fault :: proc(fd: i32, ctx: rawptr) -> bool {
 calls := (^int)(ctx)
 calls^ += 1
 released := posix.close(posix.FD(fd)) == .OK
 return released && calls^ != 2
}

@(test)
inputs_register_reopen_and_read :: proc(t: ^testing.T) {
 f: Input_Fixture
 if !open_input_fixture(t, &f) { return }
 defer testing.expect(t, test_close(f.fd) == 0)
 defer if f.owner.db != nil {
  state, err := close_checked(&f.owner)
  testing.expect(t, state == .Closed && err == .None)
 }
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
 if !testing.expect(t, ok) { return }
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

 probe := Input_Check{t = t, want = want, id = snap.id}
 input_check_admission(&probe, &f, caller, snap, inputs, {other[:], permissions[:]}, surplus)
 if !input_check_retained_owner(&probe, &f, caller, snap, inputs) { return }
 if !input_check_tag_two(&probe, &f) { return }
 input_check_bad_leaves(&probe, &f, caller, snap, inputs)
 input_check_pin_lifecycle(&probe, &f, caller, snap, inputs)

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

 // The existing release seam closes each real descriptor but reports one
 // failure. Cleanup consumes the owner once and a fresh writer can open.
 calls := 0
 state, failed := close_with(&f.owner, input_close_fault, &calls)
 testing.expect(t, state == .Cleanup_Failed && failed == .Write_Failed && f.owner.db == nil && calls == 3)
 state, failed = close_checked(&f.owner)
 testing.expect(t, failed == .Invalid_Input && calls == 3)
 f.owner, failed = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, failed, Error.None)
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
