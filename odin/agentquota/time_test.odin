#+test
package agentquota

import "core:testing"

@(test)
test_rfc3339_boundaries :: proc(t: ^testing.T) {
 cases := [?]struct { text: string, value: u64, valid: bool }{
  {"1970-01-01T00:00:00Z", 0, true},
  {"2024-02-29T01:02:03.4+01:00", 1709164923400, true},
  {"2024-02-29T00:02:03.400Z", 1709164923400, true},
  {"9999-12-31T23:59:59.999Z", 253402300799999, true},
  {"1970-01-01T00:00:00+00:01", 0, false},
  {"9999-12-31T23:59:59-00:01", 0, false},
  {"2023-02-29T00:00:00Z", 0, false},
  {"2024-01-01T00:00:60Z", 0, false},
  {"2024-01-01T00:00:00.0000Z", 0, false},
  {"2024-01-01T00:00:00", 0, false},
 }
 for c in cases {
  value, ok := rfc3339_ms(c.text)
  testing.expect(t, ok == c.valid && (!ok || value == c.value), c.text)
 }
}

// Independent calendar and offset vectors exercise century rules, precision,
// UTC crossing and malformed zones without relying on a provider decoder.
@(test)
test_rfc3339_calendar_and_zone_edges :: proc(t: ^testing.T) {
 cases := [?]struct { text: string, value: u64, valid: bool }{
  {"2000-02-29T00:00:00Z", 951782400000, true},
  {"1900-02-29T00:00:00Z", 0, false},
  {"2100-02-29T00:00:00Z", 0, false},
  {"2024-03-01T00:00:00+01:00", 1709247600000, true},
  {"2024-02-29T23:00:00Z", 1709247600000, true},
  {"1970-01-01T00:00:00.01Z", 10, true},
  {"1970-01-01T00:00:00.001Z", 1, true},
  {"1970-01-01T00:00:00-00:01", 60000, true},
  {"2024-04-31T00:00:00Z", 0, false},
  {"2024-00-01T00:00:00Z", 0, false},
  {"2024-01-00T00:00:00Z", 0, false},
  {"2024-01-01T24:00:00Z", 0, false},
  {"2024-01-01T00:60:00Z", 0, false},
  {"2024-01-01T00:00:00+24:00", 0, false},
  {"2024-01-01T00:00:00+00:60", 0, false},
  {"2024-01-01T00:00:00.Z", 0, false},
  {"2024-01-01T00:00:00Zjunk", 0, false},
 }
 for c in cases {
  value, ok := rfc3339_ms(c.text)
  testing.expect(t, ok == c.valid && (!ok || value == c.value), c.text)
 }
}
