#+test
package guides

import "core:strings"
import "core:testing"

@(test)
productivity_help_preserves_exact_families_and_suffixes :: proc(t: ^testing.T) {
	testing.expect_value(t, productivity_help_request({"docs", "--help", "--operations"}), Productivity_Help_Request.List)
	testing.expect_value(t, productivity_help_request({"gmail", "profile", "--help", "--operation"}), Productivity_Help_Request.Operation)
	testing.expect_value(t, productivity_help_request({"gmail", "send", "--help"}), Productivity_Help_Request.Pass)
	testing.expect_value(t, productivity_help_request({"gmail", "--help"}), Productivity_Help_Request.Pass)
	testing.expect_value(t, productivity_help_request({"docs", "--help", "--operations", "--plan"}), Productivity_Help_Request.Usage)
	testing.expect_value(t, productivity_help_request({"sheets", "values_get", "--help", "--operation", "--account", "fixture"}), Productivity_Help_Request.Usage)
	testing.expect_value(t, productivity_help_request({"google-service", "--help", "--operations"}), Productivity_Help_Request.Pass)

	storage: [PRODUCTIVITY_HELP_CAP]u8
	for family in ([]string{"docs", "sheets", "drive", "calendar", "gmail"}) {
		rows := saved_help_rows(family)
		all, state := productivity_help(storage[:], family, "")
		testing.expect_value(t, state, Productivity_Help_Status.Ready)
		testing.expect_value(t, strings.count(all, "    example: "), len(rows))
		short, status := productivity_help(storage[:max(0, len(all) - 1)], family, "")
		testing.expect_value(t, status, Productivity_Help_Status.No_Space)
		testing.expect_value(t, short, "")
		_, status = productivity_help(storage[:len(all)], family, "")
		testing.expect_value(t, status, Productivity_Help_Status.Ready)
		for row, i in rows {
			for previous in rows[:i] {
				testing.expect(t, row.operation != previous.operation)
			}
			one, found := productivity_help(storage[:], family, row.operation)
			testing.expect_value(t, found, Productivity_Help_Status.Ready)
			testing.expect_value(t, strings.count(one, "    example: "), 1)
		}
	}
	for invalid in ([]string{"gmail.profile", "PROFILE", "document_get", "send", "profile.help"}) {
		text, status := productivity_help(storage[:], "gmail", invalid)
		testing.expect_value(t, status, Productivity_Help_Status.Unknown)
		testing.expect_value(t, text, "")
	}
}
