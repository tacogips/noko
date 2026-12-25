#+test
#+build darwin
package main

import "core:testing"
import graphdoc "../../graphdoc"

@(test)
graphql_parse_accepts_actions_sources_and_grants :: proc(t: ^testing.T) {
	for action in ([]string{"execute", "document"}) {
		for source in ([]string{"--query", "--document", "--query-file", "--document-file"}) {
			opts, ok := graphql_parse({action, source, "q", "--file", "w.json"})
			testing.expect(t, ok, source)
			testing.expect_value(t, opts.action, Graphql_Action.Execute)
			testing.expect_value(t, opts.grant, graphdoc.Grant.File)
			testing.expect_value(t, opts.source_is_file, source == "--query-file" || source == "--document-file")
		}
	}
	opts, ok := graphql_parse({"execute", "--store", "/s", "--query", "q", "--runtime", "7", "--operation-name", "A", "--variables", "{}"})
	testing.expect(t, ok)
	testing.expect_value(t, opts.grant, graphdoc.Grant.Runtime)
	testing.expect_value(t, opts.run_id, u64(7))
	testing.expect_value(t, opts.operation_name.? or_else "", "A")
	for tail in ([][]string{{}, {"--help"}, {"-h"}, {"execute", "--help"}, {"schema", "-h"}}) {
		help, help_ok := graphql_parse(tail)
		testing.expect(t, help_ok && help.action == .Help)
	}
	file, file_ok := graphql_parse({"schema"})
	testing.expect(t, file_ok && file.action == .Schema && file.profile == .File)
	run, run_ok := graphql_parse({"schema", "--runtime"})
	testing.expect(t, run_ok && run.action == .Schema && run.profile == .Runtime)
}

@(test)
graphql_parse_refuses_ambiguous_forms :: proc(t: ^testing.T) {
	refused := [][]string {
		{"session", "7"},
		{"inspect-session", "7"},
		{"workflow-session", "7"},
		{"session-health", "7"},
		{"session-progress", "7"},
		{"manager-session", "m"},
		{"execute"},
		{"execute", "--query", "q"},
		{"execute", "--file", "f"},
		{"execute", "--query", "q", "--document", "q", "--file", "f"},
		{"execute", "--query", "q", "--query", "q", "--file", "f"},
		{"execute", "--query", "q", "--file", "f", "--file", "f"},
		{"execute", "--query", "q", "--file", "f", "--runtime", "7"},
		{"execute", "--query", "q", "--file", "f", "--store", "/s"},
		{"execute", "--query", "q", "--runtime", "7"},
		{"execute", "--query", "q", "--store", "/s"},
		{"execute", "--query", "q", "--runtime", "07", "--store", "/s"},
		{"execute", "--query", "q", "--runtime", "0", "--store", "/s"},
		{"execute", "--query", "q", "--runtime", "7", "--store", "s"},
		{"execute", "--query", "", "--file", "f"},
		{"execute", "--query", "q", "--file", "f", "--operation-name", ""},
		{"execute", "--query", "q", "--file", "f", "--operation-name", "--variables"},
		{"execute", "--query", "q", "--file", "f", "extra"},
		{"execute", "--query", "q", "--file", "f", "--session-store", "/s"},
		{"execute", "--query", "q", "--file", "f", "--help"},
		{"schema", "--file", "f"},
		{"schema", "--runtime", "7"},
		{"--query", "q", "--file", "f"},
	}
	for tail, i in refused {
		_, ok := graphql_parse(tail)
		testing.expectf(t, !ok, "form %d was accepted", i)
	}
}

@(test)
graphql_variables_must_be_one_object :: proc(t: ^testing.T) {
	for text in ([]string{`{}`, ` {"o":2} `, `{"a":{"b":["}"]}}`, `{"a":"\"}"}`}) {
		testing.expect(t, graphdoc.variables_object_ok(text), text)
	}
	for text in ([]string{``, ` `, `[]`, `null`, `1`, `{`, `{} {}`, `{},"operationName":"B"`, `{"a":"}`}) {
		testing.expect(t, !graphdoc.variables_object_ok(text), text)
	}
}
