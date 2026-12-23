#+build darwin
package boundary

// An external consumer of the public launch grammar and identifier rules.

import "core:testing"
import ins "../../../odin/instances"
import "../../../odin/webcli"
import wr "../../../odin/webreads"

@(test)
console_grants_parse_exactly :: proc(t: ^testing.T) {
	request, message := webcli.parse(
		[]string {
			"--store", "/private/store", "--scope", "user",
			"--console-source", "/private/docs/report.json", "--console-source=/private/docs/audit.json",
			"--console-runs", "/private/runs",
			"--console-run", "7", "alpha", "--console-run", "18446744073709551615", "beta",
		},
	)
	testing.expectf(t, message == "", "refused: %v", message)
	testing.expect(t, request.console.source_count == 2 && request.console.sources[1] == "/private/docs/audit.json")
	testing.expect(t, request.console.runs_root == "/private/runs" && request.console.run_count == 2)
	testing.expect(t, request.console.runs[0].number == 7 && request.console.runs[0].identity == "alpha")
	testing.expect(t, request.console.runs[1].number == max(u64))
	plain, none := webcli.parse([]string{"--console-source", "/private/docs/report.json"})
	testing.expect(t, none == "" && plain.console.source_count == 1 && plain.console.run_count == 0)
}

@(test)
console_grant_errors_are_usage_errors :: proc(t: ^testing.T) {
	base := []string{"--store", "/s", "--scope", "user", "--console-source", "/a.json", "--console-runs", "/r"}
	tails := [][]string {
		{},
		{"--console-run", "0", "alpha"},
		{"--console-run", "07", "alpha"},
		{"--console-run", "-1", "alpha"},
		{"--console-run", "18446744073709551616", "alpha"},
		{"--console-run", "7", "a b"},
		{"--console-run", "7"},
		{"--console-run=7", "alpha"},
		{"--console-run", "7", "alpha", "--console-run", "7", "beta"},
		{"--console-run", "7", "alpha", "--console-runs", "/other"},
		{"--console-run", "7", "alpha", "--console-source", "/a.json"},
		{"--console-run", "7", "alpha", "--console-source", "relative.json"},
	}
	for tail in tails {
		args: [dynamic]string
		defer delete(args)
		append(&args, ..base)
		append(&args, ..tail)
		_, message := webcli.parse(args[:])
		testing.expectf(t, message != "", "accepted %v", tail)
	}
	missing := [][]string {
		{"--console-runs", "/r", "--console-run", "7", "alpha"},
		{"--console-source", "/a.json", "--console-runs", "/r", "--console-run", "7", "alpha"},
		{"--store", "/r", "--scope", "user", "--console-source", "/a.json", "--console-runs", "/r", "--console-run", "7", "alpha"},
		{"--console-source", "relative"},
		{"status", "--console-source", "/a.json"},
	}
	for args in missing {
		_, message := webcli.parse(args)
		testing.expectf(t, message != "", "accepted %v", args)
	}
}

@(test)
identifier_syntax_matches_the_instance_store :: proc(t: ^testing.T) {
	long: [129]u8
	for &c in long {c = 'a'}
	hex: [64]u8
	for &c in hex {c = 'F'}
	samples := []string {
		"", ".", "..", "a", "A.b_c-9", "a b", "a/b", "a%b", "é",
		string(long[:128]), string(long[:]), string(hex[:]), string(hex[:63]),
	}
	for sample in samples {
		testing.expectf(t, wr.id_ok(sample) == ins.public_id(sample), "differs on %q", sample)
	}
}
