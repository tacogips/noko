package anydoc

// The Office format of a complete 8 byte head and a leaf name, or Unknown. The pure layer
// only names the format; `detect` still refuses every ZIP and OLE head.
office_candidate :: proc(name: string, head: []u8) -> Format {
	if len(head) < DETECT_HEAD_BYTES {return .Unknown}
	zip := has_prefix(head, "PK\x03\x04")
	compound := has_prefix(head, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")
	if !zip && !compound {return .Unknown}
	dot := -1
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '.' {
			dot = i
			break
		}
	}
	if dot < 0 {return .Unknown}
	suffix := name[dot + 1:]
	Row :: struct {
		suffix:        string,
		zip, compound: Format,
	}
	@(static, rodata)
	rows := [?]Row {
		{"docx", .Docx, .Docx},
		{"docm", .Docx, .Docx},
		{"pptx", .Pptx, .Pptx},
		{"pptm", .Pptx, .Pptx},
		{"ppsx", .Pptx, .Pptx},
		{"ppsm", .Pptx, .Pptx},
		{"xlsx", .Excel, .Excel},
		{"xlsm", .Excel, .Excel},
		{"xls", .Excel, .Excel},
		{"odt", .Odt, .Unknown},
		{"ods", .Ods, .Unknown},
		{"odp", .Odp, .Unknown},
		{"doc", .Unknown, .Doc},
		{"ppt", .Unknown, .Ppt},
		{"pps", .Unknown, .Ppt},
		{"pot", .Unknown, .Ppt},
	}
	for row in rows {
		if len(row.suffix) != len(suffix) {continue}
		same := true
		for i in 0 ..< len(suffix) {
			c := suffix[i]
			if c >= 'A' && c <= 'Z' {c += 32}
			if c != row.suffix[i] {same = false}
		}
		if same {return row.zip if zip else row.compound}
	}
	return .Unknown
}
