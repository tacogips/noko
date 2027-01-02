#+test
package consumer

import "core:testing"
import pdfcli "../.."

@(test)
test_public_utf8 :: proc(t: ^testing.T) {
 units := [?]u16{0xd83d, 0xde00, 0x65e5, 0xd800, 0xdc00, 0xdc00}
 expected := "\xf0\x9f\x98\x80\xe6\x97\xa5\xf0\x90\x80\x80\xef\xbf\xbd"
 dst: [14]u8
 n, used, cut := pdfcli.take_utf8(units[:], 7, dst[:])
 testing.expect_value(t, n, 7)
 testing.expect_value(t, used, 3)
 testing.expect(t, cut)
 testing.expect_value(t, string(dst[:n]), expected[:7])
 n, used, cut = pdfcli.take_utf8(units[:], max(u64), dst[:])
 testing.expect_value(t, n, 14)
 testing.expect_value(t, used, len(units))
 testing.expect(t, !cut)
 testing.expect_value(t, string(dst[:n]), expected)
}
