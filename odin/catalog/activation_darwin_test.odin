#+test
package catalog

import "core:mem"
import "core:testing"
import "core:sys/posix"
import fp "../flowplan"
import host "../planhost"

// A parameterized definition with a requirement, so activation is shown to need
// neither bindings nor a permission.
@(private="file")
TYPED :: `{"format":"noko-plan-1","id":"demo","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`
@(private="file")
OTHER :: `{"format":"noko-local-v1","id":"other","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"o"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private="file")
PLAIN :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private="file")
OPERATOR :: Caller{principal = "local", activate = true, deactivate = true}
@(private="file")
AUTHOR :: Caller{principal = "local", read = true, author = true, delete = true}

@(private="file")
Fixture :: struct { fd: i32, root: Verified_Root, owner: Owner, request: u8 }

@(private="file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-activation.XXXXXX"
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
 testing.expect_value(t, err, Error.None)
 return err == .None
}

@(private="file")
fixture_close :: proc(f: ^Fixture) {
 if f.owner.db != nil { _ = close(&f.owner) }
 if f.fd >= 0 { _ = test_close(f.fd) }
}

@(private="file")
reopen :: proc(t: ^testing.T, f: ^Fixture) -> Error {
 testing.expect_value(t, close(&f.owner), Error.None)
 err: Error
 f.owner, err = open(f.root, .Existing, context.allocator)
 return err
}

@(private="file")
change :: proc(t: ^testing.T, f: ^Fixture, intent: Intent, id, source: string, expected: i64) -> bool {
 items := [1]Change_Item{{id = id, bytes = transmute([]u8)source}}
 bindings := [1]fp.Binding{{"p", "v"}}
 permissions := [1]string{"db"}
 if source == TYPED { items[0].inputs = {bindings = bindings[:], dependencies = permissions[:]} }
 if intent != .Import { items[0].expected = {authority = f.owner.root.authority, id = id, sequence = expected} }
 f.request += 1
 key: Request_ID
 key[0] = f.request
 receipt, err := apply(&f.owner, AUTHOR, key, {intent = intent, items = items[:], reason = "test"}, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err == .None { release_receipt(&receipt) }
 return err == .None
}

@(private="file")
set :: proc(f: ^Fixture, request: Activation_Request, caller := OPERATOR) -> (Activation_Result, Error) {
 return set_activation(&f.owner, caller, request, context.allocator)
}

@(private="file")
head_of :: proc(t: ^testing.T, f: ^Fixture, id: string) -> Head {
 head, exists, err := query_head(&f.owner, id)
 testing.expect(t, exists && err == .None)
 return head
}

@(private="file")
selection_error :: proc(f: ^Fixture, id: string, sequence: i64) -> Error {
 selection, err := select_head_plan(&f.owner, {read = true}, {authority = f.owner.root.authority, id = id, sequence = sequence}, context.allocator)
 if err == .None { _ = finish(&selection) }
 return err
}

// Rows that activation must never touch.
@(private="file")
definitions_unchanged :: proc(t: ^testing.T, f: ^Fixture, history, receipts: i64) {
 testing.expect_value(t, sql_scalar(f.owner.db, "SELECT count(*) FROM history", history), Error.None)
 testing.expect_value(t, sql_scalar(f.owner.db, "SELECT count(*) FROM receipts", receipts), Error.None)
 testing.expect_value(t, sql_scalar(f.owner.db, "SELECT high_water FROM meta", receipts), Error.None)
}

// The table policy of executables that predate activation.
OLD_EXTRA_TABLES :: "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','heads','history','content','receipts','receipt_items'))"

@(test)
activation_legacy_migration_and_reopen :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 if !change(t, &f, .Import, "demo", PLAIN, 0) || !change(t, &f, .Import, "other", OTHER, 0) { return }
 testing.expect_value(t, reopen(t, &f), Error.None)
 testing.expect(t, !f.owner.activation)
 testing.expect(t, !head_of(t, &f, "demo").inactive)
 // Activating an active legacy head is a no-op with no DDL.
 result, err := set(&f, {id = "demo", active = true})
 testing.expect(t, err == .None && result.active && !result.changed)
 testing.expect_value(t, sql_scalar(f.owner.db, OLD_EXTRA_TABLES, 0), Error.None)
 testing.expect_value(t, sql_scalar(f.owner.db, "SELECT count(*) FROM pragma_table_info('heads')", 6), Error.None)

 result, err = set(&f, {id = "demo"})
 testing.expect(t, err == .None && !result.active && result.changed && result.key.sequence == 1)
 testing.expect(t, f.owner.activation)
 testing.expect_value(t, sql_scalar(f.owner.db, OLD_EXTRA_TABLES, 1), Error.None)
 definitions_unchanged(t, &f, 2, 2)
 testing.expect_value(t, selection_error(&f, "demo", 1), Error.Inactive)
 testing.expect_value(t, selection_error(&f, "other", 1), Error.None)

 testing.expect_value(t, reopen(t, &f), Error.None)
 testing.expect(t, f.owner.activation && head_of(t, &f, "demo").inactive && !head_of(t, &f, "other").inactive)
 testing.expect_value(t, selection_error(&f, "demo", 1), Error.Inactive)
 // A new import into the migrated layout defaults active.
 if !change(t, &f, .Import, "third", `{"format":"noko-local-v1","id":"third","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, 0) { return }
 testing.expect(t, !head_of(t, &f, "third").inactive)
 result, err = set(&f, {id = "demo", active = true})
 testing.expect(t, err == .None && result.changed)
 testing.expect_value(t, selection_error(&f, "demo", 1), Error.None)
 // The marker stays after reactivation.
 testing.expect_value(t, sql_scalar(f.owner.db, OLD_EXTRA_TABLES, 1), Error.None)
}

