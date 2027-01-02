#+test
package runhost

import "core:testing"
import fp "../flowplan"

@(private)
SERVICE_TEST_ID :: "0123456789abcdef0123456789abcdef"
@(private)
SERVICE_TEST_CONFIRM :: SERVICE_TEST_ID + SERVICE_TEST_ID

@(test)
native_service_grants_select_only_exact_roles_and_rights :: proc(t: ^testing.T) {
	prefix := []string{"--store", "/private/store", "--run-id", "3", "--authorize-launch", "--connector-grant"}
	for row in ([]struct{tail: []string, op: fp.Native_Op, allowed: bool}{
		{{"wrike.attachments.download@reader", "--connector-create-grant", "/private/file"}, .Wrike, true},
		{{"wrike.attachments.download@reader"}, .Wrike, false},
		{{"wrike.tasks.get@reader", "--connector-confirm", SERVICE_TEST_CONFIRM}, .Wrike, false},
		{{"wrike.tasks.get@reader@foreign"}, .Wrike, false},
		{{"wrike.Tasks.get@reader"}, .Wrike, false},
		{{"wrike.tasks.create@writer", "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM,
		  "--connector-reader-account", "reader", "--connector-reader-grant", "tasks.list"}, .Wrike, true},
		{{"wrike.tasks.create@writer", "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM,
		  "--connector-reader-account", "reader", "--connector-reader-grant", "tasks.get"}, .Wrike, false},
		{{"resend.emails.send@writer", "--connector-read-grant", "/private/mail.json", "--connector-paid-send",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Resend, true},
		{{"resend.emails.send@writer", "--connector-read-grant", "/private/mail.json",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Resend, false},
		{{"resend.emails.send@writer", "--connector-read-grant", "/private/mail.json", "--connector-paid-send", "--connector-paid-send",
		  "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}, .Resend, false},
		{{"resend.emails.attachments.download@reader", "--connector-read-grant", "receiving.attachments.get",
		  "--connector-create-grant", "/private/file"}, .Resend, false},
		{{"resend.webhooks.verify@hook", "--connector-headers-grant", "/private/a", "--connector-body-grant", "/private/b"},
		  .Resend, true},
		{{"resend.webhooks.verify@hook", "--connector-headers-grant", "/private/a", "--connector-body-grant", "/private/a"},
		  .Resend, false},
		{{"google-document-ocr.projects.locations.processors.dataset.listDocuments@_reader", "--connector-version", "v1beta3"},
		  .DocumentOCR, true},
		{{"google-document-ocr.projects.locations.processors.dataset.listDocuments@reader"}, .DocumentOCR, false},
		{{"google-document-ocr.documentai.projects.locations.processors.list@reader"}, .DocumentOCR, false},
		{{"google-document-ocr.projects.locations.processors.list@reader", "--connector-version", ""}, .DocumentOCR, false},
		{{"google-document-ocr.projects.locations.processors.list@reader", "--allow-paid"}, .DocumentOCR, false},
		{{"google-document-ocr.projects.locations.processors.batchProcess@writer", "--connector-apply", SERVICE_TEST_ID,
		  "--connector-confirm", SERVICE_TEST_CONFIRM, "--allow-paid", "--ocr-reader", "reader", "--reader-grant",
		  "projects.locations.operations.get", "--storage-account", "storage", "--storage-grant", "objects.list",
		  "--storage-grant", "buckets.get", "--storage-grant", "objects.get"}, .DocumentOCR, true},
		{{"google-document-ocr.projects.locations.processors.batchProcess@writer", "--connector-apply", SERVICE_TEST_ID,
		  "--connector-confirm", SERVICE_TEST_CONFIRM, "--allow-paid", "--ocr-reader", "reader", "--reader-grant",
		  "projects.locations.operations.get", "--storage-account", "storage", "--storage-grant", "objects.list",
		  "--storage-grant", "buckets.get", "--storage-grant", "buckets.get"}, .DocumentOCR, false},
		{{"resend.emails.get@reader", "--connector-grant", "wrike.tasks.get@reader"}, .Resend, false},
		{{"resend.emails.get@reader", "--public-page", "example.org"}, .Resend, false},
		{{"gmail.collect@reader", "--connector-read-grant", "/private/file"}, .Gmail_Collect, false},
		{{"google-service.projects.list@reader", "--connector-version", "v1"}, .Google_Service, false},
	}) {
		args: [32]string
		n := copy(args[:], prefix)
		n += copy(args[n:], row.tail)
		req, parsed := parse("resume", args[:n])
		if !testing.expectf(t, (parsed == .Ok) == row.allowed, "selector %q parsed as %v", row.tail[0], parsed) {continue}
		if !row.allowed {continue}
		grant, ok := native_selectors(req.native)
		testing.expect(t, ok && grant.service != nil && !native_host_allowed(&grant, "example.org"))
		switch g in grant.service {
		case Native_Wrike_Grant: testing.expect(t, row.op == .Wrike)
		case Resend_Grant: testing.expect(t, row.op == .Resend)
		case DocumentOCR_Grant:
			testing.expect(t, row.op == .DocumentOCR)
			if g.storage_account != "" {testing.expect(t, g.storage_grants == OCR_STORAGE_GRANTS)}
		case Docs_Grant, Sheets_Grant, Drive_Grant, Calendar_Grant,
		     Gmail_Action_Grant, X_Grant, YouTube_Grant, Thread_Grant,
		     Instagram_Grant, TikTok_Business_Grant, Google_Marketing_Grant, Google_Analytics_Grant,
		     Meta_Marketing_Grant:
			testing.expect(t, false, "unexpected native grant family")
		case: testing.expect(t, false, "unexpected native grant family")
		}
	}
}
