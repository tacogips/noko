package operator

import spec "../connectors/resend/spec"

@(private)
RESEND_COUNT :: spec.COUNT

@(private)
resend_at :: proc "contextless" (index: int) -> (Entry, bool) {
	if index < 0 || index >= RESEND_COUNT {return {}, false}
	row := spec.get(spec.ID(index+1))
	effect: type_of(Entry{}.effect) = {.Reads_Store, .Network}
	detail, condition := "reads approved Resend resources", "current Resend reader account and exact operation grant"
	limit := "30 seconds, 8 MiB per response, 100 pages and 16 MiB maximum aggregate"
	switch row.role {
	case .Reader:
		if row.kind == .Download {
			effect += {.Writes_Store}
			detail = "reads attachment metadata, streams anonymous bytes and publishes one exclusively created file"
			condition = "current Resend reader with exact download and metadata grants, pinned origin and exact local create grant"
		}
	case .Writer:
		effect += {.Reads_Local, .Writes_Store}
		detail = "stores an approval and sends at most one confirmed request"
		condition = "current Resend writer account, exact operation and local read grants, and explicit paid-send approval"
		if row.kind == .Update {
			condition = "current Resend writer account, exact operation and local read grants, and a distinct state reader with emails.get"
		}
		limit = "300-second approval, 100 emails and 50 recipients per email maximum"
	case .Verifier:
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}
		detail = "verifies a local signed delivery and records its event ID"
		condition = "current Resend verifier account, exact verify operation and local header and body read grants"
		limit = "64 KiB headers, 8 MiB body and 300-second clock skew"
	case .Invalid: return {}, false
	}
	return {
		op = .Connector, id = row.qualified, group = .Connector, label = row.help, syntax = row.syntax,
		example = resend_examples[row.id], effect = effect, effect_in = detail, grant = .Connector_Operation,
		grant_text = row.name, condition = condition, offline = "noko connector resend --help --operations",
		limit = limit, result = .Json,
	}, true
}


@(private, rodata)
resend_examples := #partial [spec.ID]string{
	.Domains_List = "noko connector resend domains.list --account reader --grant domains.list --limit 20",
	.Domains_Get = "noko connector resend domains.get --account reader --grant domains.get --id domain-id",
	.Emails_List = "noko connector resend emails.list --account reader --grant emails.list --limit 20",
	.Emails_Get = "noko connector resend emails.get --account reader --grant emails.get --id sent-id",
	.Receiving_List = "noko connector resend receiving.list --account reader --grant receiving.list --limit 20",
	.Receiving_Get = "noko connector resend receiving.get --account reader --grant receiving.get --id received-id",
	.Sent_List = "noko connector resend emails.attachments.list --account reader --grant emails.attachments.list --email-id sent-id",
	.Sent_Get = "noko connector resend emails.attachments.get --account reader --grant emails.attachments.get --email-id sent-id --attachment-id attachment-id",
	.Sent_Download = "noko connector resend emails.attachments.download --account reader --grant emails.attachments.download --email-id sent-id --attachment-id attachment-id --read-grant emails.attachments.get --output /private/mail.bin --create-grant /private/mail.bin",
	.Received_List = "noko connector resend receiving.attachments.list --account reader --grant receiving.attachments.list --email-id received-id",
	.Received_Get = "noko connector resend receiving.attachments.get --account reader --grant receiving.attachments.get --email-id received-id --attachment-id attachment-id",
	.Received_Download = "noko connector resend receiving.attachments.download --account reader --grant receiving.attachments.download --email-id received-id --attachment-id attachment-id --read-grant receiving.attachments.get --output /private/mail.bin --create-grant /private/mail.bin",
	.Emails_Send = "noko connector resend emails.send --account writer --grant emails.send --input /private/mail.json --read-grant /private/mail.json --paid-send --plan",
	.Emails_Batch = "noko connector resend emails.batch --account writer --grant emails.batch --input /private/batch.json --read-grant /private/batch.json --paid-send --plan",
	.Emails_Update = "noko connector resend emails.update --account writer --grant emails.update --id sent-id --input /private/update.json --read-grant /private/update.json --state-account reader --state-grant emails.get --plan",
	.Verify = "noko connector resend webhooks.verify --account hooks --grant webhooks.verify --headers /private/headers --headers-grant /private/headers --body /private/body --body-grant /private/body",
}
