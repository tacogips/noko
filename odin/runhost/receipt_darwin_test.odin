#+test
#+build darwin
package runhost
import "core:testing"
import rs "../runstate"
receipt_test_array :: proc(first: u8) -> [32]u8 {
 result: [32]u8
 result[0] = first
 return result
}
@(test)
receipt_codec_roundtrip :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = receipt_test_array(1), policy = receipt_test_array(2)}, limit = 10, start_ms = 100, deadline_ms = 1000}
 binding, valid := build_binding(h, {}, {})
 testing.expect(t, valid)
 v := Receipt_Data{binding = binding, revision = 1, run_id = 7, chain = receipt_test_array(3)}
 v.terminal = {identity = h.identity, revision = 1, cause = .Succeeded}
 bytes, ok := encode_receipt(v)
 testing.expect(t, ok)
 decoded: Receipt_Data
 decoded, ok = decode_receipt(bytes[:])
 testing.expect(t, ok && decoded == v)
 for i in 0 ..< len(bytes) {
  bad := bytes
  bad[i] ~= 1
  _, accepted := decode_receipt(bad[:])
  testing.expect(t, !accepted)
 }
 _, ok = decode_receipt(bytes[:len(bytes)-1])
 testing.expect(t, !ok)
 v.terminal = {}
 bytes, ok = encode_receipt(v)
 testing.expect(t, ok)
 decoded, ok = decode_receipt(bytes[:])
 testing.expect(t, ok && decoded == v)
}
