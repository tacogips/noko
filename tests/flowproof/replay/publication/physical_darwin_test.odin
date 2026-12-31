package publication

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import intent "../../../../odin/connectors/gmailwrite/intent"
import gmailwrite "../../../../odin/connectors/gmailwrite"

@(test)
draft_publication_binds_physical_identity_and_approval_clock :: proc(t: ^testing.T) {
	a := context.allocator
	root := os.get_env("TMPDIR", a)
	defer delete(root, a)
	if !testing.expect(t, root != "") do return
	path, err := os.make_directory_temp(root, "gmail-flowproof-", a)
	if !testing.expect(t, err == nil) do return
	defer delete(path, a)
	defer testing.expect(t, os.remove_all(path) == nil)
	name, name_err := strings.clone_to_cstring(path, a)
	if !testing.expect(t, name_err == nil) do return
	defer delete(name, a)
	app := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, app >= 0) do return
	defer testing.expect(t, posix.close(app) == .OK)
	if !testing.expect(t, posix.fchmod(app, {.IRUSR, .IWUSR, .IXUSR}) == .OK) do return
	dir := intent.open_at(app, true)
	if !testing.expect(t, dir >= 0) do return
	defer testing.expect(t, posix.close(dir) == .OK)
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !testing.expect(t, intent.key_at(dir, true, &key)) do return
	mail :: `{"from":"sender@example.test","to":["reader@example.test"],"subject":"Review","text":"Synthetic"}`
	body, bad_mail := gmailwrite.prepare_reviewed(transmute([]u8)string(mail), a)
	if !testing.expect(t, bad_mail.problem == .None) do return
	defer delete(body, a)
	subject := intent.Subject{
		account = {0 = 'd'}, snapshot_id = {0 = 's'}, step = {0 = 'n'},
		snapshot_authority = {0 = 1}, login = {0 = 2}, sequence = 1, source = {0 = 3},
		instance = {0 = 4}, mail = ([32]u8)(intent.digest(transmute([]u8)string(mail))),
		store = {1, 2, 3, 4, 5, 6},
	}
	physical := intent.Physical{policy = {0 = 1}, device = 2, inode = 3, run = 101, step = 1, serial = 2}
	issued :: 1_800_000_000
	for offset, index in ([?]i64{-1, 0, 299, 300}) {
		id := intent.ID{0 = u8(index + 1)}
		plan, signed := intent.sign(id, subject, intent.storage_at(dir), body, issued, &key)
		if !testing.expect(t, signed && intent.save(dir, &plan, &key, body)) do return
		saved: intent.Plan
		if !testing.expect(t, intent.load(dir, id, &key, &saved) && saved == plan) do return
		allowed := offset == 0 || offset == 299
		testing.expect_value(t, intent.current(&saved, issued + offset), allowed)
		consumed := intent.consume(dir, &saved, &key, physical, body, issued + offset)
		if !testing.expect_value(t, consumed, allowed) do return
		if !consumed {
			_, state := intent.status(dir, &saved, &key, issued + offset)
			testing.expect_value(t, state, .Unavailable if offset < 0 else .Expired)
			testing.expect(t, intent.unused(dir, &saved))
			continue
		}
		if !testing.expect(t, intent.dispatch_matches(dir, &saved, &key, physical)) do return
		for i in 0 ..< 5 {
			substitute := physical
			switch i {
			case 0: substitute.serial += 1
			case 1: substitute.policy[0] += 1
			case 2: substitute.step += 1
			case 3: substitute.run += 1
			case 4: substitute.inode += 1
			}
			testing.expect(t, !intent.dispatch_matches(dir, &saved, &key, substitute))
			testing.expect(t, !intent.finish(dir, &saved, &key, substitute, .Created, "foreign-draft"))
		}
		_, unknown := intent.status(dir, &saved, &key, issued + 300)
		testing.expect_value(t, unknown, .Outcome_Unknown)
		if !testing.expect(t, intent.finish(dir, &saved, &key, physical, .Created, "offline-draft")) do return
		receipt, created := intent.status(dir, &saved, &key, issued + 300)
		testing.expect_value(t, created, .Created)
		if !testing.expect(t, int(receipt.length) <= len(receipt.id)) do return
		testing.expect_value(t, string(receipt.id[:int(receipt.length)]), "offline-draft")
	}
}
