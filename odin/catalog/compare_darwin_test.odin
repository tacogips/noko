#+test
package catalog

import "core:testing"
import fp "../flowplan"
import host "../planhost"

@(test)
compare_database_roundtrip :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 for schema in catalog_schema { testing.expect(t, sql_execute(db, schema) == .None) }
 authority: [16]u8; authority[0] = 1
 stmt, e := sql_prepare(db, "INSERT INTO meta VALUES(1,?1,1,1)")
 testing.expect(t, e == .None && sql_bind_blob(stmt, 1, authority[:]) == .None && sqlite3_step(stmt) == 101)
 _ = sql_finish(stmt)
 owner := Owner{db = db, root = {authority = authority}}
 sources := [2]string{`{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"é"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"ê"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}
 for source, i in sources {
  plan, _, pe := compile_candidate("demo", transmute([]u8)source, host.local_caps(false), context.allocator)
  testing.expect(t, pe == .None)
  summary, ok := fp.summary(&plan); testing.expect(t, ok); fp.release(&plan)
  head := Head{key = {authority = authority, id = "demo", sequence = i64(i+1)}, ordinal = 1, live = true, user_owned = true}
  kind := Intent.Import; if i == 1 { kind = .Update }
  testing.expect(t, append_snapshot(&owner, head, kind, 0, i64(i+1), summary.revision, summary.instance, transmute([]u8)source) == .None)
 }
 left := Snapshot{authority = authority, id = "demo", sequence = 1}
 right := Snapshot{authority = authority, id = "demo", sequence = 2}
 caller := Caller{principal = "test", read = true, source = true}
 c, ce := compare_snapshots(&owner, caller, left, right, context.allocator)
 testing.expect(t, ce == .None && c.prefix+c.suffix+len(c.inserted) == len(sources[1]))
 testing.expect(t, string(c.left_bytes[:c.prefix]) == sources[1][:c.prefix] && string(c.inserted) == sources[1][c.prefix:len(sources[1])-c.suffix] && string(c.left_bytes[len(c.left_bytes)-c.suffix:]) == sources[1][len(sources[1])-c.suffix:])
 release_comparison(&c)
 same, se := compare_snapshots(&owner, caller, left, left, context.allocator)
 testing.expect(t, se == .None && same.prefix == len(sources[0]) && same.suffix == 0)
 release_comparison(&same)
 caller.source = false
 _, denied := compare_snapshots(&owner, caller, left, right, context.allocator)
 testing.expect(t, denied == .Unauthorized)
}
