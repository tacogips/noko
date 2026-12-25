#+test
package storagecli

// `storage compact` grammar. See docs/migration/noko-storage-compaction.md.

import "core:testing"

@(test)
test_compact_values_and_switches :: proc(t: ^testing.T) {
	a, usage := parse_compact({})
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, a, Compact_Args{})

	a, usage = parse_compact({"--memory-root", "a", "--kv-root=b", "--cache-root", "c", "--output=text", "--memory-root=d", "--apply", "--apply"})
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, a, Compact_Args{memory_root = "d", kv_root = "b", cache_root = "c", output = .Text, apply = true})

	// The live switch alone never requests writes.
	a, usage = parse_compact({"--allow-live-vacuum"})
	testing.expect_value(t, usage, Usage.None)
	testing.expect(t, a.allow_live && !a.apply)

	a, usage = parse_compact({"--output", "yaml", "--output", "json", "--help"})
	testing.expect_value(t, usage, Usage.Help_Verb)
}

@(test)
test_compact_refuses_malformed_lines :: proc(t: ^testing.T) {
	bad := [][]string{
		{"--apply=true"}, {"--allow-live-vacuum=1"}, {"extra"}, {"--unknown"}, {"--memory-root"},
		{"--memory-root", ""}, {"--memory-root="}, {"--kv-root", "--apply"}, {"--output", "yaml"},
		{"--max-batch", "1"}, {"--abandoned-after-hours", "1"}, {"--results-max-age-days", "1"},
		{"--results-max-total-bytes", "1"}, {"--messages-max-age-days", "1"},
		{"--messages-max-total-bytes", "1"}, {"--session-store", "x"}, {"--help", "extra"},
	}
	for line in bad {
		a, usage := parse_compact(line)
		testing.expectf(t, usage == .Bad, "admitted %v", line)
		testing.expect(t, !a.apply)
	}
}
