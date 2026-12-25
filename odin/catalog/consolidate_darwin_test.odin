#+test
package catalog

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private="file")
Consolidate_Fixture :: struct {
 path: [4096]u8,
 root: Verified_Root,
 owner: Owner,
}

@(private="file")
writer := Caller{principal = "alice", read = true, author = true, delete = true, consolidate = true}

@(private="file")
plan_source :: proc(id, text: string) -> []u8 {
 joined := strings.concatenate({`{"format":"noko-local-v1","id":"`, id, `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, text, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}, context.temp_allocator)
 return transmute([]u8)joined
}

@(private="file")
request_key :: proc(n: u8) -> Request_ID {
 key: Request_ID
 key[0] = n
 return key
}

// Creates a private catalog with alpha, bravo and an unrelated charlie.
@(private="file")
fixture_open :: proc(t: ^testing.T, f: ^Consolidate_Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 suffix := "catalog-consolidate.XXXXXX"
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
 if err != .None { return false }
 names := [3]string{"alpha", "bravo", "charlie"}
 for name, i in names {
  items := [1]Change_Item{{id = name, bytes = plan_source(name, name)}}
  receipt, e := apply(&f.owner, writer, request_key(u8(i+1)), {intent = .Import, items = items[:], reason = "seed"}, context.allocator)
  testing.expect_value(t, e, Error.None)
  if e != .None { return false }
  release_receipt(&receipt)
 }
 return true
}

@(private="file")
fixture_close :: proc(f: ^Consolidate_Fixture) {
 _ = close(&f.owner)
 _ = test_close(f.root.store_fd)
}

@(private="file")
snap :: proc(f: ^Consolidate_Fixture, id: string, sequence: i64) -> Snapshot {
 return {authority = f.owner.root.authority, id = id, sequence = sequence}
}

@(private="file")
pair_sources :: proc(f: ^Consolidate_Fixture) -> [2]Consolidate_Source {
 return {{id = "alpha", expected = snap(f, "alpha", 1)}, {id = "bravo", expected = snap(f, "bravo", 1)}}
}

// Nothing of a refused or failed consolidation may remain.
@(private="file")
expect_untouched :: proc(t: ^testing.T, f: ^Consolidate_Fixture, loc := #caller_location) {
 testing.expect(t, sql_scalar(f.owner.db, "SELECT version FROM meta", 1) == .None, loc = loc)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT high_water FROM meta", 3) == .None, loc = loc)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM history", 3) == .None, loc = loc)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM receipts", 3) == .None, loc = loc)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT sum(seq) FROM heads", 3) == .None, loc = loc)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM sqlite_master WHERE name='activation'", 0) == .None, loc = loc)
}

@(test)
consolidate_commits_once_and_reads_back_after_reopen :: proc(t: ^testing.T) {
 f: Consolidate_Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 pinned, pe := select_head_plan(&f.owner, writer, snap(&f, "alpha", 1), context.allocator)
 testing.expect_value(t, pe, Error.None)
 sources := pair_sources(&f)
 request := Consolidation{sources = sources[:], bytes = plan_source("merged", "merged"), activate = true}
 receipt, err := consolidate(&f.owner, writer, request_key(9), request, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { return }
 testing.expect(t, receipt.action == .Consolidate && receipt.commit == 4 && len(receipt.items) == 3)
 testing.expect(t, receipt.items[0].key.id == "merged" && receipt.items[0].key.sequence == 1 && receipt.items[0].ordinal == 4)
 testing.expect(t, receipt.items[1].key.id == "alpha" && receipt.items[2].key.id == "bravo" && receipt.items[2].key.sequence == 2 && receipt.items[2].live)
 release_receipt(&receipt)
 // A borrower taken before the commit stays valid until it is finished.
 if pe == .None { testing.expect_value(t, finish(&pinned), Error.None) }
 testing.expect_value(t, close(&f.owner), Error.None)
 f.owner, err = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { return }
 merged, me := revision_facts(&f.owner, writer, snap(&f, "merged", 1))
 testing.expect(t, me == .None && merged.active && merged.role == .Replacement && merged.commit == 4)
 for id in ([2]string{"alpha", "bravo"}) {
  old, oe := revision_facts(&f.owner, writer, snap(&f, id, 1))
  new, ne := revision_facts(&f.owner, writer, snap(&f, id, 2))
  testing.expect(t, oe == .None && old.active && old.role == .Ordinary)
  testing.expect(t, ne == .None && !new.active && new.role == .Retired && new.commit == 4 && new.revision == old.revision && new.instance == old.instance)
  _, denied := select_head_plan(&f.owner, writer, snap(&f, id, 2), context.allocator)
  testing.expect_value(t, denied, Error.Inactive)
  detail_value, de := detail(&f.owner, writer, id, {}, false, context.allocator)
  testing.expect(t, de == .None && detail_value.sequence == 2)
  release_detail(&detail_value)
 }
 other, ce := revision_facts(&f.owner, writer, snap(&f, "charlie", 1))
 testing.expect(t, ce == .None && other.active && other.commit == 3)
 fresh, fe := select_head_plan(&f.owner, writer, snap(&f, "merged", 1), context.allocator)
 testing.expect_value(t, fe, Error.None)
 if fe == .None { testing.expect_value(t, finish(&fresh), Error.None) }

 // An ordinary edit keeps the source inactive.
 items := [1]Change_Item{{id = "alpha", expected = snap(&f, "alpha", 2), bytes = plan_source("alpha", "edited")}}
 edit, ee := apply(&f.owner, writer, request_key(10), {intent = .Update, items = items[:], reason = "edit"}, context.allocator)
 testing.expect_value(t, ee, Error.None)
 release_receipt(&edit)
 edited, ef := revision_facts(&f.owner, writer, snap(&f, "alpha", 3))
 testing.expect(t, ef == .None && !edited.active && edited.role == .Ordinary)

 // The exact retry returns the original receipt after later edits.
 again, ae := consolidate(&f.owner, writer, request_key(9), request, context.allocator)
 testing.expect(t, ae == .None && again.commit == 4 && len(again.items) == 3 && again.items[1].key.sequence == 2)
 release_receipt(&again)
 request.activate = false
 _, changed := consolidate(&f.owner, writer, request_key(9), request, context.allocator)
 testing.expect_value(t, changed, Error.Request_Conflict)
 testing.expect(t, sql_scalar(f.owner.db, "SELECT high_water FROM meta", 5) == .None)
}

@(test)
consolidate_inactive_replacement_is_durable :: proc(t: ^testing.T) {
 f: Consolidate_Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 sources := pair_sources(&f)
 receipt, err := consolidate(&f.owner, writer, request_key(9), {sources = sources[:], bytes = plan_source("merged", "m"), activate = false}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)
 facts, fe := revision_facts(&f.owner, writer, snap(&f, "merged", 1))
 testing.expect(t, fe == .None && !facts.active && facts.role == .Replacement)
 _, denied := select_head_plan(&f.owner, writer, snap(&f, "merged", 1), context.allocator)
 testing.expect_value(t, denied, Error.Inactive)
}

@(test)
consolidate_refusals_leave_version_one_state :: proc(t: ^testing.T) {
 f: Consolidate_Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 good := pair_sources(&f)
 bytes := plan_source("merged", "m")
 refuse :: proc(t: ^testing.T, f: ^Consolidate_Fixture, caller: Caller, sources: []Consolidate_Source, bytes: []u8, want: Error, loc := #caller_location) {
  _, err := consolidate(&f.owner, caller, request_key(9), {sources = sources, bytes = bytes, activate = true}, context.allocator)
  testing.expect_value(t, err, want, loc = loc)
  expect_untouched(t, f, loc)
 }
 denied := writer; denied.consolidate = false
 refuse(t, &f, denied, good[:], bytes, .Unauthorized)
 denied = writer; denied.author = false
 refuse(t, &f, denied, good[:], bytes, .Unauthorized)
 refuse(t, &f, writer, good[:1], bytes, .Invalid_Input)
 duplicate := [2]Consolidate_Source{good[0], good[0]}
 refuse(t, &f, writer, duplicate[:], bytes, .Invalid_Input)
 refuse(t, &f, writer, good[:], plan_source("alpha", "m"), .Invalid_Input)
 refuse(t, &f, writer, good[:], plan_source("charlie", "m"), .Reserved)
 refuse(t, &f, writer, good[:], transmute([]u8)string("{"), .Invalid_Input)
 stale := good; stale[1].expected.sequence = 2
 refuse(t, &f, writer, stale[:], bytes, .Conflict)
 foreign_origin := good; foreign_origin[1].expected.authority[0] ~= 1
 refuse(t, &f, writer, foreign_origin[:], bytes, .Invalid_Input)
 missing := good; missing[1] = {id = "delta", expected = snap(&f, "delta", 1)}
 refuse(t, &f, writer, missing[:], bytes, .Missing)
}

@(test)
consolidate_late_write_faults_roll_back_everything :: proc(t: ^testing.T) {
 f: Consolidate_Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 sources := pair_sources(&f)
 request := Consolidation{sources = sources[:], bytes = plan_source("merged", "m"), activate = true}
 // Temporary triggers belong to this connection and leave the file schema alone.
 faults := [4]cstring{
  "CREATE TEMP TRIGGER consolidate_fault BEFORE INSERT ON main.history WHEN NEW.id='merged' BEGIN SELECT RAISE(ABORT,'fault'); END",
  "CREATE TEMP TRIGGER consolidate_fault BEFORE INSERT ON main.history WHEN NEW.id='bravo' BEGIN SELECT RAISE(ABORT,'fault'); END",
  "CREATE TEMP TRIGGER consolidate_fault BEFORE INSERT ON main.receipts BEGIN SELECT RAISE(ABORT,'fault'); END",
  "CREATE TEMP TRIGGER consolidate_fault BEFORE INSERT ON main.receipt_items WHEN NEW.position=2 BEGIN SELECT RAISE(ABORT,'fault'); END",
 }
 for fault in faults {
  testing.expect_value(t, sql_execute(f.owner.db, fault), Error.None)
  _, err := consolidate(&f.owner, writer, request_key(9), request, context.allocator)
  testing.expect(t, err != .None)
  testing.expect(t, !f.owner.quarantined)
  expect_untouched(t, &f)
  testing.expect_value(t, sql_execute(f.owner.db, "DROP TRIGGER consolidate_fault"), Error.None)
 }
 cancel: u32 = 1
 f.owner.cancel = &cancel
 _, stopped := consolidate(&f.owner, writer, request_key(9), request, context.allocator)
 testing.expect_value(t, stopped, Error.Cancelled)
 expect_untouched(t, &f)
 f.owner.cancel = nil
 receipt, err := consolidate(&f.owner, writer, request_key(9), request, context.allocator)
 testing.expect(t, err == .None && receipt.commit == 4)
 release_receipt(&receipt)
}

@(test)
consolidate_allocation_failures_release_everything :: proc(t: ^testing.T) {
 f: Consolidate_Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 sources := pair_sources(&f)
 request := Consolidation{sources = sources[:], bytes = plan_source("merged", "m"), activate = true}
 done := false
 for index in 1..=4096 {
  audit := Candidate_Allocation_Audit{fail_at = index}
  failing := mem.Allocator{procedure = candidate_audit_allocator, data = &audit}
  receipt, err := consolidate(&f.owner, writer, request_key(9), request, failing)
  if err == .None {
   release_receipt(&receipt)
   testing.expect(t, audit.live == 0)
   done = true
   break
  }
  testing.expect(t, audit.live == 0)
  expect_untouched(t, &f)
 }
 testing.expect(t, done)
}

@(test)
consolidate_damaged_facts_fail_closed_until_restored :: proc(t: ^testing.T) {
 f: Consolidate_Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 sources := pair_sources(&f)
 receipt, err := consolidate(&f.owner, writer, request_key(9), {sources = sources[:], bytes = plan_source("merged", "m"), activate = true}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)
 // A retired source that claims to be active contradicts its receipt.
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE activation SET active=1 WHERE id='alpha' AND seq=2"), Error.None)
 _, lookup := read(&f.owner, writer, {kind = .Lookup, request = request_key(9)}, context.allocator)
 testing.expect_value(t, lookup, Error.Corrupt)
 testing.expect_value(t, close(&f.owner), Error.None)
 damaged: Error
 f.owner, damaged = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, damaged, Error.Corrupt)
 // Repair the fixture row with a direct connection, then reopen.
 db: rawptr
 candidate, ce := open_candidate(f.root.store_fd, "catalog.sqlite", false)
 testing.expect_value(t, ce, Error.None)
 testing.expect(t, sqlite3_open(cstring(&candidate.path[0]), &db) == SQLITE_OK)
 testing.expect_value(t, sql_execute(db, "UPDATE activation SET active=0 WHERE id='alpha' AND seq=2"), Error.None)
 testing.expect_value(t, sql_close(db), Error.None)
 _ = test_close(candidate.fd)
 f.owner, damaged = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, damaged, Error.None)
}
