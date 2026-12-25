#+test
#+build darwin
package main

// Host composition of `noko run` and `noko workflow-call`. Every case here is
// refused or decoded before any file, catalog, store or process is opened.

import directrun "../../directrun"
import "core:testing"

@(private = "file")
merged_value :: proc(v: ^Direct_Variables, name: string) -> string {
	for pair in v.merged.pairs[:v.merged.n] {
		if pair.name == name {return pair.value}
	}
	return "<absent>"
}

@(test)
direct_run_refusals_exit_two :: proc(t: ^testing.T) {
	testing.expect_value(t, direct_run_main({"w.json", "--mock-scenario", "m"}), 2)
	testing.expect_value(t, direct_run_main({"w.json", "--timeout-ms", "1", "--deadline-ms", "1"}), 2)
	testing.expect_value(t, workflow_call_main({"a", "b", "--endpoint", "u"}), 2)
	testing.expect_value(t, workflow_call_main({"a", "b", "--message-json", "1", "--message-file", "f"}), 2)
}

@(test)
direct_variables_keep_precedence :: proc(t: ^testing.T) {
	o, refusal := directrun.parse_run({
		"--store", "/s", "--run-id", "1", "--catalog-snapshot", "0123456789abcdef0123456789abcdef/w/1",
		"--var", "b=var", "--var", `c="quoted"`, "--var", "d={not json",
		"--variables", `{"a":"inline","b":"inline","message":"hello"}`,
	})
	testing.expect_value(t, refusal.code, directrun.Code.None)
	v := new(Direct_Variables)
	defer free(v)
	defer direct_release_variables(v)
	testing.expect_value(t, direct_load_variables(&o, v), 0)
	testing.expect_value(t, merged_value(v, "a"), "inline")
	testing.expect_value(t, merged_value(v, "b"), "var")
	testing.expect_value(t, merged_value(v, "c"), "quoted")
	testing.expect_value(t, merged_value(v, "d"), "{not json")
	testing.expect_value(t, merged_value(v, "message"), "hello")
}

@(test)
direct_variables_refuse_non_text :: proc(t: ^testing.T) {
	bad := [?][2]string{
		{"--variables", `{"a":1}`},
		{"--variables", `[]`},
		{"--variables", `{"a":"1","a":"2"}`},
		{"--variables", `{"message":{}}`},
		{"--var", "a=1"},
		{"--var", "a=true"},
		{"--var", "noequals"},
	}
	for pair in bad {
		o, refusal := directrun.parse_run({
			"--store", "/s", "--run-id", "1", "--catalog-snapshot", "0123456789abcdef0123456789abcdef/w/1",
			pair[0], pair[1],
		})
		testing.expect_value(t, refusal.code, directrun.Code.None)
		v := new(Direct_Variables)
		testing.expect_value(t, direct_load_variables(&o, v), 2)
		direct_release_variables(v)
		free(v)
	}
}
