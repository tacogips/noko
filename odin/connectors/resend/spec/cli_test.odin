#+test

package resend_spec

import "core:testing"

@(test)
resend_argv_is_canonical_and_closed :: proc(t: ^testing.T) {
	selection, ok := parse({"receiving", "attachments", "download", "--account", "work", "--grant",
		"receiving.attachments.download", "--email-id", "mail", "--attachment-id", "att", "--read-grant",
		"receiving.attachments.get", "--output", "/private/file", "--create-grant", "/private/file"})
	testing.expect(t, ok && operation_valid(&selection))
	testing.expect(t, selection.id == .Received_Download && selection.grant == "receiving.attachments.download")
	selection.read_grant = "emails.attachments.get"
	testing.expect(t, !operation_valid(&selection))
	_, ok = parse({"emails", "get", "--account", "work", "--id", "mail", "--grant", "emails get"})
	testing.expect(t, !ok)
	_, ok = parse({"emails.send", "--account", "work", "--grant", "emails.send", "--plan",
                 "--input", "/private/mail", "--read-grant", "/private/mail"})
	testing.expect(t, !ok)
	_, ok = parse({"emails.list", "--account", "work", "--grant", "emails.list", "--limit", "101"})
	testing.expect(t, !ok)
	_, ok = parse({"emails.get", "--account", "work", "--grant", "emails.get", "--id", "first", "--id", "second"})
	testing.expect(t, !ok)
	_, ok = parse({"emails.delete", "--account", "work", "--grant", "emails.delete", "--id", "mail"})
	testing.expect(t, !ok)
}
