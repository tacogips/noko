#+test
package catalog

import "core:sys/posix"
import "core:testing"

@(private = "file")
COPY_TEST_CALLER :: Caller{principal = "local", read = true, source = true, author = true,
                           delete = true, activate = true, deactivate = true}

@(private = "file")
COPY_TEST_SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
copy_test_change :: proc(t: ^testing.T, o: ^Owner, commit: u8, intent: Intent, expected, target: Snapshot) -> Snapshot {
 item := [1]Change_Item{{id = "demo", expected = expected, target = target}}
 if intent == .Import || intent == .Update { item[0].bytes = transmute([]u8)string(COPY_TEST_SOURCE) }
 result, e := apply(o, COPY_TEST_CALLER, {0 = commit}, {intent = intent, items = item[:], reason = "fixture"}, context.allocator)
 testing.expect_value(t, e, Error.None)
 if e != .None { return {} }
 defer release_receipt(&result)
 return {authority = result.items[0].key.authority, sequence = result.items[0].key.sequence, id = "demo"}
}

@(private = "file")
copy_test_observe :: proc(t: ^testing.T, o: ^Owner, id := "demo", caller := COPY_TEST_CALLER, role := Copy_Role.User,
                         state := Copy_State.Live, err := Error.None) -> Copy_Observation {
 result, e := observe_copy(o, role, caller, id)
 testing.expect_value(t, e, err)
 testing.expect_value(t, result.state, state)
 if err != .None { testing.expect_value(t, result, Copy_Observation{}) }
 return result
}

@(private = "file")
copy_test_close :: proc(t: ^testing.T, owner: ^Owner) {
 state, e := close_checked(owner)
 testing.expect_value(t, state, Close_State.Closed)
 testing.expect_value(t, e, Error.None)
}

@(test)
copy_visibility_binds_rights_role_and_reservation :: proc(t: ^testing.T) {
 config := binding_test_dir()
 if !testing.expect(t, config >= 0) { return }
 defer testing.expect(t, test_close(config) == 0)
 store := binding_test_dir()
 if !testing.expect(t, store >= 0) { return }
 defer testing.expect(t, test_close(store) == 0)
 root := binding_test_root(store, config)
 owner, err := open(root, .Init, context.allocator)
 if !testing.expect_value(t, err, Error.None) { return }
 copy_test_change(t, &owner, 1, .Import, {}, {})
 copy_test_close(t, &owner)
 owner, err = open_copy(root)
 if !testing.expect_value(t, err, Error.None) { return }
 defer copy_test_close(t, &owner)
 copy_test_observe(t, &owner, state = .Invalid, err = .Unsupported)
 copy_test_observe(t, &owner, role = .Project)
 copy_test_observe(t, &owner, role = .Project, id = "missing", state = .Absent)
 for caller in ([2]Caller{{principal = "local", read = true}, {principal = "local", source = true}}) {
  copy_test_observe(t, &owner, role = .Project, caller = caller, state = .Invalid, err = .Unauthorized)
 }
 record, re := read_authority(config, "catalog.authority")
 if !testing.expect_value(t, re, Error.None) { return }
 if !testing.expect(t, renameatx_np(config, "catalog.authority", config, "saved", RENAME_EXCL) == 0) { return }
 copy_test_observe(t, &owner, role = .Project, state = .Invalid, err = .Corrupt)
 raw: [AUTHORITY_MAX]u8
 n, ok := encode_authority(record, raw[:])
 if !testing.expect(t, ok) { return }
 fd := posix.openat(posix.FD(config), "catalog.authority", {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
 if !testing.expect(t, i32(fd) >= 0) { return }
 testing.expect_value(t, int(posix.write(fd, raw_data(raw[:n]), uint(n))), n)
 testing.expect(t, posix.close(fd) == .OK)
 copy_test_observe(t, &owner, role = .Project, state = .Invalid, err = .Corrupt)
 testing.expect(t, unlinkat(config, "catalog.authority", 0) == 0)
 testing.expect(t, renameatx_np(config, "saved", config, "catalog.authority", RENAME_EXCL) == 0)
 copy_test_observe(t, &owner, role = .Project)
}

@(test)
copy_visibility_verifies_import_current_and_restore_receipts :: proc(t: ^testing.T) {
 config := binding_test_dir()
 if !testing.expect(t, config >= 0) { return }
 defer testing.expect(t, test_close(config) == 0)
 store := binding_test_dir()
 if !testing.expect(t, store >= 0) { return }
 defer testing.expect(t, test_close(store) == 0)
 owner, err := init_user(binding_test_root(store, config))
 if !testing.expect_value(t, err, Error.None) { return }
 defer copy_test_close(t, &owner)
 first := copy_test_change(t, &owner, 1, .Import, {}, {})
 before := copy_test_observe(t, &owner)
 wrong := COPY_TEST_CALLER
 wrong.principal = "another"
 copy_test_observe(t, &owner, caller = wrong, state = .Invalid, err = .Unauthorized)
 copy_test_observe(t, &owner, role = .Project, state = .Invalid, err = .Unsupported)

 second := copy_test_change(t, &owner, 2, .Update, first, {})
 restored := copy_test_change(t, &owner, 3, .Restore, second, second)
 after := copy_test_observe(t, &owner)
 testing.expect(t, after.key == restored && before.revision == after.revision && before.instance == after.instance &&
                before.key.sequence != after.key.sequence && before.commit != after.commit)
 for damage in ([3]cstring{
  "UPDATE receipts SET principal='another' WHERE commit_id=1",
  "UPDATE receipts SET principal='another' WHERE commit_id=2",
  "UPDATE receipts SET principal='another' WHERE commit_id=3",
 }) {
  testing.expect_value(t, sql_execute(owner.db, damage), Error.None)
  copy_test_observe(t, &owner, state = .Invalid, err = .Unauthorized)
  testing.expect_value(t, sql_execute(owner.db, "UPDATE receipts SET principal='local'"), Error.None)
 }
 testing.expect_value(t, sql_execute(owner.db, "UPDATE receipts SET principal='local' || char(0) WHERE commit_id=2"), Error.None)
 testing.expect_value(t, check_copy_history(&owner, COPY_TEST_CALLER, second, 2), Error.Unauthorized)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE receipts SET principal='local'"), Error.None)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET claim=1"), Error.None)
 copy_test_observe(t, &owner, state = .Invalid, err = .Unauthorized)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET claim=0,ownership=0"), Error.None)
 copy_test_observe(t, &owner, state = .Invalid, err = .Unauthorized)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET ownership=1,seq=2"), Error.None)
 copy_test_observe(t, &owner, state = .Invalid, err = .Corrupt)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET seq=3"), Error.None)
 _, activation := set_activation(&owner, COPY_TEST_CALLER, {id = "demo", active = false}, context.allocator)
 testing.expect_value(t, activation, Error.None)
 inactive := copy_test_observe(t, &owner)
 testing.expect(t, !inactive.active)
 deleted := copy_test_change(t, &owner, 4, .Delete, inactive.key, {})
 if !testing.expect(t, deleted != (Snapshot{})) { return }
 copy_test_observe(t, &owner, state = .Absent)
 testing.expect_value(t, sql_execute(owner.db, "DELETE FROM receipt_items WHERE id='demo' AND seq=1"), Error.None)
 copy_test_observe(t, &owner, state = .Invalid, err = .Corrupt)
}
