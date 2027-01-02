#+test
package runhost

import "core:testing"
import fp "../flowplan"

@(test)
native_productivity_selectors_require_exact_family_and_rights :: proc(t: ^testing.T) {
	prefix := []string{"--store", "/private/store", "--run-id", "3", "--authorize-launch"}
	for row in ([]struct {tail: []string, op: fp.Native_Op}{
		{{"--connector-grant", "docs.document_get@reader"}, .Docs},
		{{"--connector-grant", "sheets.values_get@reader"}, .Sheets},
		{{"--connector-grant", "drive.files_export@reader", "--connector-create-grant", "/private/out.pdf"}, .Drive},
		{{"--connector-grant", "calendar.calendars@reader"}, .Calendar},
		{{"--connector-grant", "gmail.digest@reader", "--connector-store-read"}, .Gmail_Action},
		{{"--connector-grant", "gmail.send_message@sender", "--allow-send",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Gmail_Action},
		{{"--connector-grant", "gmail.trash_message@threads", "--allow-modify", "--connector-target", "M",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Gmail_Action},
		{{"--connector-grant", "gmail.delete_message@threads", "--allow-delete", "--connector-target", "M",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Gmail_Action},
		{{"--connector-grant", "gmail.create_label@threads", "--allow-labels", "--connector-target", "Label",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Gmail_Action},
		{{"--connector-grant", "gmail.import_message@box", "--allow-import",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Gmail_Action},
		{{"--connector-grant", "gmail.insert_message@box", "--allow-insert",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Gmail_Action},
		{{"--connector-grant", "docs.values_get@reader"}, .Invalid},
		{{"--connector-grant", "docs.document_get@reader@other"}, .Invalid},
		{{"--connector-grant", "sheets.values_get@"}, .Invalid},
		{{"--connector-grant", "calendar.calendars@reader", "--connector-target", "primary"}, .Invalid},
		{{"--connector-grant", "calendar.calendars@reader", "--connector-read-grant", "/private/in"}, .Invalid},
		{{"--connector-grant", "drive.files_export@reader", "--connector-create-grant", "/private/out",
		  "--connector-overwrite-grant", ""}, .Invalid},
		{{"--connector-grant", "gmail.digest@reader"}, .Invalid},
		{{"--connector-grant", "gmail.digest@reader", "--connector-store-read", "--connector-store-read"}, .Invalid},
		{{"--connector-grant", "gmail.collect@reader", "--connector-store-read"}, .Invalid},
		{{"--connector-grant", "gmail.send@sender", "--allow-send"}, .Invalid},
		{{"--connector-grant", "gmail.send_message@sender", "--allow-send", "--allow-send",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Invalid},
		{{"--connector-grant", "gmail.trash_message@threads", "--allow-delete", "--connector-target", "M",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Invalid},
		{{"--connector-grant", "gmail.trash_message@threads", "--allow-modify", "--allow-delete", "--connector-target", "M",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Invalid},
		{{"--connector-grant", "gmail.delete_message@threads", "--allow-delete",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Invalid},
		{{"--connector-grant", "gmail.insert_message@box", "--allow-import",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Invalid},
		{{"--connector-grant", "gmail.digest@reader", "--connector-store-read", "--public-page", "example.org"}, .Invalid},
		{{"--allow-send"}, .Invalid},
		{{"--connector-store-read"}, .Invalid},
	}) {
		args: [32]string
		n := copy(args[:], prefix)
		n += copy(args[n:], row.tail)
		req, parsed := parse("resume", args[:n])
		if !testing.expectf(t, (parsed == .Ok) == (row.op != .Invalid), "resume selectors %v parsed as %v", row.tail, parsed) ||
		   parsed != .Ok {continue}
		grant, ok := native_selectors(req.native)
		if !testing.expect(t, ok && native_service_only(&grant)) {continue}
		op: fp.Native_Op
		#partial switch g in grant.service {
		case Docs_Grant:
			op = .Docs
			testing.expect(t, g.operation == fp.docs_operation("docs.document_get") && !g.has_read)
		case Sheets_Grant:
			op = .Sheets
			testing.expect(t, g.operation == fp.sheets_operation("sheets.values_get") && !g.has_read)
		case Drive_Grant:
			op = .Drive
			testing.expect(t, g.operation == fp.drive_operation("drive.files_export") && g.has_create &&
				g.create_grant == "/private/out.pdf" && !g.has_read && !g.has_overwrite)
		case Calendar_Grant:
			op = .Calendar
			testing.expect(t, g.operation == fp.calendar_operation("calendar.calendars") && g.apply == "" && g.confirm == "")
		case Gmail_Action_Grant:
			op = .Gmail_Action
			name := row.tail[1][:len(row.tail[1]) - len(g.account) - 1]
			testing.expect(t, g.operation == fp.gmail_action_operation(name) && !g.has_create && !g.has_reader)
			testing.expect(t, g.store_read == (name == "gmail.digest") && g.allowance == productivity_allowance_option(row.tail[2]))
			testing.expect(t, g.has_target == (name == "gmail.trash_message" || name == "gmail.delete_message" || name == "gmail.create_label"))
		}
		testing.expect_value(t, op, row.op)
	}
}
