package turnprofile

// Value-only checks of an HTTP Turn profile (docs/migration/noko-workflow-http-grants.md).
//
// Nothing here allocates, performs I/O, reads a clock or calls a callback. The
// package imports nothing, so agentpolicy and httpturns can share it without a
// driver, file, network or Miko dependency.

MAX_MODEL_BYTES :: 128
// Longest endpoint string worth comparing. Every exact base is shorter.
MAX_ENDPOINT_BYTES :: 128
MAX_PROMPT_BYTES :: 65536
// The workflow host text ceiling. Equals flowrun.MAX_TEXT_BYTES.
HOST_RESULT_BYTES :: 4096
MAX_DEADLINE_MS :: 300000
MAX_STREAM_BYTES :: 1048576
MAX_RESULT_BYTES :: 65536
MAX_EVENTS :: 4096

Profile :: enum u8 {
	None,
	Cursor_Api,
	OpenAi,
	Anthropic,
	Gemini,
	OpenRouter,
}

Limits :: struct {
	deadline_ms, stream_bytes, result_bytes: u64,
	events:                                  u32,
}

// The exact vendor ID of each HTTP profile. Anything else is None.
profile_of :: proc "contextless" (vendor: string) -> Profile {
	switch vendor {
	case "cursor-api":
		return .Cursor_Api
	case "openai":
		return .OpenAi
	case "anthropic":
		return .Anthropic
	case "gemini":
		return .Gemini
	case "openrouter":
		return .OpenRouter
	}
	return .None
}

// The exact public base of a profile, "" for None.
base_of :: proc "contextless" (p: Profile) -> string {
	#partial switch p {
	case .Cursor_Api:
		return "https://api.cursor.com/v0"
	case .OpenAi:
		return "https://api.openai.com/v1"
	case .Anthropic:
		return "https://api.anthropic.com/v1"
	case .Gemini:
		return "https://generativelanguage.googleapis.com/v1beta"
	case .OpenRouter:
		return "https://openrouter.ai/api/v1"
	}
	return ""
}

// Model grammar. Letters, digits, dot, underscore and dash. Slash separates
// nonempty segments for OpenRouter only. No segment is "." or "..". Length is
// checked first.
model_valid :: proc "contextless" (p: Profile, s: string) -> bool {
	if p == .None || len(s) == 0 || len(s) > MAX_MODEL_BYTES {
		return false
	}
	seg_start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			if i < len(s) && p != .OpenRouter {
				return false
			}
			seg := s[seg_start:i]
			if len(seg) == 0 || seg == "." || seg == ".." {
				return false
			}
			seg_start = i + 1
			continue
		}
		c := s[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

// Generic limit validity. Same bounds as the local agentpolicy rule.
limits_valid :: proc "contextless" (x: Limits) -> bool {
	return(
		x.deadline_ms > 0 &&
		x.deadline_ms <= MAX_DEADLINE_MS &&
		x.stream_bytes > 0 &&
		x.stream_bytes <= MAX_STREAM_BYTES &&
		x.result_bytes > 0 &&
		x.result_bytes <= MAX_RESULT_BYTES &&
		x.result_bytes <= x.stream_bytes &&
		x.events > 0 &&
		x.events <= MAX_EVENTS \
	)
}

// HTTP limit validity. The final snapshot is charged again, so the stream cap
// must be at least twice the result cap. The result cap also stays within the
// workflow host text ceiling. No overflow is possible, both are below 2^21.
http_limits_valid :: proc "contextless" (x: Limits) -> bool {
	return limits_valid(x) && x.result_bytes <= HOST_RESULT_BYTES && x.stream_bytes >= 2 * x.result_bytes
}

// The limits within every ceiling. A field at or below all ceilings is kept.
within :: proc "contextless" (x, ceiling: Limits) -> bool {
	return(
		x.deadline_ms <= ceiling.deadline_ms &&
		x.stream_bytes <= ceiling.stream_bytes &&
		x.result_bytes <= ceiling.result_bytes &&
		x.events <= ceiling.events \
	)
}

// The effective HTTP deadline. The earlier of the request and the remaining run
// time. Zero remaining time is not usable.
deadline_clamp :: proc "contextless" (requested_ms, remaining_ms: u64) -> (ms: u64, ok: bool) {
	if remaining_ms == 0 || requested_ms == 0 {
		return 0, false
	}
	return min(requested_ms, remaining_ms), true
}

// A prompt is nonblank, at most MAX_PROMPT_BYTES and has no NUL. UTF-8 validity
// stays with the caller, which owns the Unicode tables.
prompt_shape_valid :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_PROMPT_BYTES {
		return false
	}
	blank := true
	for i in 0 ..< len(s) {
		c := s[i]
		if c == 0 {
			return false
		}
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != 0x0b && c != 0x0c {
			blank = false
		}
	}
	return !blank
}
