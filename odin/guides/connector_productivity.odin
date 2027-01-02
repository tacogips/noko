package guides

import "core:slice"

Productivity_Help_Request :: enum u8 {Pass, List, Operation, Usage}

// Recognize the additive selectors without reserving direct family or operation help.
productivity_help_request :: proc(args: []string) -> Productivity_Help_Request {
	if len(args) < 2 || !slice.contains(args[1:], "--help") {return .Pass}
	switch args[0] {
	case "docs", "sheets", "drive", "calendar", "gmail":
	case: return .Pass
	}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {return .List}
	if len(args) == 4 && args[2] == "--help" && args[3] == "--operation" {return .Operation}
	if slice.contains(args[1:], "--operations") || slice.contains(args[1:], "--operation") {return .Usage}
	return .Pass
}

Productivity_Help_Status :: enum u8 {Unknown, Ready, No_Space}

PRODUCTIVITY_HELP_CAP :: 32768

@(private)
Saved_Help_Row :: struct {
	operation, role, effect, fields, rights, example: string,
}

@(private)
saved_help_rows :: proc(family: string) -> []Saved_Help_Row {
	switch family {
	case "docs": return DOCS_HELP[:]
	case "sheets": return SHEETS_HELP[:]
	case "drive": return DRIVE_HELP[:]
	case "calendar": return CALENDAR_HELP[:]
	case "gmail": return GMAIL_HELP[:]
	}
	return nil
}

// Output borrows storage. The empty operation selects all rows in family order.
// A short buffer yields no publishable text.
productivity_help :: proc(storage: []u8, family, operation: string) -> (string, Productivity_Help_Status) {
	rows := saved_help_rows(family)
	writer := Writer{buf = storage}
	for row in rows {
		if operation != "" && row.operation != operation {continue}
		put(&writer, "  noko.connector.")
		put(&writer, family)
		put(&writer, ".")
		put(&writer, row.operation)
		put(&writer, "  Saved workflow operation\n    role:    ")
		put(&writer, family)
		put(&writer, ":")
		put(&writer, row.role)
		put(&writer, "\n    effect:  ")
		put(&writer, row.effect)
		put(&writer, "\n    fields:  ")
		put(&writer, row.fields)
		put(&writer, "\n    grant:   --connector-grant ")
		put(&writer, family)
		put(&writer, ".")
		put(&writer, row.operation)
		put(&writer, "@fixture\n")
		if row.rights != "" {
			put(&writer, "    rights:  ")
			put(&writer, row.rights)
			put(&writer, "\n")
		}
		put(&writer, "    example: {\"op\":\"")
		put(&writer, family)
		put(&writer, ".")
		put(&writer, row.operation)
		put(&writer, "\",\"account\":\"fixture\",")
		switch {
		case family == "gmail" && (row.operation == "collect" || row.operation == "resume" ||
		                            row.operation == "draft_create"):
			put(&writer, row.example)
		case:
			put(&writer, "\"version\":1,\"operands\":{")
			put(&writer, row.example)
			put(&writer, "}")
		}
		put(&writer, "}\n\n")
	}
	if writer.total == 0 {return "", .Unknown}
	if text, fits := finish(&writer); fits {return text, .Ready}
	return "", .No_Space
}
