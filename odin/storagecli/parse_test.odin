#+test
package storagecli

// Argument parsing tests. See docs/migration/noko-storage-soko.md.
// Nothing here opens a descriptor or starts a process.

import "core:testing"
import storage "../storage"

// Runtime copies: constants cannot be indexed or sliced with variable indices.
test_verb_names := VERB_NAMES
test_root_help := ROOT_HELP

COMMON_PAIRS :: [?]string{"--dir-fd", "3", "--grant-fd", "4", "--attempt", "1", "--owner", "7", "--generation", "3", "--bucket", "bkt"}

// Builds a command line in the temporary allocator.
pt_line :: proc(verb: string, extra: ..string) -> []string {
	base := COMMON_PAIRS
	out := make([dynamic]string, 0, 1 + len(base) + len(extra), context.temp_allocator)
	append(&out, verb)
	append(&out, ..base[:])
	append(&out, ..extra)
	return out[:]
}

// The common flags without the pair at `skip`, or all of them for a negative skip.
pt_without :: proc(verb: string, skip: int, extra: ..string) -> []string {
	base := COMMON_PAIRS
	out := make([dynamic]string, 0, 1 + len(base) + len(extra), context.temp_allocator)
	append(&out, verb)
	for i := 0; i < len(base); i += 2 {
		if i / 2 != skip {
			append(&out, base[i])
			append(&out, base[i + 1])
		}
	}
	append(&out, ..extra)
	return out[:]
}

pt_bad :: proc(t: ^testing.T, line: []string, why: string) {
	_, usage := parse(line)
	testing.expect_value(t, usage, Usage.Bad)
	if usage != .Bad {
		testing.expect(t, false, why)
	}
}

pt_text :: proc(n: int) -> string {
	buf := make([]u8, n, context.temp_allocator)
	for i in 0 ..< n {
		buf[i] = 'a'
	}
	return string(buf)
}

@(test)
parse_accepts_every_verb_with_exact_fields :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for v in storage.Verb {
		name := test_verb_names[v]
		line: []string
		if v == .List {
			line = pt_line(name, "--prefix", "a/", "--limit", "5", "--cursor", "tok")
		} else {
			line = pt_line(name, "--key", "a/x")
		}
		a, usage := parse(line)
		testing.expect_value(t, usage, Usage.None)
		testing.expect_value(t, a.verb, v)
		testing.expect_value(t, a.dir_fd, i32(3))
		testing.expect_value(t, a.grant_fd, i32(4))
		testing.expect_value(t, a.attempt, u64(1))
		testing.expect_value(t, a.owner, u64(7))
		testing.expect_value(t, a.generation, u64(3))
		testing.expect_value(t, a.bucket, "bkt")
		if v == .List {
			testing.expect_value(t, a.name, "a/")
			testing.expect_value(t, a.limit, 5)
			testing.expect_value(t, a.cursor, "tok")
		} else {
			testing.expect_value(t, a.name, "a/x")
			testing.expect_value(t, a.limit, 0)
			testing.expect_value(t, a.cursor, "")
		}
	}
}

@(test)
parse_flag_order_is_free_and_list_limit_defaults :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	line := []string{"get", "--key", "a/x", "--bucket", "bkt", "--generation", "3", "--owner", "7", "--attempt", "1", "--grant-fd", "4", "--dir-fd", "3"}
	a, usage := parse(line)
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, a.name, "a/x")
	listing, lusage := parse(pt_line("list", "--prefix", "a/"))
	testing.expect_value(t, lusage, Usage.None)
	testing.expect_value(t, listing.limit, LIMIT_DEFAULT)
	testing.expect_value(t, LIMIT_DEFAULT, storage.MAX_PAGE)
	for n in ([?]string{"1", "2", "99", "100"}) {
		b, busage := parse(pt_line("list", "--prefix", "a/", "--limit", n))
		testing.expect_value(t, busage, Usage.None)
		testing.expect(t, b.limit >= 1 && b.limit <= 100)
	}
}

