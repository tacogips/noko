#+test
package main

import "core:testing"

@(test)
catalog_bridge_decode_test :: proc(t: ^testing.T) {
 s, ok := catalog_decode_base64("AP8=", context.allocator)
 testing.expect(t, ok)
 if ok { testing.expect(t, len(s.bytes) == 2 && s.bytes[0] == 0 && s.bytes[1] == 255); catalog_bridge_release(&s) }
 for bad in ([]string{"A", "AB==", "AAF=", "AA=A", "!!!!"}) {
  _, valid := catalog_decode_base64(bad, context.allocator); testing.expect(t, !valid)
 }
 for bad in ([]string{"", "01", "-1", "9223372036854775808"}) {
  _, valid := catalog_decimal(bad); testing.expect(t, !valid)
 }
 n, valid := catalog_decimal("9223372036854775807"); testing.expect(t, valid && n == 9223372036854775807)
}

@(test)
catalog_bridge_request_test :: proc(t: ^testing.T) {
 _, ok := catalog_decode_request_id("00000000000000000000000000000001")
 testing.expect(t, ok)
 _, zero := catalog_decode_request_id("00000000000000000000000000000000")
 testing.expect(t, !zero)
 _, malformed := catalog_decode_request_id("xyz")
 testing.expect(t, !malformed)
}
