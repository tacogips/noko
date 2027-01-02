#+test
package catalog

import "core:testing"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"

@(private="file")
DURABLE_V1 :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private="file")
DURABLE_V2 :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"two"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private="file")
DURABLE_AUTHOR :: Caller{principal = "alice", author = true, delete = true, read = true, source = true}
@(private="file")
DURABLE_RUNNER :: Caller{principal = "local", read = true, source = true}

@(private="file")
Durable_Fixture :: struct { fd: i32, root: Verified_Root, owner: Owner, request: u8 }

@(private="file")
open_durable_fixture :: proc(t: ^testing.T, f: ^Durable_Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-durable.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return false }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return false }
 f.fd = i32(posix.open(cstring(&path[0]), {}))
 if f.fd < 0 { testing.expect(t, false); return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(f.fd), &st) != {} { testing.expect(t, false); return false }
 f.root = Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 err: Error
 f.owner, err = open(f.root, .Init, context.allocator)
 testing.expect(t, err == .None)
 return err == .None
}

@(private="file")
durable_apply :: proc(t: ^testing.T, f: ^Durable_Fixture, intent: Intent, source: string, expected: i64) -> bool {
 f.request += 1
 key: Request_ID
 key[0] = f.request
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)source}}
 if intent != .Import { items[0].expected = Snapshot{authority = f.owner.root.authority, id = "demo", sequence = expected} }
 receipt, e := apply(&f.owner, DURABLE_AUTHOR, key, Change{intent = intent, items = items[:], reason = "durable"}, context.allocator)
 testing.expect(t, e == .None)
 if e == .None { release_receipt(&receipt) }
 return e == .None
}

@(private="file")
durable_snapshot :: proc(f: ^Durable_Fixture, id: string, sequence: i64) -> Snapshot {
 return Snapshot{authority = f.owner.root.authority, id = id, sequence = sequence}
}

@(private="file")
durable_pair :: proc(t: ^testing.T, source: string) -> (Digest_Pair, bool) {
 plan, d := fp.compile(transmute([]u8)source, nil, context.allocator)
 testing.expect(t, d.code == .None)
 if d.code != .None { return {}, false }
 defer fp.release(&plan)
 s, ok := fp.summary(&plan)
 return Digest_Pair{s.revision, s.instance}, ok
}

@(test)
durable_selection_copies_bytes_and_releases_once :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 if !durable_apply(t, &f, .Import, DURABLE_V1, 0) { _ = close(&f.owner); return }
 want, ok := durable_pair(t, DURABLE_V1)
 testing.expect(t, ok)
 s, e := select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 1), want, {}, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { _ = close(&f.owner); return }
 testing.expect(t, string(s.bytes) == DURABLE_V1)
 testing.expect(t, s.revision == want.revision && s.instance == want.instance)
 key := durable_key(&s)
 testing.expect(t, key.id == "demo" && key.sequence == 1 && key.authority == f.owner.root.authority)
 testing.expect(t, durable_check(&s) == .None)
 // The owner stays held, so a second owner cannot take the writer.
 other, oe := open(f.root, .Existing, context.allocator)
 testing.expect(t, oe == .Busy || oe == .In_Use)
 if oe == .None { _ = close(&other) }
 testing.expect(t, f.owner.db != nil)
 testing.expect(t, durable_release(&s) == .None)
 testing.expect(t, f.owner.db == nil && !s.live && s.bytes == nil)
 testing.expect(t, durable_release(&s) == .Invalid_Input)
 testing.expect(t, durable_check(&s) == .Invalid_Input)
 testing.expect(t, durable_key(&s) == Snapshot{})
 // Both resources are free again after the single release.
 again, ae := open(f.root, .Existing, context.allocator)
 testing.expect(t, ae == .None)
 if ae == .None { _ = close(&again) }
}

