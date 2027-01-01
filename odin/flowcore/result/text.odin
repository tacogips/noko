package flowresult

import "core:strings"
import "core:unicode/utf8"

MAX_RESULT_BYTES :: 65536
PLUGIN_LIMIT :: MAX_RESULT_BYTES

// The text rule with the byte limit of one result kind.
text_ok :: proc(t: []u8, limit: int) -> bool {
	if len(t) == 0 || len(t) > limit {
		return false
	}
	for b in t {
		if b == 0 {
			return false
		}
	}
	s := string(t)
	return utf8.valid_string(s) && len(strings.trim_space(s)) > 0
}
