#+test
package agentquota

import "core:testing"

@(test)
json_string_scanning :: proc(t: ^testing.T) {
 good := [?]string{"\"abc\"", "\"\\uD83D\\uDE00\"", "\"日本語\"", "\"\\n\\/\\\\\""}
 for s in good { end, ok := json_string_end(transmute([]u8)s, 0); testing.expect(t, ok && end == len(s)) }
 bad := [?]string{"\"\\uD800\"", "\"\\uDC00\"", "\"\\x00\"", "\"\n\"", "\"unfinished"}
 for s in bad { _, ok := json_string_end(transmute([]u8)s, 0); testing.expect(t, !ok) }
 invalid := [?]u8{34, 0xc0, 0x80, 34}
 _, ok := json_string_end(invalid[:], 0); testing.expect(t, !ok)
}

@(test)
json_number_scanning :: proc(t: ^testing.T) {
 good := [?]string{"0", "-0.25e+2", "123", "1E-3"}
 for s in good { end, ok := json_number_end(transmute([]u8)s, 0); testing.expect(t, ok && end == len(s)) }
 bad := [?]string{"", "-", "01", "1.", "1e", "+1"}
 for s in bad { _, ok := json_number_end(transmute([]u8)s, 0); testing.expect(t, !ok) }
}
