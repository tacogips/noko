#+test
package catalog

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private="file")
READER :: Caller{principal = "local", read = true, source = true, author = true, deactivate = true}

@(private="file")
detail_outcome :: proc(o: ^Owner) -> (Error, bool) {
 d, e := detail_inputs(o, READER, "alpha", {}, true, {}, context.allocator)
 defer release_detail(&d)
 return e, d.active
}

// The check belongs to the read transaction. The owner opened a healthy store.
@(test)
detail_refuses_damaged_layout_inside_its_transaction :: proc(t: ^testing.T) {
 path: [4096]u8
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 suffix := "catalog-detail.XXXXXX"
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
 testing.expect_value(t, err, Error.None)
 if err != .None { return }
 defer _ = close(&owner)

 text := `{"format":"noko-local-v1","id":"alpha","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 items := [1]Change_Item{{id = "alpha", bytes = transmute([]u8)text}}
 receipt, ae := apply(&owner, READER, {0 = 1}, {intent = .Import, items = items[:], reason = "seed"}, context.allocator)
 testing.expect_value(t, ae, Error.None)
 release_receipt(&receipt)
 _, te := set_activation(&owner, READER, {id = "alpha"}, context.allocator)
 testing.expect_value(t, te, Error.None)

 healthy :: proc(t: ^testing.T, o: ^Owner) {
  e, active := detail_outcome(o)
  testing.expect(t, e == .None && !active)
 }
 damaged :: proc(t: ^testing.T, o: ^Owner) {
  e, _ := detail_outcome(o)
  testing.expect_value(t, e, Error.Corrupt)
 }
 run :: proc(t: ^testing.T, o: ^Owner, statement: string) {
  testing.expect_value(t, sql_execute(o.db, strings.clone_to_cstring(statement, context.temp_allocator)), Error.None)
 }
 healthy(t, &owner)

 hex: strings.Builder
 strings.builder_init(&hex, context.temp_allocator)
 for b in owner.root.authority { fmt.sbprintf(&hex, "%02x", b) }
 marker := fmt.tprintf("INSERT INTO activation_format(singleton,format,authority) VALUES(1,1,x'%s')", strings.to_string(hex))

 ddl: [1024]u8
 stmt, se := sql_prepare(owner.db, "SELECT sql FROM sqlite_master WHERE name='activation_format'")
 testing.expect_value(t, se, Error.None)
 if se != .None { return }
 testing.expect(t, sqlite3_step(stmt) == SQLITE_ROW)
 n, ce := sql_column_text(stmt, 0, ddl[:])
 testing.expect_value(t, ce, Error.None)
 _ = sql_finish(stmt)

 run(t, &owner, "DROP TABLE activation_format")
 damaged(t, &owner)
 run(t, &owner, string(ddl[:n]))
 run(t, &owner, marker)
 healthy(t, &owner)

 run(t, &owner, "DELETE FROM activation_format")
 damaged(t, &owner)
 run(t, &owner, marker)
 healthy(t, &owner)

 run(t, &owner, "UPDATE activation_format SET authority=x'ffffffffffffffffffffffffffffffff'")
 damaged(t, &owner)
 run(t, &owner, "DELETE FROM activation_format")
 run(t, &owner, marker)
 healthy(t, &owner)
}
