#+test
package catalog
import "core:testing"

@(test)
sqlite_schema_and_rollback :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer { testing.expect(t, sql_close(db) == .None) }
 _ = sqlite3_limit(db, 0, 2*1024*1024)
 for sql in catalog_schema {
  stmt, err := sql_prepare(db, sql)
  testing.expect(t, err == .None)
  if err != .None {return}
  testing.expect(t, sqlite3_step(stmt) == 101)
  testing.expect(t, sql_finish(stmt) == .None)
 }
 stmt, err := sql_prepare(db, "BEGIN")
 testing.expect(t, err == .None)
 testing.expect(t, sqlite3_step(stmt) == 101)
 testing.expect(t, sql_finish(stmt) == .None)
 testing.expect(t, sql_rollback(db) == .None)
 stmt, err = sql_prepare(db, "SELECT ?1")
 testing.expect(t, err == .None)
 value := [3]u8{1, 2, 3}
 testing.expect(t, sql_bind_blob(stmt, 1, value[:]) == .None)
 testing.expect(t, sqlite3_step(stmt) == 100)
 out: [3]u8
 n, read_err := sql_column_blob(stmt, 0, out[:])
 testing.expect(t, read_err == .None && n == 3 && out == value)
 testing.expect(t, sql_finish(stmt) == .None)
 testing.expect(t, sql_error(5) == .Busy && sql_error(10) == .Write_Failed)
}

@(test)
sqlite_authority_refuses_wrong_store :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 testing.expect(t, sql_execute(db, catalog_schema[0]) == .None)
 testing.expect(t, sql_execute(db, "INSERT INTO meta VALUES(1, X'01000000000000000000000000000000', 1, 0)") == .None)
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 authority: [16]u8
 authority[0] = 1
 testing.expect(t, sql_check_authority(db, authority) == .None)
 authority[0] = 2
 testing.expect(t, sql_check_authority(db, authority) == .Corrupt)
 testing.expect(t, sql_rollback(db) == .None)
}

// Exercise the committed authority through a real private file and a new
// SQLite connection. This does not stand in for descriptor validation.
@(test)
sqlite_authority_private_reopen :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 testing.expect(t, tmp != nil)
 if tmp == nil { return }
 path: [4096]u8
 dir := string(tmp)
 suffix := "catalog-reopen.XXXXXX"
 if len(dir) + len(suffix) + 2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 fd := mkstemp(&path[0])
 testing.expect(t, fd >= 0)
 if fd < 0 { return }
 _ = test_close(fd)
 db: rawptr
 testing.expect(t, sqlite3_open(cstring(&path[0]), &db) == 0)
 if db == nil { return }
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 testing.expect(t, sql_execute(db, catalog_schema[0]) == .None)
 testing.expect(t, sql_execute(db, "INSERT INTO meta VALUES(1, X'01000000000000000000000000000000', 1, 0)") == .None)
 testing.expect(t, sql_execute(db, "COMMIT") == .None)
 testing.expect(t, sql_close(db) == .None)
 db = nil
 testing.expect(t, sqlite3_open(cstring(&path[0]), &db) == 0)
 if db == nil { return }
 defer _ = sql_close(db)
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 authority: [16]u8
 authority[0] = 1
 testing.expect(t, sql_check_authority(db, authority) == .None)
 authority[0] = 2
 testing.expect(t, sql_check_authority(db, authority) == .Corrupt)
 testing.expect(t, sql_rollback(db) == .None)
}

