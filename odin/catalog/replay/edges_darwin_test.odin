#+test
package main

import "core:testing"
import catalog ".."

@(test)
selection_edges :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if !testing.expect(t, tmp != nil) { return }
 f: Fixture
 if !testing.expect(t, fixture_open(&f, string(tmp), context.allocator)) { return }
 defer fixture_close(&f)
 ok, _ := mutation(&f, {op = "create", id = 0, writer = 0, authority = 1, value = 1}, context.allocator)
 if !testing.expect(t, ok) { return }
 for slot in 0..<2 {
  accepted, _ := selection_dispatch(&f, {op = "pin", id = 0, writer = i64(slot), authority = 1, base = 1}, context.allocator)
  testing.expect(t, accepted)
 }
 denied, _ := selection_dispatch(&f, {op = "pin", id = 0, writer = 0, authority = 1, base = 1}, context.allocator)
 testing.expect(t, !denied)
 updated, _ := mutation(&f, {op = "update", id = 0, writer = 0, authority = 1, base = 1, value = 2, request = 1}, context.allocator)
 testing.expect(t, updated)
 for slot in 0..<2 {
  projection, valid := selection_projection(&f, slot, context.allocator)
  testing.expect(t, valid && projection.pin == 1 && projection.content == 1)
 }
 deleted, _ := mutation(&f, {op = "delete", id = 0, writer = 0, authority = 1, base = 2, request = 2}, context.allocator)
 testing.expect(t, !deleted)
 released, _ := selection_dispatch(&f, {op = "finish", writer = 0}, context.allocator)
 testing.expect(t, released && f.selected[1])
 released, _ = selection_dispatch(&f, {op = "finish", writer = 1}, context.allocator)
 testing.expect(t, released)
 deleted, _ = mutation(&f, {op = "delete", id = 0, writer = 0, authority = 1, base = 2, request = 2}, context.allocator)
 testing.expect(t, deleted)
}

@(test)
projection_refusals :: proc(t: ^testing.T) {
 head := catalog.Head{key = {id = "alpha", sequence = 2}, ordinal = 1, live = true, user_owned = true}
 facts := catalog.Facts{exists = true, exclusive_fence = true}
 testing.expect(t, bounded_decision(head, {op = "update", authority = 1, base = 1}, facts).error == .Conflict)
 facts.exclusive_fence = false
 testing.expect(t, bounded_decision(head, {op = "delete", authority = 1, base = 2}, facts).error == .Pinned)
 head.key.sequence = max(i64)
 facts.exclusive_fence = true
 testing.expect(t, catalog.decide(head, .Update, head.key, facts).error == .Full)
}

@(test)
stale_authority_lost_receipt :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if !testing.expect(t, tmp != nil) { return }
 f: Fixture
 if !testing.expect(t, fixture_open(&f, string(tmp), context.allocator)) { return }
 defer fixture_close(&f)
 accepted, reply := mutation(&f, {op = "create", id = 0, writer = 0, authority = 1, value = 1, lost = true}, context.allocator)
 if !testing.expect(t, accepted && !reply) { return }
 before, ok := observe(&f, false, false, context.allocator)
 if !testing.expect(t, ok) { return }
 accepted, reply = mutation(&f, {op = "create", id = 0, writer = 0, authority = 2, value = 1}, context.allocator)
 testing.expect(t, !accepted && !reply)
 after, valid := observe(&f, false, false, context.allocator)
 testing.expect(t, valid && before == after && after.commit == 1 && after.rows[0].seq == 1 && after.receipts[0][0].present)
}
