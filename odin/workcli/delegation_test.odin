#+test
package workcli

import "core:testing"

@(test)
approve_grammar_takes_one_id_and_each_option_once :: proc(t: ^testing.T) {
	p, ok := parse_approve({"p-1"})
	testing.expect(t, ok && p == Approve_Args{id = "p-1", decision = .Approve})
	p, ok = parse_approve({"--json", "--reject", "p-1", "--store", "/private/root"})
	testing.expect(t, ok && p == Approve_Args{id = "p-1", store = "/private/root", decision = .Reject, json = true})
	refused := [][]string {
		{},
		{"--reject"},
		{"a", "b"},
		{"a", "--reject", "--reject"},
		{"a", "--json", "--json"},
		{"a", "--store"},
		{"a", "--store", "relative"},
		{"a", "--store", "/r", "--store", "/r"},
		{"a", "--topics", "/t"},
		{"a b"},
		{"a/b"},
		{""},
	}
	for args, i in refused {
		_, good := parse_approve(args)
		testing.expectf(t, !good, "case %d admitted", i)
	}
}
