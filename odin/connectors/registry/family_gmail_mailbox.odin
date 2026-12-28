// Gmail mailbox operations. Registry rows describe requests and convey no authority.
package connector_registry

@(private = "file")
MODIFY :: "https://www.googleapis.com/auth/gmail.modify"
@(private = "file")
FULL_MAIL :: "https://mail.google.com/"

@(private = "file")
gmail_mailbox_hosts := [?]string{"gmail.googleapis.com"}

@(private = "file")
gmail_mailbox_operations := [?]Operation {
	{"modify_message_labels", .Write, MODIFY},
	{"modify_thread_labels", .Write, MODIFY},
	{"batch_modify_message_labels", .Write, MODIFY},
	{"trash_message", .Write, MODIFY},
	{"untrash_message", .Write, MODIFY},
	{"trash_thread", .Write, MODIFY},
	{"untrash_thread", .Write, MODIFY},
	{"delete_message", .Delete, FULL_MAIL},
	{"delete_thread", .Delete, FULL_MAIL},
	{"batch_delete_messages", .Delete, FULL_MAIL},
	{"create_label", .Write, MODIFY},
	{"update_label", .Write, MODIFY},
	{"delete_label", .Delete, MODIFY},
}

@(private = "file")
gmail_mailbox := Family {
	id                = "gmail-mailbox",
	title             = "Gmail mailbox mutations",
	hosts             = gmail_mailbox_hosts[:],
	credential_hosts  = gmail_mailbox_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = gmail_mailbox_operations[:],
}

@(init, private = "file")
register_gmail_mailbox :: proc "contextless" () {
	add(&gmail_mailbox)
}
