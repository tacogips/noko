#+test
package catalog

import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private="file")
OPERATOR :: Caller{principal = "local", read = true, source = true, author = true, delete = true, activate = true, deactivate = true, consolidate = true}

@(private="file")
Step :: enum { Toggle, Edit, Consolidate }

@(private="file")
Fixture :: struct { path: [4096]u8, root: Verified_Root, owner: Owner }

@(private="file")
source :: proc(id: string) -> []u8 {
 joined := strings.concatenate({`{"format":"noko-local-v1","id":"`, id, `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, id, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}, context.temp_allocator)
 return transmute([]u8)joined
}

@(private="file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 suffix := "catalog-lifecycle.XXXXXX"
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
 for name, i in ([3]string{"alpha", "bravo", "charlie"}) {
  items := [1]Change_Item{{id = name, bytes = source(name)}}
  key: Request_ID
  key[0] = u8(i+1)
  receipt, e := apply(&f.owner, OPERATOR, key, {intent = .Import, items = items[:], reason = "seed"}, context.allocator)
  testing.expect_value(t, e, Error.None)
  if e != .None { return false }
  release_receipt(&receipt)
 }
 return true
}

@(private="file")
fixture_close :: proc(f: ^Fixture) {
 if f.owner.db != nil { _ = close(&f.owner) }
 _ = test_close(f.root.store_fd)
}

// charlie carries toggles and edits. alpha and bravo are consolidated.
@(private="file")
run_step :: proc(t: ^testing.T, f: ^Fixture, step: Step) -> bool {
 authority := f.owner.root.authority
 err: Error
 switch step {
 case .Toggle:
  _, err = set_activation(&f.owner, OPERATOR, {id = "charlie"}, context.allocator)
 case .Edit:
  result: Definition_Result
  request := Definition_Request{action = .Update, id = "charlie", version = 1, revision = 1, node = "n", text = "edited", reason = "test"}
  request.request[0] = 40
  result, err = edit_definition(&f.owner, OPERATOR, request, context.allocator)
  release_definition_result(&result)
 case .Consolidate:
  sources := [2]Consolidate_Source{{id = "alpha", expected = {authority = authority, id = "alpha", sequence = 1}}, {id = "bravo", expected = {authority = authority, id = "bravo", sequence = 1}}}
  key: Request_ID
  key[0] = 50
  receipt: Receipt
  receipt, err = consolidate(&f.owner, OPERATOR, key, {sources = sources[:], bytes = source("merged"), activate = true}, context.allocator)
  release_receipt(&receipt)
 }
 testing.expect_value(t, err, Error.None)
 return err == .None
}

// Every order of the three extensions reopens with the same admission facts.
@(test)
lifecycle_every_upgrade_order_reopens :: proc(t: ^testing.T) {
 orders := [6][3]Step{
  {.Toggle, .Edit, .Consolidate}, {.Toggle, .Consolidate, .Edit},
  {.Edit, .Toggle, .Consolidate}, {.Edit, .Consolidate, .Toggle},
  {.Consolidate, .Toggle, .Edit}, {.Consolidate, .Edit, .Toggle},
 }
 for order in orders {
  f: Fixture
  if !fixture_open(t, &f) { return }
  defer fixture_close(&f)
  have: Extensions
  for step in order {
   if !run_step(t, &f, step) { return }
   kind: Write_Kind
   switch step {
   case .Toggle: kind = .Toggle
   case .Edit: kind = .Edit
   case .Consolidate: kind = .Consolidation
   }
   have = extend_layout(have, kind)
   testing.expect_value(t, close(&f.owner), Error.None)
   err: Error
   f.owner, err = open(f.root, .Existing, context.allocator)
   testing.expect_value(t, err, Error.None)
   if err != .None { return }
   layout, le := layout_of(f.owner.db)
   testing.expect(t, le == .None && extensions_of(layout) == have && layout.version == extension_version(have))
  }
  testing.expect(t, have == JOINT_EXTENSIONS)
  charlie, exists, he := query_head(&f.owner, "charlie")
  testing.expect(t, he == .None && exists && charlie.inactive && charlie.key.sequence == 2)
  for id in ([2]string{"alpha", "bravo"}) {
   head, found, e := query_head(&f.owner, id)
   testing.expect(t, e == .None && found && head.inactive && head.key.sequence == 2)
   old, oe := revision_facts(&f.owner, OPERATOR, {authority = f.owner.root.authority, id = id, sequence = 1})
   testing.expect(t, oe == .None && old.active && old.role == .Ordinary)
  }
  // A retired source can be activated again. Its historical role stays.
  _, ae := set_activation(&f.owner, OPERATOR, {id = "alpha", active = true}, context.allocator)
  testing.expect_value(t, ae, Error.None)
  retired, re := revision_facts(&f.owner, OPERATOR, {authority = f.owner.root.authority, id = "alpha", sequence = 2})
  testing.expect(t, re == .None && retired.role == .Retired && !retired.active)
 }
}

@(test)
lifecycle_wrong_schema_is_refused_unchanged :: proc(t: ^testing.T) {
 damages := [?]cstring{
  "CREATE TABLE extra (value INTEGER) STRICT",
  "CREATE INDEX extra_index ON receipts(reason)",
  "CREATE VIEW extra_view AS SELECT id FROM heads",
  "ALTER TABLE activation ADD COLUMN extra TEXT",
  "UPDATE meta SET high_water=high_water+1",
 }
 for damage in damages {
  f: Fixture
  if !fixture_open(t, &f) { return }
  defer fixture_close(&f)
  if !run_step(t, &f, .Consolidate) { return }
  testing.expect_value(t, sql_execute(f.owner.db, damage), Error.None)
  testing.expect_value(t, close(&f.owner), Error.None)
  owner, err := open(f.root, .Existing, context.allocator)
  testing.expect_value(t, err, Error.Corrupt)
  testing.expect(t, owner.db == nil)
 }
}
