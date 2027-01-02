#+test
package catalog

import "core:testing"
import fp "../flowplan"
import host "../planhost"

@(test)
snapshot_exact_bytes :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 for schema in catalog_schema { testing.expect(t, sql_execute(db, schema) == .None) }
 authority: [16]u8
 authority[0] = 1
 stmt, err := sql_prepare(db, "INSERT INTO meta VALUES(1,?1,1,1)")
 testing.expect(t, err == .None)
 testing.expect(t, sql_bind_blob(stmt, 1, authority[:]) == .None && sqlite3_step(stmt) == 101)
 _ = sql_finish(stmt)
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 defer _ = sql_execute(db, "ROLLBACK")
 source := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 plan, _, pe := compile_candidate("demo", transmute([]u8)source, host.local_caps(false), context.allocator)
 testing.expect(t, pe == .None)
 summary, ok := fp.summary(&plan)
 testing.expect(t, ok)
 fp.release(&plan)
 owner := Owner{db = db, root = {authority = authority}}
 head := Head{key = {authority = authority, id = "demo", sequence = 1}, ordinal = 1, live = true, user_owned = true}
 testing.expect(t, append_snapshot(&owner, head, .Import, 0, 1, summary.revision, summary.instance, transmute([]u8)source) == .None)
 got, ge := load_snapshot(&owner, {authority = authority, id = "demo", sequence = 1}, context.allocator)
 testing.expect(t, ge == .None && string(got.bytes) == source && got.revision == summary.revision && got.instance == summary.instance)
 release_snapshot(&got)
}
