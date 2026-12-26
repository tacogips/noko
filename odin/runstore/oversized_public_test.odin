#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

// An oversized selected journal must be rejected through the public
// inspect/rebuild entries (not only at the private open helper), must not
// poison the live owner, and must become readable again once the exact
// original bytes are restored.
@(test)
public_oversized_journal_rejected_without_poisoning :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, _, ok := coverage_root(t, &owner, &token, "ovp")
	if !ok {return}
	defer close(&owner, token)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	created, stamp := create(&owner, token, h, binding, a)
	if !testing.expect(t, created.status.reason == .None && stamp.revision == 1) {return}
	dir := posix.openat(root, "0000000000000007", {.DIRECTORY, .NOFOLLOW})
	if !testing.expect(t, dir >= 0) {return}
	defer posix.close(dir)
	journal := posix.openat(dir, "journal", {.RDWR, .NOFOLLOW})
	if !testing.expect(t, journal >= 0) {return}
	defer posix.close(journal)
	before, found := fd_metadata(i32(journal))
	if !testing.expect(t, found && before.size > 0 && before.size <= MAX_IMAGE_BYTES) {return}
	if !testing.expect(t, posix.ftruncate(journal, posix.off_t(MAX_IMAGE_BYTES + 1)) == .OK) {return}
	_, denied := inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, denied.reason == .Policy && !owner.poisoned)
	head, rstamp, rebuilt := rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .Policy && head == nil && rstamp == (Stamp{}) && !owner.poisoned)
	if !testing.expect(t, posix.ftruncate(journal, posix.off_t(before.size)) == .OK) {return}
	summary, inspected := inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == 1 && summary.digest == stamp.digest)
	head, rstamp, rebuilt = rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
	testing.expect(t, rebuilt.reason == .None && head != nil && head.revision == 1 && rstamp.revision == 1 && rstamp.digest == stamp.digest)
}
