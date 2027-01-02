package resend_model

import "core:encoding/json"
import "core:mem"
import "core:strings"

// Detect the original or mixed percent encoding of the active key and
// Resend-generated tokens. This also runs after JSON string unescaping.
safe_string :: proc(s, credential: string, check_token_shape := true) -> bool {
	if !safe_decoded(s, credential, check_token_shape) {return false}
	if strings.index_byte(s, '%') < 0 {return true}
	decoded, err := make([]u8, len(s))
	if err != nil {return false}
	defer delete(decoded)
	defer mem.zero_explicit(raw_data(decoded), len(decoded))
	used := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '%' && i + 2 < len(s) {
			a, aok := hex_digit(s[i+1])
			b, bok := hex_digit(s[i+2])
			if aok && bok {c = a * 16 + b; i += 2}
		}
		decoded[used] = c
		used += 1
	}
	return safe_decoded(string(decoded[:used]), credential, check_token_shape)
}

@(private)
safe_decoded :: proc(s, credential: string, check_token_shape: bool) -> bool {
	if credential != "" && strings.contains(s, credential) {return false}
	if !check_token_shape {return true}
	prefixes := [?]string{"re_", "whsec_"}
	for prefix in prefixes {
		rest := s
		for {
			i := strings.index(rest, prefix)
			if i < 0 {break}
			rest = rest[i+len(prefix):]
			if rest == "" {break}
			c := rest[0]
			if c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_' || c == '-' {
				return false
			}
		}
	}
	return true
}

// Mutates a document's values before publication. Unsafe keys fail closed;
// unsafe values and signed links have no publishable representation.
sanitize :: proc(value: ^json.Value, credential: string) -> bool {
	#partial switch v in value^ {
	case json.String:
		if !safe_string(v, credential) {value^ = json.Null{}}
	case json.Array:
		for &item in v {
			if !sanitize(&item, credential) {return false}
		}
	case json.Object:
		for key, &item in v {
			if !safe_string(key, credential) {return false}
			lower := strings.equal_fold
			if lower(key, "download_url") || lower(key, "downloadUrl") ||
						lower(key, "api_key") || lower(key, "authorization") || lower(key, "secret") {
				item = json.Null{}
			} else if !sanitize(&item, credential) {return false}
		}
	}
	return true
}

// The returned bytes belong to the caller. This final check also rejects
// recombinations of a credential introduced by JSON serialization.
marshal_safe :: proc(value: json.Value, credential: string, limit: int) -> ([]u8, bool) {
	bytes, ok := marshal(value)
	if !ok {return nil, false}
	if len(bytes) > limit || !safe_string(string(bytes), credential) {delete(bytes); return nil, false}
	return bytes, true
}
