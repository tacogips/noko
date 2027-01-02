#+build darwin
package main

// `noko graphql` and its alias `noko gql`: offline execution of one typed
// document over one explicit grant, and the SDL of one local profile. Argv,
// query file loading and printing live here. Execution is odin/graphdoc.
// Diagnostics are fixed text and never echo an operand.

import flowapi "../../flowapi"
import fg "../../flowgraph"
import flowrun "../../flowrun"
import graphdoc "../../graphdoc"
import graphdoc_local "../../graphdoc/local"
import gmc "../../graphmanagercli"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import gql "../../../vendor/odin-graphql/graphql"

GRAPHQL_USAGE :: "usage: noko graphql <execute|document|schema>\n"
GRAPHQL_HELP :: `usage: noko graphql <execute|document|schema>
noko gql is the same command family.

noko graphql execute|document SOURCE GRANT [--operation-name NAME] [--variables JSON]
  SOURCE is exactly one of --query TEXT, --document TEXT, --query-file PATH
  or --document-file PATH.
  GRANT is exactly one of --file FILE or --runtime N --store ROOT.
  --file is the read-only view of one local workflow file.
  --runtime reads one confirmed session receipt of one private store.
noko graphql schema [--runtime]
  Print the SDL of the file profile, or of the runtime profile.

Nothing is dialed, launched, resumed, repaired or written. The response
envelope is printed once. Exit 0 for data, 1 for errors, 2 for usage.
`

Graphql_Action :: enum u8 {
	Help,
	Schema,
	Execute,
}

// Every string is borrowed from argv.
Graphql_Options :: struct {
	action:           Graphql_Action,
	profile:          graphdoc.Profile,
	grant:            graphdoc.Grant,
	source_is_file:   bool,
	source:           string,
	operation_name:   Maybe(string),
	variables:        string,
	file, store_root: string,
	run_id:           u64,
}

// Match the borrowed tail literally. Every option is checked here, before any
// file is opened.
graphql_parse :: proc(tail: []string) -> (opts: Graphql_Options, ok: bool) {
	help_word :: proc(s: string) -> bool { return s == "--help" || s == "-h" }
	if len(tail) == 0 || (len(tail) == 1 && help_word(tail[0])) { return {}, true }
	action := tail[0]
	if action != "execute" && action != "document" && action != "schema" { return {}, false }
	if len(tail) == 2 && help_word(tail[1]) { return {}, true }
	if action == "schema" {
		if len(tail) == 1 { return {action = .Schema, profile = .File}, true }
		if len(tail) == 2 && tail[1] == "--runtime" { return {action = .Schema, profile = .Runtime}, true }
		return {}, false
	}

	Flag :: enum u8 { Query, Document, Query_File, Document_File, Operation_Name, Variables, File, Runtime, Store }
	seen: bit_set[Flag]
	values: [Flag]string
	if len(tail) % 2 != 1 { return {}, false }
	for i := 1; i + 1 < len(tail); i += 2 {
		flag: Flag
		switch tail[i] {
		case "--query":          flag = .Query
		case "--document":       flag = .Document
		case "--query-file":     flag = .Query_File
		case "--document-file":  flag = .Document_File
		case "--operation-name": flag = .Operation_Name
		case "--variables":      flag = .Variables
		case "--file":           flag = .File
		case "--runtime":        flag = .Runtime
		case "--store":          flag = .Store
		case:                    return {}, false
		}
		value := tail[i + 1]
		// A value that looks like an option is ambiguous.
		if flag in seen || len(value) == 0 || (len(value) >= 2 && value[:2] == "--") { return {}, false }
		seen += {flag}
		values[flag] = value
	}

	sources := 0
	for flag in ([]Flag{.Query, .Document, .Query_File, .Document_File}) {
		if flag not_in seen { continue }
		sources += 1
		opts.source = values[flag]
		opts.source_is_file = flag == .Query_File || flag == .Document_File
	}
	if sources != 1 || (opts.source_is_file && !fg.valid_path_arg(opts.source)) { return {}, false }
	opts.grant = graphdoc.grant_decide(.File in seen, .Runtime in seen, .Store in seen)
	switch opts.grant {
	case .Invalid:
		return {}, false
	case .File:
		opts.file = values[.File]
		if !fg.valid_path_arg(opts.file) { return {}, false }
	case .Runtime:
		id, id_ok := runhost.canonical_run_id(values[.Runtime])
		if !id_ok || !runhost.root_spelling_ok(values[.Store]) { return {}, false }
		opts.run_id, opts.store_root = id, values[.Store]
	}
	if .Operation_Name in seen { opts.operation_name = values[.Operation_Name] }
	if .Variables in seen {
		opts.variables = values[.Variables]
		if !graphdoc.variables_object_ok(opts.variables) { return {}, false }
	}
	opts.action = .Execute
	return opts, true
}

