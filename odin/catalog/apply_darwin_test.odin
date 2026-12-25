#+test
package catalog

import "core:testing"
import "core:fmt"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"

@(test)
apply_import_and_replay :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-apply.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return }
 fd := i32(posix.open(cstring(&path[0]), {}))
 if fd < 0 { testing.expect(t, false); return }
 defer _ = test_close(fd)
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != {} { testing.expect(t, false); return }
 root := Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 owner, err := open(root, .Init, context.allocator)
 if err != .None { fmt.println("open error:", err) }
 testing.expect(t, err == .None)
 if err != .None { return }
 defer _ = close(&owner)
 source := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)source}}
 change := Change{intent = .Import, items = items[:], reason = "import"}
 caller := Caller{principal = "alice", author = true}
 key: Request_ID; key[0] = 1
 receipt, e := apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 testing.expect(t, receipt.commit == 1 && len(receipt.items) == 1 && receipt.items[0].key.sequence == 1)
 release_receipt(&receipt)
 replay, re := apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, re == .None && replay.commit == 1 && len(replay.items) == 1)
 if re == .None { release_receipt(&replay) }
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM receipts", 1) == .None)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM history", 1) == .None)
}

@(test)
apply_revision_conflicts_and_rollback :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-transactions.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return }
 fd := i32(posix.open(cstring(&path[0]), {}))
 if fd < 0 { testing.expect(t, false); return }
 defer _ = test_close(fd)
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != {} { testing.expect(t, false); return }
 owner, err := open(Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}, .Init, context.allocator)
 testing.expect(t, err == .None)
 if err != .None { return }
 defer _ = close(&owner)
 a := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 b := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"b"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 caller := Caller{principal = "alice", author = true, delete = true}
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)a}}
 change := Change{intent = .Import, items = items[:], reason = "test"}
 key: Request_ID; key[0] = 1
 receipt, e := apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)
 first := Snapshot{authority = owner.root.authority, id = "demo", sequence = 1}
 plan, _, ce := compile_candidate("demo", transmute([]u8)a, host.local_caps(false), context.allocator)
 testing.expect(t, ce == .None)
 if ce != .None { return }
 summary, ok := fp.summary(&plan)
 fp.release(&plan)
 testing.expect(t, ok)
 selected, se := select_plan(&owner, Caller{read = true}, first, summary.revision, summary.instance, context.allocator)
 testing.expect(t, se == .None)
 if se != .None { return }
 testing.expect(t, close(&owner) == .None)
 owner, err = open(Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}, .Existing, context.allocator)
 testing.expect(t, err == .None)
 if err != .None { _ = finish(&selected); return }
 items[0].bytes = transmute([]u8)b
 _, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Request_Conflict)
 change.intent = .Update
 items[0].expected = first
 key[0] = 2
 receipt, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)
 key[0] = 3
 _, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Conflict)
 items[0].expected.sequence = 2
 change.intent = .Delete
 items[0].bytes = nil
 _, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .In_Use)
 testing.expect(t, finish(&selected) == .None)
 change.intent = .Update
 items[0].bytes = transmute([]u8)a
 receipt, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 testing.expect(t, receipt.items[0].key.sequence == 3)
 release_receipt(&receipt)
 change.intent = .Restore
 items[0].expected.sequence = 3
 items[0].target = first
 items[0].bytes = nil
 key[0] = 4
 receipt, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)
 change.intent = .Delete
 items[0].expected.sequence = 4
 key[0] = 5
 _, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .Invalid_Input)
 items[0].target = {}
 receipt, e = apply(&owner, caller, key, change, context.allocator)
 testing.expect(t, e == .None)
 if e == .None { release_receipt(&receipt) }
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM history", 5) == .None)
}