@(test)
activation_preconditions_and_visibility :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 if !change(t, &f, .Import, "demo", TYPED, 0) { return }
 authority := f.owner.root.authority
 foreign_authority := authority
 foreign_authority[0] ~= 1
 current := Snapshot{authority = authority, id = "demo", sequence = 1}
 refusals := [?]struct { request: Activation_Request, caller: Caller, want: Error } {
  {{id = "missing"}, OPERATOR, .Missing},
  {{id = "../demo"}, OPERATOR, .Invalid_Input},
  {{id = "demo"}, {principal = "local", activate = true, read = true, author = true, delete = true}, .Unauthorized},
  {{id = "demo", active = true}, {principal = "local", deactivate = true, read = true, author = true}, .Unauthorized},
  {{id = "demo"}, {principal = "other", activate = true, deactivate = true}, .Unauthorized},
  {{id = "demo", has_origin = true, origin = {authority = foreign_authority, id = "demo"}}, OPERATOR, .Invalid_Target},
  {{id = "demo", has_origin = true, origin = {authority = authority, id = "other"}}, OPERATOR, .Invalid_Target},
  {{id = "demo", has_expected = true, expected = {authority = foreign_authority, id = "demo", sequence = 1}}, OPERATOR, .Invalid_Target},
  {{id = "demo", has_expected = true, expected = {authority = authority, id = "demo", sequence = 2}}, OPERATOR, .Conflict},
  {{id = "demo", has_expected_active = true, expected_active = false}, OPERATOR, .Conflict},
  // Stale and already desired still conflicts.
  {{id = "demo", active = true, has_expected_active = true, expected_active = false}, OPERATOR, .Conflict},
 }
 for row in refusals {
  _, err := set(&f, row.request, row.caller)
  testing.expect_value(t, err, row.want)
  testing.expect(t, !f.owner.activation)
 }
 definitions_unchanged(t, &f, 1, 1)

 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET claim=1"), Error.None)
 _, err := set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.Reserved)
 _, err = set(&f, {id = "demo", active = true})
 testing.expect_value(t, err, Error.Reserved)
 testing.expect_value(t, sql_scalar(f.owner.db, "SELECT claim FROM heads", 1), Error.None)
 // Hidden wins over claimed and over a stale revision.
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET ownership=0"), Error.None)
 _, err = set(&f, {id = "demo", has_expected = true, expected = {authority = authority, id = "demo", sequence = 9}})
 testing.expect_value(t, err, Error.Missing)
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET ownership=1, claim=0"), Error.None)

 // A selected head is fenced, also for a matching state.
 bindings := [1]fp.Binding{{"p", "v"}}
 permissions := [1]string{"db"}
 inputs := host.Inputs{bindings = bindings[:], dependencies = permissions[:]}
 inputs_selection, se := select_head_plan_inputs(&f.owner, {read = true}, current, inputs, context.allocator)
 testing.expect_value(t, se, Error.None)
 if se != .None { return }
 _, err = set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.In_Use)
 _, err = set(&f, {id = "demo", active = true})
 testing.expect_value(t, err, Error.In_Use)
 testing.expect_value(t, finish(&inputs_selection), Error.None)

 cancelled: u32 = 1
 f.owner.cancel = &cancelled
 _, err = set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.Cancelled)
 f.owner.cancel = nil
 testing.expect(t, !head_of(t, &f, "demo").inactive)

 _, err = set(&f, {id = "demo", has_expected = true, expected = current, has_expected_active = true, expected_active = true, has_origin = true, origin = {authority = authority, id = "demo"}})
 testing.expect_value(t, err, Error.None)
 // Replaying the now stale bit conflicts. The unconditional setter converges.
 _, err = set(&f, {id = "demo", has_expected_active = true, expected_active = true})
 testing.expect_value(t, err, Error.Conflict)
 result, again := set(&f, {id = "demo"})
 testing.expect(t, again == .None && !result.changed && !result.active)
 // Every selector refuses, including explicit digests.
 _, se = select_head_plan(&f.owner, {read = true}, current, context.allocator)
 testing.expect_value(t, se, Error.Inactive)
 _, se = select_plan(&f.owner, {read = true}, current, {}, {}, context.allocator)
 testing.expect_value(t, se, Error.Inactive)
 _, se = select_plan_inputs(&f.owner, {read = true}, current, {}, {}, inputs, context.allocator)
 testing.expect_value(t, se, Error.Inactive)
 _, se = select_head_plan_inputs(&f.owner, {read = true}, current, inputs, context.allocator)
 testing.expect_value(t, se, Error.Inactive)
 definitions_unchanged(t, &f, 1, 1)
}