@(test)
parse_help_forms_start_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	_, root := parse([]string{"--help"})
	testing.expect_value(t, root, Usage.Help_Root)
	_, short := parse([]string{"-h"})
	testing.expect_value(t, short, Usage.Help_Root)
	for v in storage.Verb {
		for flag in ([?]string{"--help", "-h"}) {
			a, usage := parse([]string{test_verb_names[v], flag})
			testing.expect_value(t, usage, Usage.Help_Verb)
			testing.expect_value(t, a.verb, v)
		}
	}
	// Help is exact. Anything around it is a usage error.
	pt_bad(t, []string{"--help", "put"}, "help then word")
	pt_bad(t, []string{"--help", "--help"}, "double help")
	pt_bad(t, []string{"put", "--help", "--help"}, "double verb help")
	pt_bad(t, []string{"put", "--help", "x"}, "help with value")
	pt_bad(t, []string{"-H"}, "capital h")
	pt_bad(t, pt_line("put", "--key", "a/x", "--help"), "help after flags")
	for v in storage.Verb {
		testing.expect(t, len(verb_help(v)) > 0)
	}
}

@(test)
parse_rejects_bad_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pt_bad(t, []string{}, "no arguments")
	pt_bad(t, []string{"Put"}, "case")
	pt_bad(t, []string{"PUT"}, "case")
	pt_bad(t, []string{"puts"}, "near name")
	pt_bad(t, []string{"pu"}, "prefix name")
	pt_bad(t, []string{""}, "empty")
	pt_bad(t, []string{"remove"}, "unknown verb")
	pt_bad(t, []string{"--key", "a/x"}, "flags first")
	pt_bad(t, []string{"put"}, "no flags")
	pt_bad(t, []string{"put", "extra"}, "extra word")
	pt_bad(t, pt_line("put", "--key", "a/x", "extra"), "trailing word")
	pt_bad(t, pt_line("put", "--key"), "missing value")
	pt_bad(t, pt_line("put", "--key", "a/x", "--key"), "missing value duplicate")
}

@(test)
parse_requires_every_common_flag :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for v in storage.Verb {
		name := test_verb_names[v]
		extra: []string = v == .List ? []string{"--prefix", "a/"} : []string{"--key", "a/x"}
		for skip in 0 ..< 6 {
			pt_bad(t, pt_without(name, skip, ..extra), "missing common flag")
		}
		_, ok := parse(pt_without(name, -1, ..extra))
		testing.expect_value(t, ok, Usage.None)
	}
	pt_bad(t, pt_line("get"), "missing key")
	pt_bad(t, pt_line("list"), "missing prefix")
}

@(test)
parse_rejects_duplicates_and_unknown_flags :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for name, flag in FLAG_NAMES {
		_ = flag
		// Repeating a flag is refused even with an identical value.
		same := "3"
		switch flag {
		case .Dir_Fd, .Grant_Fd:
			same = "9"
		case .Attempt, .Owner, .Generation, .Limit:
			same = "1"
		case .Bucket, .Key, .Prefix, .Cursor:
			same = "a"
		}
		pt_bad(t, pt_line("get", "--key", "a/x", name, same), "duplicate")
	}
	// Endpoint, credential and transport overrides have no flag at all.
	overrides := [?]string {
		"--endpoint",
		"--endpoint-url",
		"--region",
		"--access-key",
		"--secret-key",
		"--secret",
		"--token",
		"--session-token",
		"--profile",
		"--proxy",
		"--url",
		"--host",
		"--port",
		"--tls",
		"--insecure",
		"--no-verify",
		"--credentials",
		"--worker",
		"--path",
		"--root",
		"--dir",
		"--store",
		"--env",
		"--retries",
		"--timeout",
		"--range",
		"--if-match",
		"--multipart",
		"--content-type",
		"-d",
		"-g",
		"--dir_fd",
		"--Dir-Fd",
		"dir-fd",
		"-dir-fd",
		"--dir-fd=3",
		"--",
		"-",
		"",
	}
	for o in overrides {
		pt_bad(t, pt_line("get", "--key", "a/x", o, "v"), o)
	}
}