@(test)
durable_selection_requires_read_and_source :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 defer _ = close(&f.owner)
 if !durable_apply(t, &f, .Import, DURABLE_V1, 0) { return }
 key := durable_snapshot(&f, "demo", 1)
 for caller in ([]Caller{
  {principal = "local", read = true},
  {principal = "local", source = true},
  {principal = "local", author = true, delete = true},
  {read = true, source = true},
 }) {
  _, e := select_durable(&f.owner, caller, key, nil, {}, context.allocator)
  testing.expect(t, e == .Unauthorized)
 }
 testing.expect(t, f.owner.db != nil && !f.owner.quarantined)
 _, e := select_durable(nil, DURABLE_RUNNER, key, nil, {}, context.allocator)
 testing.expect(t, e == .Unauthorized)
}

@(test)
durable_selection_refuses_stale_missing_and_tombstoned_heads :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 defer _ = close(&f.owner)
 if !durable_apply(t, &f, .Import, DURABLE_V1, 0) { return }
 if !durable_apply(t, &f, .Update, DURABLE_V2, 1) { return }
 v1, ok1 := durable_pair(t, DURABLE_V1)
 v2, ok2 := durable_pair(t, DURABLE_V2)
 testing.expect(t, ok1 && ok2)

 // The old sequence is stale, even though its bytes are still stored.
 _, e := select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 1), v1, {}, context.allocator)
 testing.expect(t, e == .Conflict)
 _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 3), v2, {}, context.allocator)
 testing.expect(t, e == .Conflict)
 // Either digest alone disagreeing refuses and leaves nothing held.
 wrong_revision := v2
 wrong_revision.revision[0] ~= 1
 wrong_instance := v2
 wrong_instance.instance[0] ~= 1
 for pair in ([]Digest_Pair{v1, wrong_revision, wrong_instance}) {
  _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 2), pair, {}, context.allocator)
  testing.expect(t, e == .Conflict)
 }
 // Authority, sequence and ID shape are exact.
 other_authority := durable_snapshot(&f, "demo", 2)
 other_authority.authority[0] ~= 1
 _, e = select_durable(&f.owner, DURABLE_RUNNER, other_authority, v2, {}, context.allocator)
 testing.expect(t, e == .Invalid_Input)
 _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 0), v2, {}, context.allocator)
 testing.expect(t, e == .Invalid_Input)
 _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "bad id", 2), v2, {}, context.allocator)
 testing.expect(t, e == .Invalid_Input)
 _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "absent", 1), nil, {}, context.allocator)
 testing.expect(t, e == .Missing)
 // Without a pair the exact live head is still required.
 s, se := select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 2), nil, {}, context.allocator)
 testing.expect(t, se == .None && string(s.bytes) == DURABLE_V2)
 if se == .None {
  // The shared pin fences delete while the selection is held.
  f.request += 1
  rid: Request_ID
  rid[0] = f.request
  items := [1]Change_Item{{id = "demo", expected = durable_snapshot(&f, "demo", 2)}}
  _, de := apply(&f.owner, DURABLE_AUTHOR, rid, Change{intent = .Delete, items = items[:], reason = "delete"}, context.allocator)
  testing.expect(t, de == .In_Use)
  // Release closes the owner, so reopen it for the tombstone case.
  testing.expect(t, durable_release(&s) == .None)
 }
 re: Error
 f.owner, re = open(f.root, .Existing, context.allocator)
 testing.expect(t, re == .None)
 if re != .None { return }
 if !durable_apply(t, &f, .Delete, "", 2) { return }
 _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 3), nil, {}, context.allocator)
 testing.expect(t, e == .Missing)
 _, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 2), nil, {}, context.allocator)
 testing.expect(t, e == .Missing)
}

