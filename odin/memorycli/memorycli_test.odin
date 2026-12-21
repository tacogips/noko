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
}
