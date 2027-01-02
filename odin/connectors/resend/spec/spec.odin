package resend_spec

FAMILY :: "resend"
VERSION :: 1
HOST :: "api.resend.com"
ORIGIN :: "https://" + HOST
MAX_BODY :: 8 * 1024 * 1024
MAX_JSON :: 16 * 1024 * 1024
MAX_HEADERS :: 64 * 1024
MAX_PAGES :: 100
MAX_LIMIT :: 100

Role :: enum u8 {Invalid, Reader, Writer, Verifier}
Kind :: enum u8 {Invalid, List, Get, Download, Send, Update, Verify}
ID :: enum u8 {
	Invalid,
	Domains_List,
	Domains_Get,
	Emails_List,
	Emails_Get,
	Receiving_List,
	Receiving_Get,
	Sent_List,
	Sent_Get,
	Sent_Download,
	Received_List,
	Received_Get,
	Received_Download,
	Emails_Send,
	Emails_Batch,
	Emails_Update,
	Verify,
}
Descriptor :: struct {
	id: ID,
	role: Role,
	kind: Kind,
	name, qualified, alias, syntax, help: string,
}

@(private, rodata)
rows := [ID]Descriptor{
	.Invalid = {},
	.Domains_List = {.Domains_List, .Reader, .List, "domains.list", "noko.connector.resend.domains.list", "domains list",
		"noko connector resend domains.list --account NAME --grant domains.list --limit N [--before CURSOR | --after CURSOR]", "List approved domains"},
	.Domains_Get = {.Domains_Get, .Reader, .Get, "domains.get", "noko.connector.resend.domains.get", "domains get",
		"noko connector resend domains.get --account NAME --grant domains.get --id ID", "Read an approved domain and its verification status"},
	.Emails_List = {.Emails_List, .Reader, .List, "emails.list", "noko.connector.resend.emails.list", "emails list",
		"noko connector resend emails.list --account NAME --grant emails.list --limit N [--before CURSOR | --after CURSOR]", "List sent emails"},
	.Emails_Get = {.Emails_Get, .Reader, .Get, "emails.get", "noko.connector.resend.emails.get", "emails get",
		"noko connector resend emails.get --account NAME --grant emails.get --id ID", "Read a sent email"},
	.Receiving_List = {.Receiving_List, .Reader, .List, "receiving.list", "noko.connector.resend.receiving.list", "receiving list",
		"noko connector resend receiving.list --account NAME --grant receiving.list --limit N [--before CURSOR | --after CURSOR]", "List received emails"},
	.Receiving_Get = {.Receiving_Get, .Reader, .Get, "receiving.get", "noko.connector.resend.receiving.get", "receiving get",
		"noko connector resend receiving.get --account NAME --grant receiving.get --id ID", "Read a received email"},
	.Sent_List = {.Sent_List, .Reader, .List, "emails.attachments.list", "noko.connector.resend.emails.attachments.list", "emails attachments list",
		"noko connector resend emails.attachments.list --account NAME --grant emails.attachments.list --email-id ID --limit N [--before CURSOR | --after CURSOR]", "List sent email attachments"},
	.Sent_Get = {.Sent_Get, .Reader, .Get, "emails.attachments.get", "noko.connector.resend.emails.attachments.get", "emails attachments get",
		"noko connector resend emails.attachments.get --account NAME --grant emails.attachments.get --email-id ID --attachment-id ID", "Read sent email attachments"},
	.Sent_Download = {.Sent_Download, .Reader, .Download, "emails.attachments.download", "noko.connector.resend.emails.attachments.download", "emails attachments download",
		"noko connector resend emails.attachments.download --account NAME --grant emails.attachments.download --email-id ID --attachment-id ID --read-grant emails.attachments.get --output FILE --create-grant FILE", "Download sent email attachments"},
	.Received_List = {.Received_List, .Reader, .List, "receiving.attachments.list", "noko.connector.resend.receiving.attachments.list", "receiving attachments list",
		"noko connector resend receiving.attachments.list --account NAME --grant receiving.attachments.list --email-id ID --limit N [--before CURSOR | --after CURSOR]", "List received email attachments"},
	.Received_Get = {.Received_Get, .Reader, .Get, "receiving.attachments.get", "noko.connector.resend.receiving.attachments.get", "receiving attachments get",
		"noko connector resend receiving.attachments.get --account NAME --grant receiving.attachments.get --email-id ID --attachment-id ID", "Read received email attachments"},
	.Received_Download = {.Received_Download, .Reader, .Download, "receiving.attachments.download", "noko.connector.resend.receiving.attachments.download", "receiving attachments download",
		"noko connector resend receiving.attachments.download --account NAME --grant receiving.attachments.download --email-id ID --attachment-id ID --read-grant receiving.attachments.get --output FILE --create-grant FILE", "Download received email attachments"},
	.Emails_Send = {.Emails_Send, .Writer, .Send, "emails.send", "noko.connector.resend.emails.send", "emails send",
		"noko connector resend emails.send --account NAME --grant emails.send --input FILE --read-grant FILE --paid-send [--idempotency-key KEY] (--plan | --apply ID --confirm DIGEST)", "Send one email"},
	.Emails_Batch = {.Emails_Batch, .Writer, .Send, "emails.batch", "noko.connector.resend.emails.batch", "emails batch",
		"noko connector resend emails.batch --account NAME --grant emails.batch --input FILE --read-grant FILE --paid-send [--idempotency-key KEY] (--plan | --apply ID --confirm DIGEST)", "Send a batch of emails"},
	.Emails_Update = {.Emails_Update, .Writer, .Update, "emails.update", "noko.connector.resend.emails.update", "emails update",
		"noko connector resend emails.update --account NAME --grant emails.update --id ID --input FILE --read-grant FILE --state-account NAME --state-grant emails.get [--idempotency-key KEY] (--plan | --apply ID --confirm DIGEST)", "Update a scheduled email"},
	.Verify = {.Verify, .Verifier, .Verify, "webhooks.verify", "noko.connector.resend.webhooks.verify", "webhooks verify",
		"noko connector resend webhooks.verify --account NAME --grant webhooks.verify --headers FILE --body FILE --headers-grant FILE --body-grant FILE", "Verify and record a delivery event"},
}
COUNT :: len(rows) - 1
get :: proc "contextless" (id: ID) -> Descriptor {
	if id <= .Invalid || int(id) > COUNT {return {}}
	return rows[id]
}
resolve :: proc "contextless" (name: string, aliases := false) -> ID {
	for row in rows {
		if row.id == .Invalid {continue}
		if name == row.name || aliases && name == row.alias {return row.id}
	}
	return .Invalid
}
role_name :: proc "contextless" (role: Role) -> string {
	switch role {
	case .Invalid: return ""
	case .Reader: return "reader"
	case .Writer: return "writer"
	case .Verifier: return "verifier"
	}
	return ""
}
attachment_metadata :: proc "contextless" (id: ID) -> ID {
	#partial switch id {
	case .Sent_Download: return .Sent_Get
	case .Received_Download: return .Received_Get
	case: return .Invalid
	}
}
