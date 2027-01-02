#+test
package runhost

import "core:testing"
import "core:time"
import resend "../connectors/resend/execution"
import fpl "../flowplan"

@(test)
resend_freezes_file_grants :: proc(t: ^testing.T) {
	digest :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	view := fpl.Resend_View{version = 1, operation = .Emails_Send, account = "writer",
		input = "/private/mail.json", input_sha256 = digest}
	grant := Resend_Grant{
		operation = .Emails_Send, account = "writer", grant = "emails.send", read_grant = "/private/mail.json", paid = true,
	}
	args, hashes, accepted := resend_selection(view, grant, preview = true)
	testing.expect(t, accepted && args.mode == .Plan && hashes.input != {})
	grant.read_grant = "/private/other.json"
	_, _, accepted = resend_selection(view, grant, preview = true)
	testing.expect(t, !accepted)
	grant.read_grant = view.input
	grant.paid = false
	_, _, accepted = resend_selection(view, grant, preview = true)
	testing.expect(t, !accepted)
	grant.paid = true
	grant.grant = "emails.batch"
	_, _, accepted = resend_selection(view, grant, preview = true)
	testing.expect(t, !accepted)
}

@(test)
resend_requires_exact_download_and_webhook_grants :: proc(t: ^testing.T) {
	download := fpl.Resend_View{version = 1, operation = .Received_Download, account = "reader",
		target = "message", attachment = "part", output = "/private/download"}
	right := Resend_Grant{operation = download.operation, account = download.account,
		grant = "receiving.attachments.download", create_grant = download.output,
		read_grant = "receiving.attachments.get"}
	_, _, matched := resend_selection(download, right)
	testing.expect(t, matched)
	right.read_grant = "emails.attachments.get"
	_, _, matched = resend_selection(download, right)
	testing.expect(t, !matched)

	hash :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	hook := fpl.Resend_View{version = 1, operation = .Verify, account = "hooks",
		headers = "/private/headers", headers_sha256 = hash, body = "/private/body", body_sha256 = hash}
	right = {operation = .Verify, account = hook.account, grant = "webhooks.verify",
		headers_grant = hook.headers, body_grant = hook.body}
	_, _, matched = resend_selection(hook, right)
	testing.expect(t, matched)
	right.body_grant = hook.headers
	_, _, matched = resend_selection(hook, right)
	testing.expect(t, !matched)
}

@(test)
resend_worker_checks_active_before_inspecting_bindings :: proc(t: ^testing.T) {
	view := fpl.Resend_View{version = 1, operation = .Domains_Get, account = "reader", target = "domain"}
	right := Resend_Grant{operation = .Domains_Get, account = view.account, grant = "domains.get"}
	cancel: Native_Cancel
	sampled := false
	work := Resend_Work{cancel = &cancel, deadline = time.tick_add(time.tick_now(), time.Second),
		live_ctx = &sampled, active = proc(_: rawptr) -> bool {return false},
		live = proc(ctx: rawptr) -> bool {(^bool)(ctx)^ = true; return true}}
	env: resend.Environment
	out := [16]u8{0 = 0xaa}
	n, result := resend_work(&env, view, right, &work, out[:])
	testing.expect(t, n == 0 && result == .Stopped && !sampled && out[0] == 0xaa)
}
