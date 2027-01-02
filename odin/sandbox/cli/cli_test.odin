#+test
package sandbox_cli

// Expected values are written by hand from docs/migration/noko-sandbox.md,
// section 3, and the Rust parser.

import "core:strings"
import "core:testing"

@(test)
help_wins_before_the_separator :: proc(t: ^testing.T) {
	cases := [][]string {
		{"--help"},
		{"-h"},
		{"--backend", "auto", "--help"},
		{"--help", "--bogus"},
		{"-h", "--", "/bin/x"},
	}
	for args in cases {
		o: Options
		defer destroy(&o)
		problem := parse(args, &o)
		testing.expect_value(t, problem.text, "")
		testing.expect(t, o.help)
	}
}

@(test)
options_fill_the_request :: proc(t: ^testing.T) {
	args := []string {
		"--backend=seatbelt", "--working-dir", "w", "--read-path", "/r1", "--read-path=/r2", "--write-path", "/w",
		"--credential-path", "/c", "--env", "A", "--env=B", "--allow-network", "--timeout-ms", "250",
		"--options", "{}", "--", "tool", "a",
	}
	o: Options
	defer destroy(&o)
	problem := parse(args, &o)
	testing.expect_value(t, problem.text, "")
	testing.expect_value(t, o.backend, Backend.Seatbelt)
	testing.expect_value(t, o.working_dir, "w")
	testing.expect_value(t, strings.join(o.reads[:], " ", context.temp_allocator), "/r1 /r2")
	testing.expect_value(t, strings.join(o.writes[:], " ", context.temp_allocator), "/w")
	testing.expect_value(t, strings.join(o.credentials[:], " ", context.temp_allocator), "/c")
	testing.expect_value(t, strings.join(o.env[:], " ", context.temp_allocator), "A B")
	testing.expect(t, o.network)
	testing.expect_value(t, o.timeout_ms, u64(250))
	testing.expect_value(t, strings.join(o.command, " ", context.temp_allocator), "tool a")
	testing.expect_value(t, refusal_before_start(&o), "")

	d: Options
	defer destroy(&d)
	testing.expect_value(t, parse({"--", "x"}, &d).text, "")
	testing.expect_value(t, d.backend, Backend.Auto)
	testing.expect_value(t, d.timeout_ms, u64(120000))
	testing.expect(t, !d.network)

	most: Options
	defer destroy(&most)
	testing.expect_value(t, parse({"--timeout-ms", "18446744073709551615", "--", "x"}, &most).text, "")
	testing.expect_value(t, most.timeout_ms, max(u64))
}

@(test)
usage_errors_name_the_problem :: proc(t: ^testing.T) {
	Case :: struct {
		args: []string,
		want: string,
	}
	cases := []Case {
		{{"tool"}, "sandbox run requires -- before the executable"},
		{{"-x", "--", "t"}, "sandbox run requires -- before the executable"},
		{{"--bogus", "--", "t"}, "unknown sandbox option: --bogus"},
		{{"--allow-network=x", "--", "t"}, "unknown sandbox option: --allow-network"},
		{{"--help=x", "--", "t"}, "unknown sandbox option: --help"},
		{{"--allow-network", "--allow-network", "--", "t"}, "duplicate option"},
		{{"--backend", "auto", "--backend=auto", "--", "t"}, "duplicate option"},
		{{"--working-dir=", "--", "t"}, "empty option value"},
		{{"--working-dir"}, "missing value"},
		{{"--read-path", "-x", "--", "t"}, "value begins with a dash: -x"},
		{{"--read-path", "--", "t"}, "value begins with a dash: --"},
		{{"--backend", "jail", "--", "t"}, "invalid sandbox backend"},
		{{"--env", "A=B", "--", "t"}, "--env requires a variable name"},
		{{"--timeout-ms", "0", "--", "t"}, "invalid timeout"},
		{{"--timeout-ms", "1x", "--", "t"}, "invalid timeout"},
		{{"--timeout-ms", "18446744073709551616", "--", "t"}, "invalid timeout"},
		{{}, "sandbox run requires an executable after --"},
		{{"--allow-network", "--"}, "sandbox run requires an executable after --"},
	}
	for c in cases {
		o: Options
		defer destroy(&o)
		problem := parse(c.args, &o)
		got := strings.concatenate({problem.text, problem.detail}, context.temp_allocator)
		testing.expect_value(t, got, c.want)
	}
}

@(test)
options_accept_only_an_empty_object :: proc(t: ^testing.T) {
	testing.expect(t, options_empty("{}"))
	testing.expect(t, options_empty(" { } "))
	testing.expect(t, options_empty("{\n\t\r}"))
	for bad in ([]string{"", "[]", `{"a":1}`, "{", "}", "{}{}", "null"}) {
		testing.expectf(t, !options_empty(bad), "%q was accepted", bad)
	}
	longest := strings.concatenate({"{}", strings.repeat(" ", 4094, context.temp_allocator)}, context.temp_allocator)
	testing.expect(t, options_empty(longest))
	testing.expect(t, !options_empty(strings.concatenate({longest, " "}, context.temp_allocator)))
}

@(test)
words_after_the_separator_are_untouched :: proc(t: ^testing.T) {
	o: Options
	defer destroy(&o)
	problem := parse({"--", "/bin/x", "--help", "--", "--env"}, &o)
	testing.expect_value(t, problem.text, "")
	testing.expect(t, !o.help)
	testing.expect_value(t, strings.join(o.command, " ", context.temp_allocator), "/bin/x --help -- --env")
}
