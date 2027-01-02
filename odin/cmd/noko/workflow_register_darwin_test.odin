#+test
#+build darwin
package main

// Host decisions over a real private Hako SQLite store, and agreement of the
// pure package limits with the production ones.

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import fp "../../flowplan"
import reg "../../workflowregister"

@(private = "file")
SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"first"}],"steps":[{"id":"s","nodeId":"s"}],"transitions":[]}`

@(test)
workflow_register_limits_match_production :: proc(t: ^testing.T) {
	testing.expect_value(t, reg.TEXT_MAX_BYTES, fp.TEXT_EDIT_MAX_BYTES)
	long := strings.repeat("a", reg.ID_MAX_BYTES + 1)
	defer delete(long)
	for id in ([]string{"a", "A.b_c-9", "", ".a", "-a", "a..b", "a/b", "a b", long[:reg.ID_MAX_BYTES], long}) {
		testing.expect_value(t, reg.valid_id(id), catalog.valid_id(id))
	}
}

@(test)
workflow_register_candidate_renames_only_the_root_id :: proc(t: ^testing.T) {
	source := transmute([]u8)string(SOURCE)
	same, id, ok := register_candidate(source, "")
	testing.expect(t, ok && id == "demo" && string(same) == SOURCE)
	delete(same)
	delete(id)
	renamed, other, other_ok := register_candidate(source, "next-one")
	want, _ := strings.replace(SOURCE, `"id":"demo"`, `"id":"next-one"`, 1, context.temp_allocator)
	testing.expect(t, other_ok && other == "next-one" && string(renamed) == want)
	delete(renamed)
	delete(other)
	for bad in ([]string{`{}`, `{"id":1}`, `{"id":"a","id":"b"}`, `{"id":"a","workflowId":"a"}`, `{"id":"a"} x`, `not json`}) {
		_, _, bad_ok := register_candidate(transmute([]u8)bad, "")
		testing.expect(t, !bad_ok)
	}
}

@(test)
workflow_register_facts_tell_deleted_from_absent :: proc(t: ^testing.T) {
	path: [1024]u8
	temporary := os.get_env("TMPDIR", context.temp_allocator)
	n := copy(path[:], temporary)
	n += copy(path[n:], "/workflow-register.XXXXXX")
	if len(temporary) == 0 || posix.mkdtemp(raw_data(path[:])) == nil {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	dir := string(path[:n])
	defer _ = os.remove_all(dir)
	fd := i32(posix.open(cstring(raw_data(path[:])), {}))
	defer _ = posix.close(posix.FD(fd))
	info: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &info) != .OK {
		testing.expect(t, false, "cannot open the private fixture")
		return
	}
	root := catalog.Verified_Root{store_fd = fd, config_fd = fd, device = u64(info.st_dev), inode = u64(info.st_ino), config_device = u64(info.st_dev), config_inode = u64(info.st_ino)}
	created, create_err := catalog.open(root, .Init, context.allocator)
	testing.expect(t, create_err == .None && catalog.close(&created) == .None)
	owner, open_err := catalog.open(root, .Existing, context.allocator)
	if open_err != .None {
		testing.expect(t, false, "cannot open the catalog")
		return
	}
	defer _ = catalog.close(&owner)

	absent, _, absent_err := register_facts(&owner, "demo", false)
	testing.expect(t, absent_err == .None && reg.decide_register(absent) == .Create)

	items := [1]catalog.Change_Item{{id = "demo", bytes = transmute([]u8)string(SOURCE)}}
	author := catalog.Caller{principal = "local", author = true, delete = true}
	receipt, apply_err := catalog.apply(&owner, author, {0 = 1}, {intent = .Import, items = items[:], reason = "fixture"}, context.allocator)
	testing.expect_value(t, apply_err, catalog.Error.None)
	catalog.release_receipt(&receipt)

	present, head, present_err := register_facts(&owner, "demo", false)
	testing.expect(t, present_err == .None && head.sequence == 1)
	testing.expect_value(t, reg.decide_register(present), reg.Register_Decision.Duplicate_Refused)
	replace, _, _ := register_facts(&owner, "demo", true)
	testing.expect_value(t, reg.decide_register(replace), reg.Register_Decision.Overwrite)

	doomed := [1]catalog.Change_Item{{id = "demo", expected = head}}
	removed, delete_err := catalog.apply(&owner, author, {0 = 2}, {intent = .Delete, items = doomed[:], reason = "fixture"}, context.allocator)
	testing.expect_value(t, delete_err, catalog.Error.None)
	catalog.release_receipt(&removed)
	gone, _, gone_err := register_facts(&owner, "demo", true)
	testing.expect(t, gone_err == .None)
	testing.expect_value(t, reg.decide_register(gone), reg.Register_Decision.Deleted_Refused)
}
