#+test
package resend_execution

import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "../../../approot"
import "../spec"
import "../storage"

@(test)
resend_account_login_reopens_exact_policy :: proc(t: ^testing.T) {
	made, err := os.make_directory_temp("", "noko-resend-account-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(made)
	home, resolved := os.get_absolute_path(made, context.temp_allocator)
	if !testing.expect(t, resolved == nil) {return}
	fd, opened := approot.open(home, .App, true)
	if !testing.expect(t, opened == .Ready) {return}
	root, private := storage.private_dir(posix.FD(fd))
	closed := posix.close(posix.FD(fd))
	if !testing.expect(t, private && closed == .OK) {return}

	policy_path := fmt.tprintf("%s/.noko/nokoapp/policy.json", home)
	policy := fmt.tprintf(`{{"version":1,"owner":{{"uid":%d,"device":%d,"inode":%d}},` +
		`"family":"resend","account":"reader","subject":"tenant-a","role":"reader",` +
		`"origin":"https://api.resend.com","credentialKind":"api-key","operations":["domains.get"],` +
		`"targets":{{"domains":["example.com"],"domain_ids":["domain"]}},` +
		`"limits":{{"domains.get":{{"bytes":8192}}}}}}` + "\n", posix.geteuid(), root.device, root.inode)
	if !testing.expect(t, os.write_entire_file(policy_path, policy, {.Read_User, .Write_User}) == nil) {return}

	env := Environment{home = home}
	login := spec.Selection{mode = .Login, account = "reader", role = .Reader, subject = "tenant-a", policy = policy_path}
	created := account_command(&env, &login, "resend-account-fixture")
	defer reply_destroy(&created)
	if !testing.expect_value(t, created.status, Status.Ok) {return}

	status := spec.Selection{mode = .Account_Status, account = "reader"}
	active := account_command(&env, &status)
	defer reply_destroy(&active)
	testing.expect_value(t, active.status, Status.Ok)
	testing.expect_value(t, string(active.bytes), `{"state":"active","role":"reader","expires_at":0}`)

	replacement := login
	replacement.subject = "other-tenant"
	refused := account_command(&env, &replacement, "secondary-fixture")
	defer reply_destroy(&refused)
	testing.expect_value(t, refused.status, Status.Denied)

	status.mode = .Logout
	revoked := account_command(&env, &status)
	defer reply_destroy(&revoked)
	testing.expect_value(t, revoked.status, Status.Ok)
	status.mode = .Account_Status
	after := account_command(&env, &status)
	defer reply_destroy(&after)
	testing.expect_value(t, string(after.bytes), `{"state":"revoked","role":"reader","expires_at":0}`)

	login.use_store = true
	fallback := account_command(&env, &login)
	defer reply_destroy(&fallback)
	testing.expect_value(t, fallback.status, Status.Denied)
}

@(test)
resend_verifier_login_checks_full_key_before_store_open :: proc(t: ^testing.T) {
	made, err := os.make_directory_temp("", "noko-resend-verifier-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(made)
	home, resolved := os.get_absolute_path(made, context.temp_allocator)
	if !testing.expect(t, resolved == nil) {return}
	fd, opened := approot.open(home, .App, true)
	if !testing.expect(t, opened == .Ready) {return}
	root, private := storage.private_dir(posix.FD(fd))
	closed := posix.close(posix.FD(fd))
	if !testing.expect(t, private && closed == .OK) {return}

	policy_path := fmt.tprintf("%s/.noko/nokoapp/hook-policy.json", home)
	key_path := fmt.tprintf("%s/.noko/nokoapp/hook.key", home)
	store_path := fmt.tprintf("%s/.noko/nokoapp/credentials", home)
	policy := fmt.tprintf(`{{"version":1,"owner":{{"uid":%d,"device":%d,"inode":%d}},` +
		`"family":"resend","account":"hooks","subject":"tenant-a","role":"verifier",` +
		`"origin":"https://api.resend.com","credentialKind":"webhook-secret","operations":["webhooks.verify"],` +
		`"targets":{{"endpoint":"endpoint-a","writer_account":"writer"}},` +
		`"limits":{{"webhooks.verify":{{"bytes":8192}}}}}}`, posix.geteuid(), root.device, root.inode)
	if !testing.expect(t, os.write_entire_file(policy_path, policy, {.Read_User, .Write_User}) == nil) {return}

	env := Environment{home = home}
	login := spec.Selection{mode = .Login, account = "hooks", role = .Verifier, subject = "tenant-a",
		policy = policy_path, key_file = key_path}
	invalid_keys := [?]string{"whsec_!!!!", "whsec_QUJD!!!!", "whsec_QR==", "whsec_"}
	for invalid in invalid_keys {
		if !testing.expect(t, os.write_entire_file(key_path, invalid, {.Read_User, .Write_User}) == nil) {return}
		reply := account_command(&env, &login, "whsec_QQ==")
		defer reply_destroy(&reply)
		testing.expect_value(t, reply.status, Status.Denied)
		testing.expect_value(t, len(reply.bytes), 0)
		testing.expect(t, !os.exists(store_path))
	}

	if !testing.expect(t, os.write_entire_file(key_path, "whsec_QQ==\r\n", {.Read_User, .Write_User}) == nil) {return}
	accepted := account_command(&env, &login)
	defer reply_destroy(&accepted)
	if !testing.expect_value(t, accepted.status, Status.Ok) {return}

	status := spec.Selection{mode = .Account_Status, account = "hooks"}
	reopened := account_command(&env, &status)
	defer reply_destroy(&reopened)
	testing.expect_value(t, reopened.status, Status.Ok)
	testing.expect_value(t, string(reopened.bytes), `{"state":"active","role":"verifier","expires_at":0}`)
}