@(test)
sqlite_bound_head_roundtrip :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 testing.expect(t, sql_execute(db, catalog_schema[1]) == .None)
 missing_owner := Owner{db = db}
 _, _, missing_err := query_head(&missing_owner, "workflow.test")
 testing.expect_value(t, missing_err, Error.Corrupt)
 for sql, i in catalog_schema { if i != 1 { testing.expect(t, sql_execute(db, sql) == .None) } }
 testing.expect(t, sql_execute(db, "INSERT INTO meta VALUES(1, X'2A000000000000000000000000000000', 1, 7)") == .None)
 stmt, err := sql_prepare(db, "INSERT INTO heads VALUES(?1, 7, 2, 1, 1, 0)")
 testing.expect(t, err == .None)
 if err != .None { return }
 id := "workflow.test"
 testing.expect(t, sql_bind_text(stmt, 1, id) == .None)
 testing.expect(t, sqlite3_step(stmt) == 101)
 testing.expect(t, sql_finish(stmt) == .None)
 owner := Owner{db = db}
 owner.root.authority[0] = 42
 head, exists, query_err := query_head(&owner, id)
 testing.expect(t, query_err == .None && exists && head.key.id == id && head.key.authority[0] == 42 && head.key.sequence == 7 && head.ordinal == 2 && head.live && head.user_owned && !head.claimed && !head.inactive)
 _, exists, query_err = query_head(&owner, "missing")
 testing.expect(t, query_err == .None && !exists)
}

@(test)
sqlite_limits_and_commit_cas :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 for sql in catalog_schema { testing.expect(t, sql_execute(db, sql) == .None) }
 testing.expect(t, sql_execute(db, "INSERT INTO meta VALUES(1, X'01000000000000000000000000000000', 1, 0)") == .None)
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 limits, err := load_limits(db, 1, 1)
 testing.expect(t, err == .None && limits.high_water == 0 && limits.id_count == 0)
 _, full := load_limits(db, 65537, 0)
 testing.expect(t, full == .Full)
 testing.expect(t, advance_commit(db, 0) == .None)
 testing.expect(t, advance_commit(db, 0) == .Conflict)
 testing.expect(t, sql_rollback(db) == .None)
 limits, err = load_limits(db, 0, 0)
 testing.expect(t, err == .None && limits.high_water == 0)
}

@(test)
sqlite_receipt_write_rollback :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 for sql in catalog_schema { testing.expect(t, sql_execute(db, sql) == .None) }
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 owner := Owner{db = db}
 owner.root.authority[0] = 1
 request: Request_ID
 request[0] = 1
 heads := [1]Head{{key = {authority = owner.root.authority, id = "example", sequence = 1}, ordinal = 1, live = true}}
 receipt, err := receipt_from_heads(request, .Import, 1, heads[:], context.allocator)
 testing.expect(t, err == .None)
 if err != .None { return }
 defer release_receipt(&receipt)
 items := [1]Change_Item{{id = "example"}}
 change := Change{intent = .Import, items = items[:], reason = "test"}
 caller := Caller{principal = "alice", author = true}
 fingerprint, fe := change_fingerprint(owner.root.authority, caller, request, change)
 testing.expect(t, fe == .None)
 testing.expect(t, store_receipt(&owner, caller, change, fingerprint, receipt) == .None)
 testing.expect(t, sql_scalar(db, "SELECT count(*) FROM receipt_items WHERE position=0 AND id='example' AND seq=1", 1) == .None)
 testing.expect(t, sql_scalar(db, "SELECT count(*) FROM receipts WHERE principal='alice' AND reason='test'", 1) == .None)
 testing.expect(t, sql_rollback(db) == .None)
 testing.expect(t, sql_scalar(db, "SELECT count(*) FROM receipts", 0) == .None)
}

@(test)
sqlite_commit_hook_cancellation_rolls_back :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 if db == nil { return }
 defer _ = sql_close(db)
 testing.expect(t, sql_execute(db, "CREATE TABLE hook_test (value INTEGER)") == .None)
 testing.expect(t, sql_execute(db, "BEGIN IMMEDIATE") == .None)
 testing.expect(t, sql_execute(db, "INSERT INTO hook_test VALUES (1)") == .None)
 cancelled: u32 = 1
 guard := Operation_Guard{cancelled = &cancelled}
 _ = sqlite3_commit_hook(db, sql_commit_hook, &guard)
 result := sql_execute(db, "COMMIT")
 _ = sqlite3_commit_hook(db, nil, nil)
 testing.expect(t, result != .None && guard.failure == .Cancelled)
 testing.expect(t, sql_scalar(db, "SELECT count(*) FROM hook_test", 0) == .None)
}
