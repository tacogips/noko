#+test
package workflowconvert

import "core:strings"
import "core:testing"

@(test)
arguments :: proc(t: ^testing.T) {
	a := context.temp_allocator
	full, diagnostic := parse_args({"a", "--base", "b", "--base=c", "--dir", "d", "--output", "json", "e"}, a)
	testing.expect_value(t, diagnostic, "")
	testing.expect(t, len(full.paths) == 2 && full.paths[0] == "a" && full.paths[1] == "e")
	testing.expect(t, len(full.bases) == 2 && full.bases[0] == "b" && full.bases[1] == "c")
	testing.expect_value(t, full.dir, "d")
	testing.expect(t, full.json && !full.help)

	dashed, after := parse_args({"--output=text", "--", "--dir"}, a)
	testing.expect_value(t, after, "")
	testing.expect(t, len(dashed.paths) == 1 && dashed.paths[0] == "--dir" && dashed.dir == "" && !dashed.json)

	help, help_diagnostic := parse_args({"--help"}, a)
	testing.expect_value(t, help_diagnostic, "")
	testing.expect(t, help.help)

	for args in ([][]string{
		{},
		{"--dir", "d"},
		{"a", "--dir", "d", "--dir", "e"},
		{"a", "--output", "json", "--output", "text"},
		{"a", "--output", "yaml"},
		{"a", "--dir"},
		{"a", "--dir="},
		{"a", "--base", "--dir"},
		{"a", "--nope"},
		{"a", "--help"},
	}) {
		_, refused := parse_args(args, a)
		testing.expect(t, strings.has_prefix(refused, "workflow convert: "))
	}
}
