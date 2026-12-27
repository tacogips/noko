#+test
package serviceclient

import "core:mem"
import "core:sys/posix"
import "core:testing"

@(test)
index_rename_decides_pending_session_recovery :: proc(t: ^testing.T) {
	path: [posix.PATH_MAX + 1]u8
	parent := posix.realpath(".raven", raw_data(path[:]))
	if !testing.expect(t, parent != nil) {return}
	suffix :: "/client-profile.XXXXXXXX"
	length := len(string(parent))
	if !testing.expect(t, length + len(suffix) < len(path)) {return}
	length += copy(path[length:], suffix)
	if !testing.expect(t, posix.mkdtemp(raw_data(path[:])) != nil) {return}
	defer testing.expect(t, posix.rmdir(cstring(&path[0])) == .OK)
	root := string(path[:length])

	p: Profile
	first := load_profile(&p, root, true)
	defer {
		if p.dir < 0 {p.dir = open_profile_dir(root)}
		if p.dir >= 0 {
			for name in ([]cstring{LOCK_FILE, KEY_FILE, INDEX_FILE, STAGE_FILE, PENDING_FILE,
			                         "session-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}) {
				posix.unlinkat(p.dir, name, {})
			}
			posix.unlinkat(p.dir, "occupied", {.REMOVEDIR})
		}
		testing.expect_value(t, close_profile(&p, .None), Error.None)
	}
	if !testing.expect(t, first == .None) {return}
	p.key[0] = 9
	p.view.version, p.view.profile, p.view.lock = VERSION, p.id, p.lock_id
	p.view.incarnation[0] = 1
	_, key_err := replace_private(p.dir, KEY_FILE, p.key[:])
	if !testing.expect(t, key_err == .None && save_profile(&p) == .None) {return}

	reference: Identifier
	copy(reference[:], "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	filename := session_file(reference)
	slot := cstring(&filename[0])
	secret := [4]u8{'t', 'e', 's', 't'}
	absent_but_staged := mark_pending(&p, reference)
	_, staged := replace_private(p.dir, slot, secret[:])
	if !testing.expect(t, absent_but_staged == .None && staged == .None) {return}
	if !testing.expect(t, close_profile(&p, .None) == .None && load_profile(&p, root, false) == .None) {return}
	testing.expect_value(t, recover_pending(&p), Error.None)
	_, retired := read_private(p.dir, slot, nil)
	testing.expect(t, retired == .None && absent(p.dir, PENDING_FILE))

	// Recreate the test slot to represent an independent commit with the
	// index already renamed. Recovery must keep the referenced credential.
	if !testing.expect(t, mark_pending(&p, reference) == .None) {return}
	slot_id, staged_again := replace_private(p.dir, slot, secret[:])
	if !testing.expect(t, staged_again == .None) {return}
	b := &p.view.bindings[0]
	b.nonce[0], b.session = 7, slot_id
	b.delivery = File_ID{inode = 9}
	b.direct = {port = 9876, generation = 2, run = 7, instance = reference, reference = reference}
	b.auth_port = 9877
	b.service, b.auth = {pid = 1, start_sec = 1}, {pid = 2, start_sec = 1}
	p.view.revision, p.view.count = 1, 1
	if !testing.expect(t, save_profile(&p) == .None && close_profile(&p, .None) == .None &&
		load_profile(&p, root, false) == .None) {return}
	testing.expect_value(t, recover_pending(&p), Error.None)
	readback: [4]u8
	id, err := read_private(p.dir, slot, readback[:])
	testing.expect(t, err == .None && id == slot_id && readback == secret)

	// Force an actual rename failure after writing and syncing the stage.
	if !testing.expect(t, posix.mkdirat(p.dir, "occupied", {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	_, bad := replace_private(p.dir, "occupied", mem.ptr_to_bytes(&secret))
	testing.expect_value(t, bad, Error.Unsafe)
	testing.expect(t, absent(p.dir, STAGE_FILE) && absent(p.dir, PENDING_FILE))
	index: Index
	_, index_err := read_private(p.dir, INDEX_FILE, mem.ptr_to_bytes(&index))
	testing.expect(t, index_err == .None && index.view.revision == 1 && index.view.bindings[0].session == slot_id)
}