@(test)
parse_descriptor_numbers_are_checked :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	line :: proc(dir: string, grant: string) -> []string {
		out := make([]string, 15, context.temp_allocator)
		copy(out, []string{"get", "--dir-fd", dir, "--grant-fd", grant, "--attempt", "1", "--owner", "7", "--generation", "3", "--bucket", "bkt", "--key", "a/x"})
		return out
	}
	a, usage := parse(line("3", "255"))
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, a.grant_fd, i32(255))
	b, busage := parse(line("255", "3"))
	testing.expect_value(t, busage, Usage.None)
	testing.expect_value(t, b.dir_fd, i32(255))
	bad := [?]string{"0", "1", "2", "256", "257", "-1", "+3", "03", "3.0", "0x3", " 3", "3 ", "", "a", "٣", "4294967299", "18446744073709551619"}
	for s in bad {
		pt_bad(t, line(s, "4"), s)
		pt_bad(t, line("3", s), s)
	}
	// The two descriptors must differ.
	pt_bad(t, line("5", "5"), "same descriptor")
}

@(test)
parse_numbers_are_plain_decimal :: proc(t: ^testing.T) {
	cases := [?]struct {
		text: string,
		want: u64,
		ok:   bool,
	} {
		{"0", 0, true},
		{"1", 1, true},
		{"9", 9, true},
		{"10", 10, true},
		{"4294967296", 4294967296, true},
		{"9223372036854775807", 9223372036854775807, true},
		{"18446744073709551615", 18446744073709551615, true},
		{"18446744073709551616", 0, false},
		{"18446744073709551620", 0, false},
		{"99999999999999999999", 0, false},
		{"184467440737095516150", 0, false},
		{"", 0, false},
		{"00", 0, false},
		{"01", 0, false},
		{"-0", 0, false},
		{"-1", 0, false},
		{"+1", 0, false},
		{"1 ", 0, false},
		{" 1", 0, false},
		{"1_0", 0, false},
		{"1e3", 0, false},
		{"0x10", 0, false},
		{"1.0", 0, false},
		{"١", 0, false},
	}
	for c in cases {
		v, ok := parse_u64(c.text)
		testing.expect_value(t, ok, c.ok)
		if ok {
			testing.expect_value(t, v, c.want)
		}
	}
	// Large attempt, owner and generation values ride through unchanged.
	defer free_all(context.temp_allocator)
	a, usage := parse(
		[]string {
			"get",
			"--dir-fd",
			"3",
			"--grant-fd",
			"4",
			"--attempt",
			"18446744073709551615",
			"--owner",
			"18446744073709551614",
			"--generation",
			"18446744073709551613",
			"--bucket",
			"bkt",
			"--key",
			"a/x",
		},
	)
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, a.attempt, max(u64))
	testing.expect_value(t, a.owner, max(u64) - 1)
	testing.expect_value(t, a.generation, max(u64) - 2)
	pt_bad(t, []string{"get", "--dir-fd", "3", "--grant-fd", "4", "--attempt", "18446744073709551616", "--owner", "7", "--generation", "3", "--bucket", "bkt", "--key", "a/x"}, "attempt overflow")
}

