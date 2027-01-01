#+test
package main

import "core:testing"

@(test)
productivity_help_requires_a_registered_family_handler :: proc(t: ^testing.T) {
	code, handled := connector_productivity_help({"docs", "--help", "--operations"}, false)
	testing.expect(t, handled)
	testing.expect_value(t, code, 1)
	code, handled = connector_productivity_help({"gmail", "send", "--help"}, false)
	testing.expect(t, !handled)
	testing.expect_value(t, code, 0)
}
