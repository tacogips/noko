#+test
package runstore

import "core:testing"
import "core:sys/posix"
import rs "../runstate"
import fc "../flowcore"

@(test)
native_acl_absence_and_invalid_descriptor :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','l','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 testing.expect(t, fd_acl_private(i32(fd)))
 posix.close(fd)
 testing.expect(t, !fd_acl_private(i32(fd)))
 testing.expect(t, !fd_acl_private(-1))
}

foreign import acl_test_libc "system:c"
foreign acl_test_libc {
 acl_init :: proc "c" (count: i32) -> rawptr ---
 acl_create_entry :: proc "c" (acl: ^rawptr, entry: ^rawptr) -> i32 ---
 acl_set_tag_type :: proc "c" (entry: rawptr, tag: i32) -> i32 ---
 acl_set_qualifier :: proc "c" (entry: rawptr, qualifier: rawptr) -> i32 ---
 acl_get_permset :: proc "c" (entry: rawptr, perms: ^rawptr) -> i32 ---
 acl_add_perm :: proc "c" (perms: rawptr, permission: i32) -> i32 ---
 acl_set_fd_np :: proc "c" (fd: i32, acl: rawptr, kind: i32) -> i32 ---
 mbr_uid_to_uuid :: proc "c" (uid: u32, uuid: ^[16]u8) -> i32 ---
}

@(test)
native_extended_acl_is_rejected :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','l','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 defer posix.close(fd)
 testing.expect(t, fd_acl_private(i32(fd)))
 acl := acl_init(1)
 testing.expect(t, acl != nil)
 if acl == nil {return}
 defer acl_free_native(acl)
 entry: rawptr
 if !testing.expect(t, acl_create_entry(&acl, &entry) == 0) {return}
 if !testing.expect(t, acl_set_tag_type(entry, 1) == 0) {return}
 uuid: [16]u8
 if !testing.expect(t, mbr_uid_to_uuid(u32(posix.getuid()), &uuid) == 0) {return}
 if !testing.expect(t, acl_set_qualifier(entry, &uuid) == 0) {return}
 perms: rawptr
 if !testing.expect(t, acl_get_permset(entry, &perms) == 0) {return}
 if !testing.expect(t, acl_add_perm(perms, 2) == 0) {return}
 if !testing.expect(t, acl_set_fd_np(i32(fd), acl, 0x100) == 0) {return}
 testing.expect(t, !fd_acl_private(i32(fd)))
}

@(private)
grant_extended_acl :: proc(fd: i32) -> bool {
	acl := acl_init(1)
	if acl == nil {return false}
	defer acl_free_native(acl)
	entry: rawptr
	if acl_create_entry(&acl, &entry) != 0 {return false}
	if acl_set_tag_type(entry, 1) != 0 {return false}
	uuid: [16]u8
	if mbr_uid_to_uuid(u32(posix.getuid()), &uuid) != 0 {return false}
	if acl_set_qualifier(entry, &uuid) != 0 {return false}
	perms: rawptr
	if acl_get_permset(entry, &perms) != 0 {return false}
	if acl_add_perm(perms, 2) != 0 {return false}
	return acl_set_fd_np(fd, acl, 0x100) == 0
}

// Public non-poisoning: an extended ACL on the journal (then the run
// directory) is a Policy rejection through inspect/append/rebuild, and the
// live owner stays usable once the ACL is removed. This covers
// named_binding_reason discriminating Policy from Ownership_Lost at the
// public boundary, not only the private fd_acl_private helper.
@(test)
public_extended_acl_rejected_as_policy_without_poisoning_owner :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, _, ok := coverage_root(t, &owner, &token, "acp")
	if !ok {return}
	defer close(&owner, token)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	created, stamp := create(&owner, token, h, binding, a)
	if !testing.expect(t, created.status.reason == .None) {return}
	journal := posix.openat(root, "0000000000000007/journal", {.RDWR})
	if !testing.expect(t, journal >= 0) {return}
	defer posix.close(journal)
	if !testing.expect(t, grant_extended_acl(i32(journal))) {return}
	testing.expect(t, !fd_acl_private(i32(journal)))
	// inspect: Policy, no poisoning, no summary.
	summary, inspected := inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected.reason == .Policy && summary == (Summary{}) && !owner.poisoned && owner.live)
	// append against the ACL'd journal: Policy, no poisoning, no successor.
	cmd := rs.Command{event = {op = .Reserve}}
	d := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, cmd, b)
	if !testing.expect(t, d.status == .Prepared) {return}
	denied, denied_stamp := append(&owner, token, stamp, a, binding, {now_ms = 1}, cmd, d.record, nil, nil, b)
	testing.expect(t, denied.status.reason == .Policy && denied_stamp == (Stamp{}) && !owner.poisoned)
	// rebuild: Policy, still no poisoning.
	head, _, rebuilt := rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .Policy && head == nil && !owner.poisoned && owner.live)
	// Remove the extended ACL by setting an empty ACL; the same live owner
	// then reads and appends normally, proving nothing was revoked.
	empty_acl := acl_init(0)
	if !testing.expect(t, empty_acl != nil) {return}
	defer acl_free_native(empty_acl)
	if !testing.expect(t, acl_set_fd_np(i32(journal), empty_acl, 0x100) == 0) {return}
	testing.expect(t, fd_acl_private(i32(journal)))
	summary, inspected = inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == 1 && summary.digest == stamp.digest)
	head2, stamp2, rebuilt2 := rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
	if !testing.expect(t, rebuilt2.reason == .None && head2 != nil && head2.revision == 1) {return}
	scratch := b if head2 == a else a
	recovered, rec_stamp := recover(&owner, token, stamp2, head2, binding, {now_ms = 1}, scratch)
	if !testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Idle) {return}
	_ = rec_stamp
	d2 := rs.prepare(head2, plan, h.identity, 1, {now_ms = 1}, cmd, scratch)
	if !testing.expect(t, d2.status == .Prepared) {return}
	saved, next := append(&owner, token, stamp2, head2, binding, {now_ms = 1}, cmd, d2.record, nil, nil, scratch)
	testing.expect(t, saved.status.reason == .None && next.revision == 2)
	// The same discrimination applies to the run directory entry.
	dirfd := posix.openat(root, "0000000000000007", {.DIRECTORY})
	if !testing.expect(t, dirfd >= 0) {return}
	defer posix.close(dirfd)
	if !testing.expect(t, grant_extended_acl(i32(dirfd))) {return}
	_, inspected_dir := inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected_dir.reason == .Policy && !owner.poisoned)
	testing.expect(t, acl_set_fd_np(i32(dirfd), empty_acl, 0x100) == 0)
	summary, inspected = inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == 2)
}
