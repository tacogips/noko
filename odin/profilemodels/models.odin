package profilemodels

// The one owner of model syntax. This leaf has no imports and no model names:
// it says which bytes may reach an argument vector or a wire, never which
// models exist. See docs/migration/noko-model-discovery.md section 7.

MAX_BYTES :: 128

Rule :: enum u8 {
	Open,       // visible ASCII, no leading '-'
	Restricted, // pinned Claude and Codex drivers: [A-Za-z0-9][A-Za-z0-9._:-]*
	Cursor,     // pinned Cursor driver: [A-Za-z0-9][A-Za-z0-9._-]*
	Pi,         // pinned Pi driver: provider/model, one slash, [A-Za-z0-9._:-], no leading '-'
	Segment,    // Gemini request path: [A-Za-z0-9._-]+, not "." or ".."
}

// Every rule needs 1 to MAX_BYTES bytes in 0x21 to 0x7e, which keeps NUL,
// controls and spaces out. Nothing is trimmed or normalized.
valid :: proc "contextless" (s: string, rule: Rule) -> bool {
	if len(s) < 1 || len(s) > MAX_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < 0x21 || s[i] > 0x7e {
			return false
		}
	}
	switch rule {
	case .Open:
		return s[0] != '-'
	case .Restricted:
		return alnum(s[0]) && all_of(s[1:], "._:-")
	case .Cursor:
		return alnum(s[0]) && all_of(s[1:], "._-")
	case .Pi:
		slash := -1
		for i in 0 ..< len(s) {
			if s[i] == '/' {
				slash = i
				break
			}
		}
		if s[0] == '-' || slash <= 0 || slash == len(s) - 1 {
			return false
		}
		return all_of(s[:slash], "._:-") && all_of(s[slash + 1:], "._:-")
	case .Segment:
		return s != "." && s != ".." && all_of(s, "._-")
	}
	return false
}

@(private)
alnum :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

@(private)
all_of :: proc "contextless" (s: string, punct: string) -> bool {
	for i in 0 ..< len(s) {
		if alnum(s[i]) {
			continue
		}
		found := false
		for j in 0 ..< len(punct) {
			found = found || s[i] == punct[j]
		}
		if !found {
			return false
		}
	}
	return true
}
