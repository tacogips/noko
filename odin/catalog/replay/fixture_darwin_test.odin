#+test
package main

import "core:testing"
import catalog ".."



@(test)
fixture_documents_import :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if !testing.expect(t, tmp != nil) { return }
 parent := string(tmp)
 for id in 0..<2 {
  for value in 0..<3 {
   f: Fixture
   if !testing.expect(t, fixture_open(&f, parent, context.allocator)) { return }
   name, source, ok := fixture_document(i64(id), i64(value))
   testing.expect(t, ok)
   items := [1]catalog.Change_Item{{id = name, bytes = transmute([]u8)source}}
   change := catalog.Change{intent = .Import, items = items[:], reason = "fixture"}
   key: catalog.Request_ID
   key[0] = 1
   receipt, err := catalog.apply(&f.owner, catalog.Caller{principal = "fixture", author = true}, key, change, context.allocator)
   testing.expect(t, err == .None)
   if err == .None { catalog.release_receipt(&receipt) }
   fixture_close(&f)
  }
 }
}
