#+test
#+build darwin
package main

import "core:testing"

@(test)
events_emit_serve_usage_and_help_exit_codes :: proc(t: ^testing.T) {
	testing.expect_value(t, events_emit_serve_main({"emit", "--help"}), 0)
	testing.expect_value(t, events_emit_serve_main({"serve", "-h"}), 0)
	testing.expect_value(t, events_emit_serve_main({"emit", "a", "b"}), 2)
	testing.expect_value(t, events_emit_serve_main({"serve", "--event-root", "x"}), 2)
}