@(test)
durable_selection_detects_late_update_and_tombstone :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 if !durable_apply(t, &f, .Import, DURABLE_V1, 0) { _ = close(&f.owner); return }
 s, e := select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 1), nil, {}, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { _ = close(&f.owner); return }
 // The fence permits an update by the same owner, so the check must see it.
 testing.expect(t, durable_apply(t, &f, .Update, DURABLE_V2, 1))
 testing.expect(t, durable_check(&s) == .Conflict)
 // The selected copy is unchanged by the late head move.
 testing.expect(t, string(s.bytes) == DURABLE_V1 && s.sequence == 1)
 testing.expect(t, durable_release(&s) == .None)

 f.owner, e = open(f.root, .Existing, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 s, e = select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 2), nil, {}, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { _ = close(&f.owner); return }
 testing.expect(t, durable_check(&s) == .None)
 testing.expect(t, sql_execute(f.owner.db, "UPDATE heads SET live=0 WHERE id='demo'") == .None)
 testing.expect(t, durable_check(&s) == .Missing)
 testing.expect(t, sql_execute(f.owner.db, "UPDATE heads SET live=1 WHERE id='demo'") == .None)
 testing.expect(t, durable_check(&s) == .None)
 // A quarantined owner can never validate a publication.
 f.owner.quarantined = true
 testing.expect(t, durable_check(&s) == .Unknown)
 f.owner.quarantined = false
 testing.expect(t, durable_release(&s) == .None)
 testing.expect(t, durable_release(&s) == .Invalid_Input)
}

@(test)
durable_selection_checks_inputs_and_frees_on_refusal :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 defer _ = close(&f.owner)
 source := `{"format":"noko-plan-1","id":"demo","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`
 bindings := [1]fp.Binding{{"p", "one"}}
 permissions := [1]string{"db"}
 inputs := host.Inputs{bindings = bindings[:], dependencies = permissions[:]}
 f.request += 1
 rid: Request_ID
 rid[0] = f.request
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)source, inputs = inputs}}
 receipt, e := apply(&f.owner, DURABLE_AUTHOR, rid, Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect(t, e == .None)
 if e != .None { return }
 release_receipt(&receipt)
 key := durable_snapshot(&f, "demo", 1)
 // Missing, changed and surplus inputs fail before any pin or copy is held.
 other := [1]fp.Binding{{"p", "two"}}
 for refused in ([]host.Inputs{{}, {bindings = bindings[:]}, {bindings = other[:], dependencies = permissions[:]}, {bindings = bindings[:], dependencies = []string{"db", "extra"}}}) {
  _, se := select_durable(&f.owner, DURABLE_RUNNER, key, nil, refused, context.allocator)
  testing.expect(t, se != .None)
 }
 s, se := select_durable(&f.owner, DURABLE_RUNNER, key, nil, inputs, context.allocator)
 testing.expect(t, se == .None && string(s.bytes) == source)
 if se != .None { return }
 // The pin is the only fence taken, and the failures above left none behind.
 testing.expect(t, sql_scalar(f.owner.db, "SELECT count(*) FROM history", 1) == .None)
 reopen_after := durable_release(&s)
 testing.expect(t, reopen_after == .None)
 f.owner, e = open(f.root, .Existing, context.allocator)
 testing.expect(t, e == .None)
}

// Releases for real and then reports an error for the calls in failing. The pin
// is call 0, then the candidate, writer and configuration lock.
@(private="file")
Durable_Fault :: struct { failing: bit_set[0 ..< 4], calls: int }

@(private="file")
durable_faulty_release :: proc(fd: i32, data: rawptr) -> bool {
 f := cast(^Durable_Fault)data
 index := f.calls
 f.calls += 1
 released := posix.close(posix.FD(fd)) == .OK
 return released && !(index < 4 && index in f.failing)
}

