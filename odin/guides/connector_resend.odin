package guides

import spec "../connectors/resend/spec"

resend_help :: proc(output: []u8, id := spec.ID.Invalid) -> (string, bool) {
	used := 0
	if id == .Invalid && !resend_help_append(output, &used,
		"Resend uses private role-bound accounts. See docs/connectors/resend.md.\n\n",
		"noko connector resend auth login --account NAME --role reader|writer|verifier --subject TENANT --policy FILE\n",
		"  Optional: --key-file FILE, --env-name NAME or --use-store. Verifier login requires --key-file.\n",
		"  Download rights require --download-origin https://HOST.\n",
		"noko connector resend auth status --account NAME\n",
		"noko connector resend auth logout --account NAME\n\n") {return "", false}
	for index in 1..=spec.COUNT {
		row := spec.get(spec.ID(index))
		if id != .Invalid && id != row.id {continue}
		if !resend_help_append(output, &used, row.syntax, "\n  ", row.help, "\n") {return "", false}
		if row.role == .Writer && !resend_help_append(output, &used, "  Status: repeat account and grant with --status ID. ",
			"Optional lookup: --read-account NAME --read-grant emails.get.\n") {return "", false}
	}
	return string(output[:used]), used != 0
}

@(private = "file")
resend_help_append :: proc(output: []u8, used: ^int, parts: ..string) -> bool {
	for part in parts {
		if len(part) > len(output) - used^ {return false}
		used^ += copy(output[used^:], part)
	}
	return true
}
