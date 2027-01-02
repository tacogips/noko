#+test
package catalog

import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private="file")
Batch_Fixture :: struct { path: [256]u8, root: Verified_Root, owner: Owner }

@(private="file")
IMPORTER :: Caller{principal = "local", author = true}
@(private="file")
OPERATOR :: Caller{principal = "local", read = true, source = true, author = true, delete = true}

@(private="file")
definition :: proc(id, text: string) -> []u8 {
 joined := strings.concatenate({`{"format":"noko-local-v1","id":"`, id, `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, text, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}, context.temp_allocator)
 return transmute([]u8)joined
}

@(private="file")
entry :: proc(id, text: string) -> Import_Entry {
 return {id = id, bytes = definition(id, text)}
}

@(private="file")
digest_of :: proc(bytes: []u8) -> (out: Digest) {
 hash: sha2.Context_256
 sha2.init_256(&hash)
 sha2.update(&hash, bytes)
 sha2.final(&hash, out[:])
 return
}

@(private="file")
batch_open :: proc(t: ^testing.T, f: ^Batch_Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 suffix := "catalog-batch.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(f.path) { testing.expect(t, false); return false }
 copy(f.path[:], transmute([]u8)dir)
 f.path[len(dir)] = '/'
 copy(f.path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&f.path[0]) == nil { testing.expect(t, false); return false }
 fd := i32(posix.open(cstring(&f.path[0]), {}))
 if fd < 0 { testing.expect(t, false); return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != {} { testing.expect(t, false); return false }
 f.root = Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 err: Error
 f.owner, err = open(f.root, .Init, context.allocator)
 testing.expect_value(t, err, Error.None)
 return err == .None
}

@(private="file")
batch_close :: proc(f: ^Batch_Fixture) {
 if f.owner.db != nil { _ = close(&f.owner) }
 _ = posix.close(posix.FD(f.root.store_fd))
}

// Every stored row a publication can touch, as one comparable text.
@(private="file")
store_state :: proc(t: ^testing.T, f: ^Batch_Fixture) -> [4]i64 {
 state: [4]i64
 queries := [4]cstring{
  "SELECT high_water FROM meta WHERE singleton=1",
  "SELECT count(*) FROM history",
  "SELECT count(*) FROM receipts",
  "SELECT coalesce(sum(seq*1000 + ordinal*100 + live*10 + ownership*4 + claim),0) FROM heads",
 }
 for query, i in queries {
  value, err := read_integer(f.owner.db, query)
  testing.expect_value(t, err, Error.None)
  state[i] = value
 }
 return state
}

@(private="file")
import_ok :: proc(t: ^testing.T, f: ^Batch_Fixture, entries: []Import_Entry, overwrite: bool, records: []Import_Record) {
 refusal, err := import_batch(&f.owner, IMPORTER, entries, overwrite, records, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, !refusal.refused)
}

@(private="file")
expect_source :: proc(t: ^testing.T, f: ^Batch_Fixture, id: string, sequence: i64, bytes: []u8) {
 detail, err := registry_detail(&f.owner, OPERATOR, id, true, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect_value(t, detail.head.sequence, sequence)
 testing.expect_value(t, string(detail.bytes), string(bytes))
}

@(test)
import_batch_mixes_new_and_overwritten_atomically :: proc(t: ^testing.T) {
 f: Batch_Fixture
 if !batch_open(t, &f) { return }
 defer batch_close(&f)
 first := [1]Import_Entry{entry("demo", "one")}
 one: [1]Import_Record
 import_ok(t, &f, first[:], false, one[:])
 testing.expect_value(t, one[0].sequence, 1)

 // The overwrite comes first in input order; records keep that order.
 entries := [3]Import_Entry{entry("demo", "two"), entry("alpha", "a"), entry("beta", "b")}
 records: [3]Import_Record
 import_ok(t, &f, entries[:], true, records[:])
 testing.expect_value(t, records[0].sequence, 2)
 testing.expect_value(t, records[1].sequence, 1)
 testing.expect_value(t, records[2].sequence, 1)
 for e, i in entries { testing.expect(t, records[i].revision == digest_of(e.bytes)) }
 state := store_state(t, &f)
 // One Import receipt for the two new workflows and one Update receipt.
 testing.expect_value(t, state[0], 3)
 testing.expect_value(t, state[2], 3)

 testing.expect_value(t, close(&f.owner), Error.None)
 reopened: Error
 f.owner, reopened = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, reopened, Error.None)
 if reopened != .None { return }
 testing.expect_value(t, store_state(t, &f), state)
 expect_source(t, &f, "demo", 2, entries[0].bytes)
 expect_source(t, &f, "alpha", 1, entries[1].bytes)
 expect_source(t, &f, "beta", 1, entries[2].bytes)

 // Sequences are 1 and 2 in input order for one new and one overwrite.
 mixed := [2]Import_Entry{entry("gamma", "g"), entry("alpha", "a2")}
 pair: [2]Import_Record
 import_ok(t, &f, mixed[:], true, pair[:])
 testing.expect(t, pair[0].sequence == 1 && pair[1].sequence == 2)
}

@(test)
import_batch_refusals_write_nothing :: proc(t: ^testing.T) {
 f: Batch_Fixture
 if !batch_open(t, &f) { return }
 defer batch_close(&f)
 seed := [4]Import_Entry{entry("demo", "one"), entry("claimed", "c"), entry("foreign", "f"), entry("gone", "g")}
 records: [4]Import_Record
 import_ok(t, &f, seed[:], false, records[:])
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET claim=1 WHERE id='claimed'"), Error.None)
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET ownership=0 WHERE id='foreign'"), Error.None)
 key := Snapshot{authority = f.owner.root.authority, id = "gone", sequence = 1}
 _, outcome, delete_error := registry_publish(&f.owner, OPERATOR, {operation = .Delete, id = "gone", expected = key}, context.temp_allocator)
 testing.expect_value(t, delete_error, Error.None)
 testing.expect_value(t, outcome, Registry_Outcome.Publish)
 before := store_state(t, &f)

 cases := []struct { last: Import_Entry, overwrite: bool, repeated, ownership, deleted, exists: bool }{
  {entry("demo", "two"), false, false, false, false, true},
  {entry("new", "again"), true, true, false, false, false},
  {entry("claimed", "x"), false, false, true, false, false},
  {entry("claimed", "x"), true, false, true, false, false},
  {entry("foreign", "x"), true, false, true, false, false},
  {entry("gone", "x"), true, false, false, true, false},
 }
 for c in cases {
  entries := [2]Import_Entry{entry("new", "n"), c.last}
  pair := [2]Import_Record{{sequence = -7}, {sequence = -7}}
  refusal, err := import_batch(&f.owner, IMPORTER, entries[:], c.overwrite, pair[:], context.temp_allocator)
  testing.expect_value(t, err, Error.None)
  testing.expect(t, refusal.refused && refusal.at == 1)
  testing.expect_value(t, refusal.outcome == .Exists, c.exists)
  testing.expect_value(t, refusal.outcome == .Repeated, c.repeated)
  testing.expect_value(t, refusal.outcome == .Ownership, c.ownership)
  testing.expect_value(t, refusal.outcome == .Deleted, c.deleted)
  testing.expect(t, pair[0].sequence == -7 && pair[1].sequence == -7)
  testing.expect_value(t, store_state(t, &f), before)
 }

 // An invalid candidate in the last position, after the first compiled.
 broken := [3]Import_Entry{entry("new", "n"), entry("demo", "two"), {id = "bad", bytes = transmute([]u8)string("{}")}}
 three: [3]Import_Record
 _, err := import_batch(&f.owner, IMPORTER, broken[:], true, three[:], context.temp_allocator)
 testing.expect(t, err != .None && err != .Unknown)
 testing.expect_value(t, store_state(t, &f), before)

 denied := OPERATOR
 denied.author = false
 single := [1]Import_Entry{entry("new", "n")}
 one: [1]Import_Record
 _, err = import_batch(&f.owner, denied, single[:], false, one[:], context.temp_allocator)
 testing.expect_value(t, err, Error.Unauthorized)
 _, err = import_batch(&f.owner, IMPORTER, single[:0], false, one[:0], context.temp_allocator)
 testing.expect_value(t, err, Error.Invalid_Input)
 nine: [9]Import_Entry
 nine_records: [9]Import_Record
 for &e in nine { e = entry("new", "n") }
 _, err = import_batch(&f.owner, IMPORTER, nine[:], false, nine_records[:], context.temp_allocator)
 testing.expect_value(t, err, Error.Invalid_Input)
 testing.expect_value(t, store_state(t, &f), before)
 testing.expect(t, !f.owner.quarantined)
}

@(test)
import_batch_allocation_failure_writes_nothing :: proc(t: ^testing.T) {
 f: Batch_Fixture
 if !batch_open(t, &f) { return }
 defer batch_close(&f)
 seed := [1]Import_Entry{entry("demo", "one")}
 one: [1]Import_Record
 import_ok(t, &f, seed[:], false, one[:])
 before := store_state(t, &f)
 entries := [3]Import_Entry{entry("alpha", "a"), entry("demo", "two"), entry("beta", "b")}
 records: [3]Import_Record
 failures := 0
 done := false
 for allowed in 0..<4096 {
  failing := Failing{context.allocator, allowed}
  refusal, err := import_batch(&f.owner, IMPORTER, entries[:], true, records[:], {failing_proc, &failing})
  testing.expect(t, !refusal.refused)
  if err == .None { done = true; break }
  failures += 1
  testing.expect(t, !f.owner.quarantined)
  testing.expect_value(t, store_state(t, &f), before)
 }
 testing.expect(t, done && failures > 0)
 expect_source(t, &f, "demo", 2, entries[1].bytes)
 expect_source(t, &f, "alpha", 1, entries[0].bytes)
}
