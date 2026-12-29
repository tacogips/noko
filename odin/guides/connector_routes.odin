package guides

import spec "../connectors/googleservice/spec"

// Formats a pure family or operation help page into caller storage.
// On failure the caller receives no publishable bytes.
google_service_help :: proc(output: []u8, id := spec.ID.Invalid) -> (string, bool) {
	if id != .Invalid && spec.get(id).id == .Invalid {return "", false}
	used := 0
	for index in 0..<spec.COUNT {
		row := spec.at(index)
		if id != .Invalid && row.id != id {continue}
		if !help_append(output, &used, "noko connector google-service ", row.suffix, " --account NAME --grant ", row.grant) {
			return "", false
		}
		for field in spec.Field {
			if field in row.fields && !help_append(output, &used, " --", spec.field_name(field), " VALUE") {
				return "", false
			}
		}
		if row.mutation && !help_append(output, &used, " (--plan | --apply ID --confirm DIGEST)") {return "", false}
		if !help_append(output, &used, "\n  ", row.help, "\n") {return "", false}
		if row.mutation && !help_append(output, &used,
			"  Reconcile with ", "noko connector google-service ", row.suffix, " --account NAME --grant ", row.grant, " --status ID\n",
		) {return "", false}
	}
	return string(output[:used]), true
}

@(private = "file")
help_append :: proc(output: []u8, used: ^int, parts: ..string) -> bool {
	for part in parts {
		if len(part) > len(output) - used^ {return false}
		used^ += copy(output[used^:], part)
	}
	return true
}
