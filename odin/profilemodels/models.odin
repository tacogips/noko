package profilemodels

// The one owner of the model rule. This leaf has no imports and no model names.
// It says which bytes a transport can carry unchanged, never which models
// exist. See docs/migration/noko-custom-models.md.

// Equals vendor/miko/agent MODEL_LIMIT. adapter asserts it at compile time.
MAX_BYTES :: 256

Rule :: enum u8 {
	Open,    // 1 to MAX_BYTES bytes of visible ASCII, no leading '-'
	Pi,      // Open, and text on both sides of the first '/'
	Segment, // Open, and not "." or "..": the request path is percent-encoded
}

// Nothing is trimmed, normalized or shortened.
valid :: proc "contextless" (s: string, rule: Rule) -> bool {
	if len(s) < 1 || len(s) > MAX_BYTES || s[0] == '-' {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < 0x21 || s[i] > 0x7e {
			return false
		}
	}
	switch rule {
	case .Open:
		return true
	case .Pi:
		for i in 0 ..< len(s) {
			if s[i] == '/' {
				return i > 0 && i < len(s) - 1
			}
		}
		return false
	case .Segment:
		return s != "." && s != ".."
	}
	return false
}

// The rule in words, for a refusal. Never contains the refused value.
rule_text :: proc "contextless" (rule: Rule) -> string {
	switch rule {
	case .Open:    return "1 to 256 visible ASCII bytes without spaces, not starting with '-'"
	case .Pi:      return "1 to 256 visible ASCII bytes without spaces, not starting with '-', as PROVIDER/MODEL"
	case .Segment: return "1 to 256 visible ASCII bytes without spaces, not starting with '-', and not . or .."
	}
	return ""
}
