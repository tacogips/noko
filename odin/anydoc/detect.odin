package anydoc

// Classify by leading signature, then by an ASCII case-insensitive suffix of the leaf
// name. A ZIP or OLE signature is a refusal, never plaintext. An unlisted suffix is
// Unsupported: there is no plaintext fallback. Detection promises no parse success.
detect :: proc(name: string, head: []u8) -> (Format, Failure) {
	if has_prefix(head, "%PDF-") {return .Pdf, .None}
	if has_prefix(head, "{\\rtf") {return .Rtf, .None}
	if has_prefix(head, "PK\x03\x04") || has_prefix(head, "PK\x05\x06") || has_prefix(head, "PK\x07\x08") {
		return .Unknown, .Unsupported
	}
	if len(head) >= 8 && has_prefix(head, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1") {
		return .Unknown, .Unsupported
	}
	dot := -1
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '.' {
			dot = i
			break
		}
	}
	if dot < 0 || dot == len(name) - 1 {return .Unknown, .Unsupported}
	switch lower_ext(name[dot + 1:]) {
	case "csv":
		return .Csv, .None
	case "txt":
		return .Text, .None
	case "md", "markdown":
		return .Markdown, .None
	case "rtf":
		return .Rtf, .None
	case "pdf":
		return .Pdf, .None
	}
	return .Unknown, .Unsupported
}

// A conversion requires the magic for RTF and PDF; a suffix alone is Malformed content.
magic_matches :: proc(f: Format, input: []u8) -> bool {
	switch f {
	case .Pdf:
		return has_prefix(input, "%PDF-")
	case .Rtf:
		return has_prefix(input, "{\\rtf1")
	case .Csv, .Text, .Markdown:
		return true
	case .Epub, .Unknown, .Doc, .Docx, .Ppt, .Pptx, .Excel, .Odt, .Ods, .Odp:
		return false
	}
	return false
}

@(private)
has_prefix :: proc(b: []u8, p: string) -> bool {
	if len(b) < len(p) {return false}
	for i in 0 ..< len(p) {
		if b[i] != p[i] {return false}
	}
	return true
}

@(private)
lower_ext :: proc(ext: string) -> string {
	// Only the six accepted suffix spellings matter; compare byte by byte.
	table := [?]string{"csv", "txt", "md", "markdown", "rtf", "pdf"}
	for t in table {
		if len(t) != len(ext) {continue}
		same := true
		for i in 0 ..< len(t) {
			c := ext[i]
			if c >= 'A' && c <= 'Z' {c += 32}
			if c != t[i] {same = false}
		}
		if same {return t}
	}
	return ""
}
