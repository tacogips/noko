#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import secret "../../connectors/secret"
import fp "../../flowplan"
import rh "../../runhost"

@(test)
gmail_workflow_lease_binds_the_first_login_and_current_generation :: proc(t: ^testing.T) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if !testing.expect(t, base != "", "provide a private TMPDIR") {return}
	made, mkdir_err := os.make_directory_temp(base, "gmail-workflow-*", context.temp_allocator)
	if !testing.expect(t, mkdir_err == nil) {return}
	defer testing.expect(t, os.remove_all(made) == nil)
	native, clone_err := strings.clone_to_cstring(made, context.temp_allocator)
	if !testing.expect(t, clone_err == nil) {return}
	resolved: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, posix.realpath(native, raw_data(resolved[:])) != nil) {return}
	home := string(cstring(&resolved[0]))
	app, created := approot.open(home, .App, true)
	if !testing.expect(t, created == .Ready) {return}
	if !testing.expect(t, posix.close(posix.FD(app)) == .OK) {return}
	app_path: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, app_path[:])
	if !testing.expect(t, located) {return}
	root, join_err := strings.concatenate({path, "/credentials"}, context.temp_allocator)
	if !testing.expect(t, join_err == nil) {return}
	store, opened := auth.open(root, true)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)

	token, ok := secret.make_secret("synthetic-workflow-access")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&token)
	signed := auth.Grant{access = token, scopes = rh.GMAIL_READER_SCOPE, expires_at = gmail_workflow_now(nil) + 600}
	_, st := auth.put(&store, google.SERVICE, "reader", signed)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	view := fp.Gmail_View{version = 1, operation = .Gmail_Collect, account = "reader", query = "in:inbox", first = 2}
	binding, known := gmail_workflow_binding_at(home, view.operation, view)
	if !testing.expect(t, known && binding.login != {}) {return}

	cancel: rh.Native_Cancel
	work := rh.Native_Gmail_Work{
		view = view, binding = binding, deadline = time.tick_add(time.tick_now(), 30 * time.Second),
		cancel = &cancel, live = proc(_: rawptr) -> bool {return true}, active = proc(_: rawptr) -> bool {return true},
	}
	// No OAuth client. A fresh lease is entirely local.
	lease, acquired := gmail_workflow_lease_at(home, &work, nil)
	defer auth.lease_destroy(&lease)
	if !testing.expect_value(t, acquired, auth.Status.Ok) {return}
	testing.expect(t, gmail_workflow_lease_live_at(home, &work, &lease))
	lease.generation += 1
	testing.expect(t, !gmail_workflow_lease_live_at(home, &work, &lease))
	lease.generation -= 1

	// Replace this sign-in under the same account and scopes. Even before the
	// first lease of another worker, the admitted binding is still the old login.
	_, st = auth.put(&store, google.SERVICE, "reader", signed)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	testing.expect(t, !gmail_workflow_lease_live_at(home, &work, &lease))
	replaced, replacement_status := gmail_workflow_lease_at(home, &work, nil)
	defer auth.lease_destroy(&replaced)
	testing.expect(t, replacement_status == .Conflict && replaced == {})

	signed.scopes = rh.GMAIL_COMPOSE_SCOPE + " " + rh.GMAIL_READER_SCOPE
	_, st = auth.put(&store, google.SERVICE, "reader", signed)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	_, known = gmail_workflow_binding_at(home, view.operation, view)
	testing.expect(t, !known, "compose scope must never substitute for the exact read grant")
	view.operation, view.query, view.first = .Gmail_Draft_Create, "", 0
	view.mail_sha256 = "abababababababababababababababababababababababababababababababab"
	_, known = gmail_workflow_binding_at(home, view.operation, view)
	testing.expect(t, known, "the exact draft scope set is admissible")

	signed.expires_at = 0
	_, st = auth.put(&store, google.SERVICE, "reader", signed)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	_, known = gmail_workflow_binding_at(home, view.operation, view)
	testing.expect(t, !known, "an unexpiring fixture token should be refused")
}
