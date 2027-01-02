package telemetry

// The redaction rule for text a user wrote. It applies to step ids and to the
// service name; every other text of a span is a constant of noko.

import "core:unicode/utf8"

REDACTED :: "[REDACTED]"

// Characters kept of a text that holds no sensitive word.
MAX_CHARS :: 256

// Whether the text contains, ignoring ASCII case, one of the sensitive words.
sensitive :: proc(text: string) -> bool {
	words := [?]string{"token", "secret", "password", "authorization", "cookie", "apikey", "api_key", "api-key", "session"}
	for word in words {
		if contains_fold(text, word) {return true}
	}
	return false
}

// word is lower case ASCII.
@(private)
contains_fold :: proc "contextless" (text, word: string) -> bool {
	outer: for start := 0; start + len(word) <= len(text); start += 1 {
		for i in 0 ..< len(word) {
			c := text[start + i]
			if c >= 'A' && c <= 'Z' {c += 32}
			if c != word[i] {continue outer}
		}
		return true
	}
	return false
}

// Writes the scrubbed text into dst and returns its length: REDACTED when the
// text is sensitive, else at most MAX_CHARS whole characters that fit dst. A
// byte that is not valid UTF-8 counts as one character and is copied as it is.
scrub :: proc(dst: []u8, text: string) -> int {
	if sensitive(text) {
		return copy(dst, REDACTED)
	}
	n := 0
	for chars := 0; chars < MAX_CHARS && n < len(text); chars += 1 {
		_, size := utf8.decode_rune_in_string(text[n:])
		if n + size > len(dst) {break}
		copy(dst[n:n + size], text[n:n + size])
		n += size
	}
	return n
}
