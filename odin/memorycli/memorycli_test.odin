#+test
package memorycli

import "core:testing"

@(test)
canonical_integers_only :: proc(t: ^testing.T) {
	v, ok := parse_u63("0")
	testing.expect(t, ok && v == 0)
	v, ok = parse_u63("9223372036854775807")
	testing.expect(t, ok && v == 9223372036854775807)
	for bad in ([]string{"", "00", "01", "+1", "-1", " 1", "1 ", "1x", "9223372036854775808", "9999999999999999999", "99999999999999999999", "٣"}) {
		_, good := parse_u63(bad)
		testing.expectf(t, !good, "%q must be refused", bad)
	}
}

@(test)
help_forms_are_standalone :: proc(t: ^testing.T) {
	_, u := parse({"--help"})
	testing.expect_value(t, u, Usage.Help_Root)
	_, u = parse({"-h"})
	testing.expect_value(t, u, Usage.Help_Root)
	r, u2 := parse({"put", "--help"})
	testing.expect_value(t, u2, Usage.Help_Verb)
	testing.expect_value(t, r.cmd, Command.Put)
	_, u = parse({"get", "--help", "x"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"--help", "get"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({})
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
every_flag_once_and_only_where_shown :: proc(t: ^testing.T) {
	r, u := parse({"put", "--delivery", "d1", "--scope", "a", "--expected", "0", "--key", "k", "--store", "s"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.delivery, "d1")
	testing.expect_value(t, r.expected, u64(0))
	_, u = parse({"put", "--scope", "a", "--scope", "a", "--key", "k", "--store", "s", "--expected", "0", "--delivery", "d"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"put", "--scope", "a", "--key", "k", "--store", "s", "--expected", "0"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"get", "--scope", "a", "--key", "k", "--store", "s", "--expected", "0"})
	testing.expect_value(t, u, Usage.Bad)
	g, u3 := parse({"get", "--scope", "a", "--key", "k", "--store", "s"})
	testing.expect_value(t, u3, Usage.None)
	testing.expect_value(t, g.version, u64(0))
	_, u = parse({"get", "--scope", "a", "--key", "k", "--store", "s", "--version", "0"})
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
history_defaults_and_bounds :: proc(t: ^testing.T) {
	r, u := parse({"history", "--scope", "a", "--key", "k", "--store", "s"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.limit, 32)
	testing.expect_value(t, r.before, u64(0))
	r, u = parse({"history", "--scope", "a", "--key", "k", "--store", "s", "--limit", "100", "--before", "4"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.limit, 100)
	testing.expect_value(t, r.before, u64(4))
	for limit in ([]string{"0", "101", "-1", "x"}) {
		_, u = parse({"history", "--scope", "a", "--key", "k", "--store", "s", "--limit", limit})
		testing.expectf(t, u == .Bad, "limit %q must be refused", limit)
	}
	_, u = parse({"history", "--scope", "a", "--key", "k", "--store", "s", "--before", "0"})
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
names_are_binary_equal_and_bounded :: proc(t: ^testing.T) {
	_, u := parse({"get", "--scope", "a b", "--key", "k", "--store", "s"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"get", "--scope", "a", "--key", "k.x", "--store", "s"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"get", "--scope", "", "--key", "k", "--store", "s"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"diff", "--scope", "a", "--key", "k", "--store", "s", "--from", "1", "--to", "0"})
	testing.expect_value(t, u, Usage.Bad)
	d, u2 := parse({"diff", "--scope", "A-b_9", "--key", "K", "--store", "s", "--from", "3", "--to", "1"})
	testing.expect_value(t, u2, Usage.None)
	testing.expect_value(t, d.from, u64(3))
	testing.expect_value(t, d.to, u64(1))
}

@(test)
only_put_and_update_take_a_value :: proc(t: ^testing.T) {
	testing.expect(t, takes_value(.Put))
	testing.expect(t, takes_value(.Update))
	testing.expect(t, !takes_value(.Delete))
	testing.expect(t, !takes_value(.Get))
	testing.expect(t, !takes_value(.History))
	testing.expect(t, !takes_value(.Diff))
	testing.expect(t, !takes_value(.Restore))
	testing.expect(t, !takes_value(.Snapshot_Capture))
}

@(test)
snapshot_forms_parse_and_reject_extras :: proc(t: ^testing.T) {
	c, u := parse({"snapshot", "capture", "--store", "s", "--scope", "a", "--id", "i", "--expected", "3", "--delivery", "d", "--expires-at", "99"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, c.cmd, Command.Snapshot_Capture)
	testing.expect_value(t, c.id, "i")
	testing.expect_value(t, c.expected, u64(3))
	testing.expect_value(t, c.expires, u64(99))
	l, u2 := parse({"snapshot", "list", "--store", "s", "--scope", "a"})
	testing.expect_value(t, u2, Usage.None)
	testing.expect_value(t, l.cmd, Command.Snapshot_List)
	testing.expect_value(t, l.limit, 32)
	testing.expect_value(t, l.after, "")
	l, u2 = parse({"snapshot", "list", "--store", "s", "--scope", "a", "--after", "i", "--limit", "100"})
	testing.expect_value(t, u2, Usage.None)
	testing.expect_value(t, l.after, "i")
	testing.expect_value(t, l.limit, 100)
	n, u3 := parse({"snapshot", "inspect", "--store", "s", "--scope", "a", "--id", "i"})
	testing.expect_value(t, u3, Usage.None)
	testing.expect_value(t, n.cmd, Command.Snapshot_Inspect)
	r, u4 := parse({"restore", "--store", "s", "--scope", "a", "--id", "i", "--expected", "0", "--delivery", "d"})
	testing.expect_value(t, u4, Usage.None)
	testing.expect_value(t, r.cmd, Command.Restore)
	bads := [?][]string {
		{"snapshot"},
		{"snapshot", "other"},
		{"snapshot", "capture"},
		{"snapshot", "list"},
		{"snapshot", "inspect"},
		// One sub-command only. The second name is not an option.
		{"snapshot", "capture", "list", "--store", "s", "--scope", "a"},
		{"snapshot", "list", "--store", "s"},
		{"snapshot", "list", "--store", "s", "--scope", "a", "--key", "k"},
		{"snapshot", "list", "--store", "s", "--scope", "a", "--limit", "0"},
		{"snapshot", "capture", "--store", "s", "--scope", "a", "--id", "i", "--expected", "3", "--delivery", "d"},
		{"snapshot", "capture", "--store", "s", "--scope", "a", "--id", "i", "--expected", "3", "--delivery", "d", "--expires-at", "0"},
		{"snapshot", "inspect", "--store", "s", "--scope", "a", "--id", "i", "--id", "i"},
		{"restore", "--store", "s", "--scope", "a", "--id", "i", "--expected", "-1", "--delivery", "d"},
		{"restore", "--store", "s", "--scope", "a", "--id", "i.x", "--expected", "1", "--delivery", "d"},
		{"restore", "--store", "s", "--scope", "a", "--key", "k", "--id", "i", "--expected", "1", "--delivery", "d"},
	}
	for bad in bads {
		_, ub := parse(bad)
		testing.expectf(t, ub == .Bad, "%v must be refused", bad)
	}
}

@(test)
snapshot_help_forms_are_standalone :: proc(t: ^testing.T) {
	r, u := parse({"snapshot", "--help"})
	testing.expect_value(t, u, Usage.Help_Verb)
	testing.expect_value(t, r.cmd, Command.Snapshot)
	r, u = parse({"snapshot", "capture", "--help"})
	testing.expect_value(t, u, Usage.Help_Verb)
	testing.expect_value(t, r.cmd, Command.Snapshot_Capture)
	r, u = parse({"restore", "-h"})
	testing.expect_value(t, u, Usage.Help_Verb)
	testing.expect_value(t, r.cmd, Command.Restore)
	_, u = parse({"snapshot", "list", "--help", "x"})
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
retention_verbs_take_only_their_flags :: proc(t: ^testing.T) {
	r, u := parse({"snapshot", "--store", "s", "--scope", "a", "--id", "i1"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.id, "i1")
	r, u = parse({"snapshot-get", "--key", "k", "--store", "s", "--scope", "a", "--id", "i1"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.cmd, Command.Snapshot_Get)
	for verb in ([]string{"pin", "unpin", "release", "stage"}) {
		_, u = parse({verb, "--store", "s", "--scope", "a", "--id", "x"})
		testing.expectf(t, u == .None, "%s must parse", verb)
		_, u = parse({verb, "--store", "s", "--scope", "a"})
		testing.expectf(t, u == .Bad, "%s needs an id", verb)
		_, u = parse({verb, "--store", "s", "--scope", "a", "--id", "x", "--key", "k"})
		testing.expectf(t, u == .Bad, "%s takes no key", verb)
		_, u = parse({verb, "--store", "s", "--scope", "a", "--id", "x", "--id", "y"})
		testing.expectf(t, u == .Bad, "%s takes one id", verb)
	}
	_, u = parse({"snapshot", "--store", "s", "--scope", "a", "--id", "bad id"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"rebuild", "--store", "s"})
	testing.expect_value(t, u, Usage.None)
	_, u = parse({"rebuild", "--store", "s", "--scope", "a"})
	testing.expect_value(t, u, Usage.Bad)
	testing.expect(t, takes_value(.Stage))
	testing.expect(t, !takes_value(.Snapshot))
}

@(test)
query_needs_a_limit_and_a_valid_cursor :: proc(t: ^testing.T) {
	r, u := parse({"query", "--store", "s", "--scope", "a", "--limit", "5", "--after", "k9"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.limit, 5)
	testing.expect_value(t, r.after, "k9")
	_, u = parse({"query", "--store", "s", "--scope", "a"})
	testing.expect_value(t, u, Usage.Bad)
	for limit in ([]string{"0", "101", "x", "-1"}) {
		_, u = parse({"query", "--store", "s", "--scope", "a", "--limit", limit})
		testing.expectf(t, u == .Bad, "limit %q must be refused", limit)
	}
	_, u = parse({"query", "--store", "s", "--limit", "5"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"query", "--store", "s", "--scope", "a", "--limit", "5", "--after", "bad key"})
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
gc_is_a_dry_run_or_an_apply_never_both :: proc(t: ^testing.T) {
	hex := "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
	r, u := parse({"gc", "--store", "s", "--dry-run", "--limit", "7"})
	testing.expect_value(t, u, Usage.None)
	testing.expect(t, !r.apply && !r.has_cursor)
	r, u = parse({"gc", "--limit", "7", "--apply", hex, "--store", "s", "--after", hex})
	testing.expect_value(t, u, Usage.None)
	testing.expect(t, r.apply && r.has_cursor && r.token[0] == 0x00 && r.token[31] == 0xff && r.cursor == r.token)
	_, u = parse({"gc", "--store", "s", "--limit", "7"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"gc", "--store", "s", "--limit", "7", "--dry-run", "--apply", hex})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"gc", "--store", "s", "--limit", "7", "--dry-run", "--dry-run"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"gc", "--store", "s", "--dry-run"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"gc", "--store", "s", "--dry-run", "--limit", "7", "--scope", "a"})
	testing.expect_value(t, u, Usage.Bad)
	// Digests are exactly 64 lowercase hexadecimal digits.
	for bad in ([]string{"", "00", "00112233445566778899AABBCCDDEEFF00112233445566778899aabbccddeeff", "g0112233445566778899aabbccddeeff00112233445566778899aabbccddeeff", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff0"}) {
		_, u = parse({"gc", "--store", "s", "--limit", "7", "--apply", bad})
		testing.expectf(t, u == .Bad, "token %q must be refused", bad)
		_, u = parse({"gc", "--store", "s", "--limit", "7", "--dry-run", "--after", bad})
		testing.expectf(t, u == .Bad, "cursor %q must be refused", bad)
	}
}

@(test)
every_command_has_help :: proc(t: ^testing.T) {
	// Snapshot sub-commands have no top level name of their own.
	for name, c in COMMAND_NAMES {
		if name == "" {
			continue
		}
		r, u := parse({name, "--help"})
		testing.expectf(t, u == .Help_Verb && r.cmd == c, "%s --help", name)
	}
	for entry in SNAPSHOT_NAMES {
		r, u := parse({"snapshot", entry.name, "--help"})
		testing.expectf(t, u == .Help_Verb && r.cmd == entry.cmd, "snapshot %s --help", entry.name)
	}
}

@(test)
snapshot_option_and_sub_command_forms_never_mix :: proc(t: ^testing.T) {
	// The option form takes its flags in any order.
	r, u := parse({"snapshot", "--id", "i", "--scope", "a", "--store", "s"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, r.cmd, Command.Snapshot)
	bads := [?][]string {
		{"snapshot", "--store", "s", "capture", "--scope", "a", "--id", "i"},
		{"snapshot", "--store", "s", "--scope", "a", "--id", "i", "--expected", "1"},
		{"snapshot", "--store", "s", "--scope", "a", "--id", "i", "--delivery", "d"},
		{"snapshot", "--store", "s", "--scope", "a", "--id", "i", "--limit", "1"},
		{"snapshot", "capture", "--store", "s", "--scope", "a", "--id", "i"},
		{"snapshot", "inspect", "--store", "s", "--scope", "a", "--id", "i", "--key", "k"},
		{"snapshot", "list", "--store", "s", "--scope", "a", "--dry-run"},
	}
	for bad in bads {
		_, ub := parse(bad)
		testing.expectf(t, ub == .Bad, "%v must be refused", bad)
	}
}