@(private = "file")
graphql_write :: proc(text: string) -> int {
	if pdfcli.write_all(.Out, text) && pdfcli.write_all(.Out, "\n") { return 0 }
	return graphql_fail("write_failed")
}

@(private = "file")
graphql_fail :: proc(code: string) -> int {
	_ = pdfcli.write_all(.Err, "noko: graphql: ")
	_ = pdfcli.write_all(.Err, code)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
graphql_local_code :: proc(err: graphdoc.Local_Error) -> string {
	switch err {
	case .Invalid_Target, .Input_Unavailable: return "input_unavailable"
	case .Invalid_Request:                    return "invalid_request"
	case .Input_Limit:                        return "input_limit"
	case .Input_Rejected:                     return "input_rejected"
	case .Out_Of_Memory:                      return "out_of_memory"
	case .None, .Attempt_Spent, .Internal:    return "internal"
	}
	return "internal"
}

// Entry for argv after `graphql` or `gql`.
graphql_main :: proc(tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	// The historical manager commands have their own grammar and help.
	if len(tail) > 0 {
		if _, manager := gmc.action_of(tail[0]); manager { return graphql_manager_main(tail[0], tail[1:]) }
	}
	opts, ok := graphql_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, GRAPHQL_USAGE)
		return 2
	}
	switch opts.action {
	case .Help:
		return 0 if pdfcli.write_all(.Out, GRAPHQL_HELP) else graphql_fail("write_failed")
	case .Schema:
		text, err := graphdoc.profile_sdl(opts.profile, context.allocator)
		if err != .None { return graphql_fail(graphql_local_code(err)) }
		defer graphdoc.destroy_sdl(&text, context.allocator)
		return graphql_write(text)
	case .Execute:
		return graphql_execute(opts)
	}
	return graphql_fail("internal")
}

@(private = "file")
graphql_execute :: proc(opts: Graphql_Options) -> int {
	document := opts.source
	source: []u8
	defer delete(source)
	if opts.source_is_file {
		buf, n, st := flowapi.read_local_source(opts.source, context.allocator)
		switch st {
		case .Ok:
		case .Io:            return graphql_fail("input_unavailable")
		case .Limit:         return graphql_fail("input_limit")
		case .Out_Of_Memory: return graphql_fail("out_of_memory")
		}
		source = buf
		document = string(buf[:n])
	}
	target: graphdoc.Target
	if opts.grant == .File {
		target = graphdoc.File_Target{path = opts.file}
	} else {
		target = graphdoc_local.runtime_target(opts.store_root, opts.run_id)
	}
	request := graphdoc.Request{document = document, operation_name = opts.operation_name, variables = opts.variables}
	response, err := graphdoc.execute_graphql_document(target, request, context.allocator)
	if err != .None { return graphql_fail(graphql_local_code(err)) }
	defer gql.destroy_response(&response, context.allocator)
	if code := graphql_write(string(response.body)); code != 0 { return code }
	return 0 if response.outcome == .Data else 1
}