@(test)
activation_survives_definition_changes :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 if !change(t, &f, .Import, "demo", PLAIN, 0) { return }
 _, err := set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.None)
 if !change(t, &f, .Update, "demo", PLAIN, 1) { return }
 testing.expect(t, head_of(t, &f, "demo").inactive)
 shown, de := detail(&f.owner, {principal = "local", read = true}, "demo", {}, false, context.allocator)
 testing.expect(t, de == .None && shown.current && !shown.active && shown.sequence == 2)
 release_detail(&shown)
 old, oe := detail(&f.owner, {principal = "local", read = true}, "demo", {authority = f.owner.root.authority, id = "demo", sequence = 1}, false, context.allocator)
 testing.expect(t, oe == .None && !old.current && !old.active)
 release_detail(&old)
 if !change(t, &f, .Delete, "demo", "", 2) { return }
 _, err = set(&f, {id = "demo", active = true})
 testing.expect_value(t, err, Error.Missing)
 testing.expect(t, head_of(t, &f, "demo").inactive)
 items := [1]Change_Item{{id = "demo", expected = {authority = f.owner.root.authority, id = "demo", sequence = 3}, target = {authority = f.owner.root.authority, id = "demo", sequence = 1}}}
 key: Request_ID
 key[0] = 99
 receipt, re := apply(&f.owner, AUTHOR, key, {intent = .Restore, items = items[:], reason = "restore"}, context.allocator)
 testing.expect_value(t, re, Error.None)
 if re == .None { release_receipt(&receipt) }
 testing.expect(t, head_of(t, &f, "demo").inactive)
 testing.expect_value(t, selection_error(&f, "demo", 4), Error.Inactive)
}

@(private="file")
exhausted :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
 return nil, .Out_Of_Memory
}

@(test)
activation_failed_migration_rolls_back :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 if !change(t, &f, .Import, "demo", PLAIN, 0) { return }
 _, oom := set_activation(&f.owner, OPERATOR, {id = "demo"}, mem.Allocator{procedure = exhausted})
 testing.expect_value(t, oom, Error.Out_Of_Memory)
 testing.expect(t, !f.owner.quarantined && !f.owner.activation)
 // A temporary trigger fails the bit change after both DDL steps.
 testing.expect_value(t, sql_execute(f.owner.db, "CREATE TEMP TRIGGER fail_toggle BEFORE UPDATE ON heads BEGIN SELECT RAISE(ABORT, 'fault'); END"), Error.None)
 _, err := set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.Write_Failed)
 testing.expect(t, !f.owner.quarantined && !f.owner.activation)
 testing.expect_value(t, sql_scalar(f.owner.db, OLD_EXTRA_TABLES, 0), Error.None)
 testing.expect_value(t, reopen(t, &f), Error.None)
 testing.expect(t, !f.owner.activation && !head_of(t, &f, "demo").inactive)
 _, err = set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.None)
}

