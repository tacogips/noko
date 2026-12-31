package runhost

import "core:testing"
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
