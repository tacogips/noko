#+test
package runstore

import "core:testing"
import rs "../runstate"

// Until a binding version seals the prompt retry opt-in, this store writes no
// header for it and admits none of its records.
@(test)
prompt_retry_mode_is_not_persisted :: proc(t: ^testing.T) {
	h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10, stall_ms = 5, monitored = true}
	h.identity.definition[0], h.identity.policy[0] = 1, 2
	_, monitored := encode_header(h)
	testing.expect(t, monitored)
	h.prompt_retry = true
	testing.expect(t, rs.header_valid(h))
	encoded, ok := encode_header(h)
	testing.expect(t, !ok && encoded == {})

	key := rs.Key{identity = h.identity, ticket = {run_id = 7, serial = 1}, attempt = 1}
	for op in ([2]rs.Operation{.Prompt_Reject, .Prompt_Retry}) {
		record := rs.Record{identity = h.identity, expected = 3, revision = 4, event = {op = op, key = key}}
		testing.expect(t, !canonical_record_slots(record, h, 4))
		body := write_record_body(record)
		_, accepted := read_record_body(body[:])
		testing.expectf(t, !accepted, "%v", op)
	}
}
