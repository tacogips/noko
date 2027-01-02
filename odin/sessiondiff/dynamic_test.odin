#+test
package sessiondiff

import "core:testing"
import rs "../runstate"

@(test)
the_fold_takes_wide_items_only_under_header_five :: proc(t: ^testing.T) {
	f := new(Fold)
	defer free(f)
	for wide in ([?]bool{false, true}) {
		header := rs.Header{identity = {run_id = 3, definition = {0 = 1}, policy = {0 = 2}}, limit = 256, deadline_ms = 10,
			commands = true, dynamic_items = wide}
		if !testing.expect(t, fold_init(f, header, {limit = 256, deadline_ms = 10})) {return}
		testing.expect(t, ticket_shape_ok(f, {run_id = 3, serial = 12, step = 1, wave = 1, item = 7}))
		testing.expect_value(t, ticket_shape_ok(f, {run_id = 3, serial = 12, step = 1, wave = 1, item = 8}), wide)
		testing.expect_value(t, ticket_shape_ok(f, {run_id = 3, serial = 256, step = 1, wave = 1, item = 253}), wide)
		testing.expect(t, !ticket_shape_ok(f, {run_id = 3, serial = 256, step = 1, wave = 1, item = 254}))
	}
}