@(test)
parse_limits_are_one_to_one_hundred :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for s in ([?]string{"0", "101", "1000", "-1", "+5", "05", "5.0", "", "x", "4294967297", "18446744073709551615"}) {
		pt_bad(t, pt_line("list", "--prefix", "a/", "--limit", s), s)
	}
	// Limit, cursor and prefix belong to list alone and key to everything but list.
	pt_bad(t, pt_line("get", "--key", "a/x", "--limit", "5"), "get limit")
	pt_bad(t, pt_line("put", "--key", "a/x", "--cursor", "c"), "put cursor")
	pt_bad(t, pt_line("head", "--key", "a/x", "--prefix", "a/"), "head prefix")
	pt_bad(t, pt_line("delete", "--prefix", "a/"), "delete prefix only")
	pt_bad(t, pt_line("list", "--prefix", "a/", "--key", "a/x"), "list key")
	pt_bad(t, pt_line("list", "--key", "a/x"), "list key only")
	pt_bad(t, pt_line("get", "--key", "a/x", "--prefix", "a/"), "both names")
}

@(test)
parse_text_is_bounded_visible_ascii :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	exact := pt_text(storage.NAME_FIELD_MAX)
	over := pt_text(storage.NAME_FIELD_MAX + 1)
	a, usage := parse(pt_line("get", "--key", exact))
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, len(a.name), storage.NAME_FIELD_MAX)
	pt_bad(t, pt_line("get", "--key", over), "key over ceiling")
	pt_bad(t, pt_line("list", "--prefix", over), "prefix over ceiling")
	pt_bad(t, []string{"get", "--dir-fd", "3", "--grant-fd", "4", "--attempt", "1", "--owner", "7", "--generation", "3", "--bucket", over, "--key", "a/x"}, "bucket over ceiling")
	ec := pt_text(storage.CURSOR_MAX)
	oc := pt_text(storage.CURSOR_MAX + 1)
	c, cusage := parse(pt_line("list", "--prefix", "a/", "--cursor", ec))
	testing.expect_value(t, cusage, Usage.None)
	testing.expect_value(t, len(c.cursor), storage.CURSOR_MAX)
	pt_bad(t, pt_line("list", "--prefix", "a/", "--cursor", oc), "cursor over ceiling")
	bad := [?]string{"", " ", "a b", "a\tb", "a\nb", "a\x00b", "a\x7fb", "a\x1fb", "é", "a/é", "\xff", "a\r", "\x20a"}
	for s in bad {
		pt_bad(t, pt_line("get", "--key", s), s)
		pt_bad(t, pt_line("list", "--prefix", s), s)
		pt_bad(t, pt_line("list", "--prefix", "a/", "--cursor", s), s)
	}
	pt_bad(t, []string{"get", "--dir-fd", "3", "--grant-fd", "4", "--attempt", "1", "--owner", "7", "--generation", "3", "--bucket", "", "--key", "a/x"}, "empty bucket")
	// The parser keeps valid text as given. It does not decode or repair anything.
	for s in ([?]string{"a/../b", "a//b", "%2e%2e", "a\\b", "/a", "A/x", "a/.soko"}) {
		p, pusage := parse(pt_line("get", "--key", s))
		testing.expect_value(t, pusage, Usage.None)
		testing.expect_value(t, p.name, s)
	}
}

@(test)
parse_texts_are_stable :: proc(t: ^testing.T) {
	testing.expect(t, len(ROOT_HELP) > 0 && len(COMMON_HELP) > 0)
	testing.expect_value(t, USAGE_ERROR, "noko: error: invalid storage arguments, see noko storage --help\n")
	help := test_root_help
	for name in test_verb_names {
		found := false
		for i in 0 ..< len(help) - len(name) {
			if help[i:i + len(name)] == name {
				found = true
				break
			}
		}
		testing.expect(t, found, name)
	}
	// The help text promises no override flags.
	for banned in ([?]string{"--endpoint", "--region", "--access-key", "--profile", "--proxy"}) {
		for i in 0 ..< len(help) - len(banned) {
			testing.expect(t, help[i:i + len(banned)] != banned)
		}
	}
	testing.expect_value(t, FD_MIN, 3)
	testing.expect_value(t, FD_MAX, 255)
}