@(test)
durable_checked_release_says_what_became_of_the_owner :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 if !durable_apply(t, &f, .Import, DURABLE_V1, 0) { _ = close(&f.owner); return }
 key := durable_snapshot(&f, "demo", 1)

 // A healthy release consumes the owner.
 s, e := select_durable(&f.owner, DURABLE_RUNNER, key, nil, {}, context.allocator)
 testing.expect_value(t, e, Error.None)
 if e != .None { _ = close(&f.owner); return }
 state, err := durable_release_checked(&s)
 testing.expect_value(t, state, Close_State.Closed)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, f.owner.db == nil && !s.live)

 // A lock or the pin that fails to close after SQLite did: consumed, with an error.
 Case :: struct { failing: bit_set[0 ..< 4], state: Close_State }
 for c in ([2]Case{{{2}, .Cleanup_Failed}, {{0}, .Closed}}) {
  f.owner, e = open(f.root, .Existing, context.allocator)
  testing.expect_value(t, e, Error.None)
  if e != .None { return }
  s, e = select_durable(&f.owner, DURABLE_RUNNER, key, nil, {}, context.allocator)
  testing.expect_value(t, e, Error.None)
  if e != .None { _ = close(&f.owner); return }
  fault := Durable_Fault{failing = c.failing}
  got, pin_released, failed := durable_release_with(&s, durable_faulty_release, &fault)
  testing.expect_value(t, got, c.state)
  testing.expect_value(t, pin_released, 0 not_in c.failing)
  testing.expect_value(t, failed, Error.Write_Failed)
  testing.expect_value(t, fault.calls, 4)
  testing.expect(t, f.owner.db == nil && !s.live)
  got, _, failed = durable_release_with(&s, durable_faulty_release, &fault)
  testing.expect_value(t, failed, Error.Invalid_Input)
  testing.expect_value(t, fault.calls, 4)
 }

 // A statement keeps SQLite open: the owner and its fences stay, also when the
 // pin fails at the same time.
 for failing in ([2]bit_set[0 ..< 4]{{}, {0}}) {
  f.owner, e = open(f.root, .Existing, context.allocator)
  testing.expect_value(t, e, Error.None)
  if e != .None { return }
  s, e = select_durable(&f.owner, DURABLE_RUNNER, key, nil, {}, context.allocator)
  testing.expect_value(t, e, Error.None)
  if e != .None { _ = close(&f.owner); return }
  stmt, prepared := sql_prepare(f.owner.db, "SELECT 1")
  testing.expect_value(t, prepared, Error.None)
  before := f.owner
  fault := Durable_Fault{failing = failing}
  got, pin_released, failed := durable_release_with(&s, durable_faulty_release, &fault)
  testing.expect_value(t, got, Close_State.Retained)
  testing.expect_value(t, pin_released, failing == {})
  testing.expect_value(t, failed, Error.Busy if failing == {} else Error.Write_Failed)
  testing.expect_value(t, fault.calls, 1)
  testing.expect(t, !s.live && f.owner.quarantined)
  testing.expect(t, f.owner.db == before.db && f.owner.writer_fd == before.writer_fd && f.owner.candidate_fd == before.candidate_fd && f.owner.config_lock_fd == before.config_lock_fd)
  testing.expect_value(t, sql_finish(stmt), Error.None)
  closed, close_error := close_checked(&f.owner)
  testing.expect_value(t, closed, Close_State.Closed)
  testing.expect_value(t, close_error, Error.None)
 }
}

@(test)
durable_publishable_refuses_a_claimed_head :: proc(t: ^testing.T) {
 f: Durable_Fixture
 if !open_durable_fixture(t, &f) { return }
 defer _ = test_close(f.fd)
 if !durable_apply(t, &f, .Import, DURABLE_V1, 0) { _ = close(&f.owner); return }
 s, e := select_durable(&f.owner, DURABLE_RUNNER, durable_snapshot(&f, "demo", 1), nil, {}, context.allocator)
 testing.expect_value(t, e, Error.None)
 if e != .None { _ = close(&f.owner); return }
 testing.expect_value(t, durable_publishable(&s), Error.None)
 // A claim leaves the sequence as it is, so only the publication rule sees it.
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET claim=1 WHERE id='demo'"), Error.None)
 testing.expect_value(t, durable_check(&s), Error.None)
 testing.expect_value(t, durable_publishable(&s), Error.Missing)
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET claim=0, ownership=0 WHERE id='demo'"), Error.None)
 testing.expect_value(t, durable_publishable(&s), Error.Missing)
 testing.expect_value(t, durable_release(&s), Error.None)
 testing.expect_value(t, durable_publishable(&s), Error.Invalid_Input)
}