@(test)
activation_refuses_damaged_and_unknown_storage :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_open(t, &f) { return }
 defer fixture_close(&f)
 if !change(t, &f, .Import, "demo", PLAIN, 0) { return }
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE content SET bytes=X'00'"), Error.None)
 _, err := set(&f, {id = "demo"})
 testing.expect_value(t, err, Error.Damaged_Snapshot)
 testing.expect(t, !f.owner.activation)

 damages := [?]struct { legacy: bool, first, second: cstring } {
  {true, "ALTER TABLE heads ADD COLUMN active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1))", ""},
  {true, "CREATE TABLE activation_format (singleton INTEGER PRIMARY KEY CHECK(singleton=1), format INTEGER NOT NULL CHECK(format=1), authority BLOB NOT NULL CHECK(length(authority)=16)) STRICT", ""},
  {true, "CREATE INDEX extra_index ON heads(live)", ""},
  {false, "DELETE FROM activation_format", ""},
  {false, "UPDATE activation_format SET authority=zeroblob(16)", ""},
  {false, "PRAGMA ignore_check_constraints=ON", "UPDATE heads SET active=2"},
  {false, "ALTER TABLE heads DROP COLUMN claim", ""},
 }
 for damage in damages {
  g: Fixture
  if !fixture_open(t, &g) { return }
  if change(t, &g, .Import, "demo", PLAIN, 0) {
   if !damage.legacy {
    _, se := set(&g, {id = "demo"})
    testing.expect_value(t, se, Error.None)
   }
   testing.expect_value(t, sql_execute(g.owner.db, damage.first), Error.None)
   if damage.second != "" { testing.expect_value(t, sql_execute(g.owner.db, damage.second), Error.None) }
   testing.expect_value(t, reopen(t, &g), Error.Corrupt)
  }
  fixture_close(&g)
 }
}

@(test)
desktop_registration_replacement_checks_activation_at_same_sequence :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	if !testing.expect(t, change(t, &f, .Import, "demo", PLAIN, 0)) {return}
	before := head_of(t, &f, "demo")
	_, de := set(&f, {id = "demo", active = false})
	if !testing.expect_value(t, de, Error.None) {return}
	deactivated := head_of(t, &f, "demo")
	testing.expect_value(t, deactivated.key.sequence, before.key.sequence)
	testing.expect(t, deactivated.inactive)
	REPLACEMENT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"b"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	item := [1]Change_Item{{id = "demo", expected = before.key, bytes = transmute([]u8)string(REPLACEMENT)}}
	edit := Change{intent = .Update, items = item[:], reason = "checked desktop replacement"}
	key: Request_ID
	key[0] = 200
	receipt, refused := apply_expected_active(&f.owner, AUTHOR, key, edit, true, context.allocator)
	defer release_receipt(&receipt)
	testing.expect_value(t, refused, Error.Conflict)
	testing.expect(t, len(receipt.items) == 0)
	current := head_of(t, &f, "demo")
	testing.expect_value(t, current.key.sequence, before.key.sequence)
	testing.expect(t, current.inactive)
	accepted, applied := apply_expected_active(&f.owner, AUTHOR, key, edit, false, context.allocator)
	defer release_receipt(&accepted)
	if !testing.expect_value(t, applied, Error.None) {return}
	testing.expect_value(t, accepted.items[0].key.sequence, before.key.sequence+1)
	testing.expect(t, head_of(t, &f, "demo").inactive)
}

@(test)
desktop_registration_preview_reopens_the_exact_input_bound_revision :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	bindings := [1]fp.Binding{{"p", "a=b"}}
	deps := [1]string{"db"}
	inputs := host.Inputs{bindings[:], deps[:]}
	item := [1]Change_Item{{id = "demo", bytes = transmute([]u8)string(TYPED), inputs = inputs}}
	preview, _, ok := preview_registration(item[0], context.allocator)
	if !testing.expect_value(t, ok, Error.None) {return}
	testing.expect_value(t, preview.parameters, u32(1))
	_, missing, declined := preview_registration({id = "demo", bytes = item[0].bytes}, context.allocator)
	if !testing.expect(t, declined != .None && missing.code != .None) {return}
	key: Request_ID
	key[0] = 201
	receipt, written := apply(&f.owner, AUTHOR, key, {intent = .Import, items = item[:], reason = "typed desktop import"}, context.allocator)
	defer release_receipt(&receipt)
	if !testing.expect_value(t, written, Error.None) {return}
	token := receipt.items[0].key
	caller := Caller{principal = "local", read = true, source = true}
	source, pair, read := registration_source(&f.owner, caller, token, context.allocator)
	defer release_change_source(&source)
	if !testing.expect_value(t, read, Error.None) {return}
	testing.expect(t, string(source.bytes) == TYPED)
	testing.expect_value(t, pair, preview.digests)
	_, _, denied := registration_source(&f.owner, {principal = "local", read = true}, token, context.allocator)
	testing.expect_value(t, denied, Error.Unauthorized)
	for value in ([]string{"", "a", "a=b"}) {
		bindings[0].value = value
		detail, err := detail_inputs(&f.owner, caller, token.id, token, true, inputs, context.allocator)
		defer release_detail(&detail)
		if value == "a=b" {
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, detail.instance, pair.instance)
		} else {
			testing.expect(t, err != .None)
			testing.expect(t, detail.bytes == nil)
		}
	}
}
