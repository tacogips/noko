#+test
package catalog
import "core:testing"

@(test)
page_keysets_and_authorization :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 for sql in catalog_schema { testing.expect(t, sql_execute(db, sql) == .None) }
 testing.expect(t, sql_execute(db, "INSERT INTO meta VALUES(1,zeroblob(16),1,3)") == .None)
 testing.expect(t, sql_execute(db, "INSERT INTO heads VALUES('A',2,1,1,1,0),('b',1,2,1,1,0)") == .None)
 testing.expect(t, sql_execute(db, "INSERT INTO history VALUES('A',1,NULL,1,NULL,1,X'01',zeroblob(64),0),('A',2,1,2,NULL,2,X'01',zeroblob(64),0),('b',1,NULL,1,NULL,3,X'01',zeroblob(64),0)") == .None)
 owner := Owner{db = db}
 denied, de := read(&owner, Caller{principal="p"}, Query{limit=1}, context.allocator)
 testing.expect(t, de == .Unauthorized)
 release_reply(&denied)
 caller := Caller{principal="p", read=true}
 first, e := read(&owner, caller, Query{limit=1}, context.allocator)
 testing.expect(t, e == .None && first.count == 1 && first.entries[0].id[0] == 'A' && first.next.id_len == 1)
 cursor := first.next
 release_reply(&first)
 second, e2 := read(&owner, caller, Query{limit=1, cursor=cursor}, context.allocator)
 testing.expect(t, e2 == .None && second.count == 1 && second.entries[0].id[0] == 'b')
 release_reply(&second)
 cursor.commit = 2
 stale, se := read(&owner, caller, Query{limit=1, cursor=cursor}, context.allocator)
 testing.expect(t, se == .Stale_Cursor)
 release_reply(&stale)
 v, ve := read(&owner, caller, Query{kind=.Versions, id="A", limit=1}, context.allocator)
 testing.expect(t, ve == .None && v.count == 1 && v.entries[0].sequence == 2)
 vc := v.next
 release_reply(&v)
 v2, ve2 := read(&owner, caller, Query{kind=.Versions, id="A", limit=1, cursor=vc}, context.allocator)
 testing.expect(t, ve2 == .None && v2.count == 1 && v2.entries[0].sequence == 1)
 release_reply(&v2)
}

@(test)
public_lookup_authorization_and_missing :: proc(t: ^testing.T) {
 db: rawptr
 testing.expect(t, sqlite3_open(":memory:", &db) == 0)
 defer _ = sql_close(db)
 for sql in catalog_schema { testing.expect(t, sql_execute(db, sql) == .None) }
 testing.expect(t, sql_execute(db, "INSERT INTO meta VALUES(1,zeroblob(16),1,0)") == .None)
 owner := Owner{db = db}
 key: Request_ID
 key[0] = 1
 denied, de := read(&owner, Caller{principal="p"}, Query{kind=.Lookup, request=key}, context.allocator)
 testing.expect(t, de == .Unauthorized && denied.receipt.items == nil)
 release_reply(&denied)
 missing, me := read(&owner, Caller{principal="p", read=true}, Query{kind=.Lookup, request=key}, context.allocator)
 testing.expect(t, me == .Missing && missing.receipt.items == nil)
 release_reply(&missing)
 testing.expect(t, sql_execute(db, "BEGIN") == .None)
 testing.expect(t, sql_rollback(db) == .None)
}
