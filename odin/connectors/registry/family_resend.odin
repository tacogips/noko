package connector_registry

import spec "../resend/spec"

@(private = "file")
resend_hosts := [?]string{spec.HOST}

@(private = "file")
resend_ops := [?]Operation{
	{"domains.list", .Read, "reader"},
	{"domains.get", .Read, "reader"},
	{"emails.list", .Read, "reader"},
	{"emails.get", .Read, "reader"},
	{"receiving.list", .Read, "reader"},
	{"receiving.get", .Read, "reader"},
	{"emails.attachments.list", .Read, "reader"},
	{"emails.attachments.get", .Read, "reader"},
	{"emails.attachments.download", .Read, "reader"},
	{"receiving.attachments.list", .Read, "reader"},
	{"receiving.attachments.get", .Read, "reader"},
	{"receiving.attachments.download", .Read, "reader"},
	{"emails.send", .Send, "writer"},
	{"emails.batch", .Send, "writer"},
	{"emails.update", .Write, "writer"},
	{"webhooks.verify", .Read, "verifier"},
}
@(private = "file")
resend_family := Family {
	id = spec.FAMILY, title = "Resend", hosts = resend_hosts[:],
	credential_hosts = resend_hosts[:], credential_header = "Authorization",
	credential_prefix = "Bearer ", operations = resend_ops[:],
}

@(init, private = "file")
register_resend :: proc "contextless" () {
	add(&resend_family)
}

// The download origin is resolved only from a checked login policy. The API
// registry remains unchanged and cannot supply download credentials.
Resend_Download :: struct {
 operation, metadata: spec.ID,
 policy_origin: bool,
}

resend_anonymous_download :: proc "contextless" (id: spec.ID) -> (Resend_Download, bool) {
 metadata := spec.attachment_metadata(id)
 if metadata == .Invalid {return {}, false}
 return {id, metadata, true}, true
}
