package guides

import spec "../connectors/documentocr/spec"

documentocr_help :: proc(output: []u8, id := spec.ID.Invalid) -> (string, bool) {
	used := 0
	if !ocr_help_append(output, &used,
		"Google Document OCR\n\n",
		"Use a bound Google role with an owner policy and the exact canonical operation grant.\n",
		"Paid processing needs --allow-paid on preview and apply. Batch uses separate OCR and Storage readers.\n",
		"API versions are v1 (default) and v1beta3. Dataset operations require v1beta3.\n\n",
	) {return "", false}
	for i in 0..<spec.COUNT {
		row := spec.at(i)
		if id != .Invalid && id != row.id {continue}
		version := " [--version VERSION]" if !row.only_beta else " --version v1beta3"
		if !ocr_help_append(output, &used, "noko connector ", spec.FAMILY, " ", row.operation,
			" --account NAME --grant ", row.operation, version, row.syntax, "\n") {return "", false}
		if row.role != .Reader &&
		   !ocr_help_append(output, &used, "  Reopen with the same account, version and grant and --status ID.\n") {return "", false}
	}
	if id == .Invalid &&
	   !ocr_help_append(output, &used, "\nnoko connector google-document-ocr discovery [--version VERSION]\n") {return "", false}
	return string(output[:used]), true
}

@(private = "file")
ocr_help_append :: proc(output: []u8, used: ^int, parts: ..string) -> bool {
	for part in parts {
		if len(part) > len(output) - used^ {return false}
		used^ += copy(output[used^:], part)
	}
	return true
}
