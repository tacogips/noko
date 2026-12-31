#+build darwin
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import file "../../connectors/documentocr/policy"
import ga "../../connectors/googleanalytics"
import spec "../../connectors/googleanalytics/spec"
import effects "../../connectors/soceffects"

@(private)
Google_Analytics_Document :: struct {
	schema, files, plan, delete: bool,
	role: spec.Role,
	source, variables, account, grant: string,
	apply, confirm: string,
	reads: [2]string,
	related: [spec.MAX_ROOTS-1]string,
	read_count, related_count: int,
}

@(private)
googleanalytics_parse_graphql :: proc(args: []string) -> (Google_Analytics_Document, bool) {
	if len(args) < 3 do return {}, false
	r: Google_Analytics_Document
	start := 2
	switch args[0] {
	case "schema": r.schema, start = true, 1
	case "query-file": r.files = true
	case "query":
	case: return {}, false
	}
	if !r.schema {
		r.source = args[1]
		if r.source == "" || len(r.source) > spec.MAX_DOCUMENT do return {}, false
	}
	i := start
	for i < len(args) {
		flag := args[i]
		i += 1
		switch flag {
		case "--plan":
			if r.plan || r.schema do return {}, false
			r.plan = true
			continue
		case "--allow-delete":
			if r.delete || r.schema do return {}, false
			r.delete = true
			continue
		}
		if i == len(args) || args[i] == "" do return {}, false
		value := args[i]
		i += 1
		if flag != "--role" && r.schema do return {}, false
		switch flag {
		case "--role":
			if r.role != .Invalid do return {}, false
			r.role = googleanalytics_role(value)
			if r.role == .Invalid do return {}, false
		case "--variables", "--variables-file":
			if r.variables != "" || r.files != (flag == "--variables-file") || len(value) > spec.MAX_DOCUMENT do return {}, false
			r.variables = value
		case "--read-grant":
			if !r.files || r.read_count == len(r.reads) do return {}, false
			for prior in r.reads[:r.read_count] {
				if prior == value do return {}, false
			}
			r.reads[r.read_count] = value
			r.read_count += 1
		case "--account":
			if r.account != "" || !auth.valid_name(value) do return {}, false
			r.account = value
		case "--grant":
			if r.grant != "" || spec.resolve(value) == 0 do return {}, false
			r.grant = value
		case "--related-grant":
			if r.related_count == len(r.related) do return {}, false
			operation, separator, account := strings.partition(value, "@")
			if separator == "" || spec.resolve(operation) == 0 || !auth.valid_name(account) do return {}, false
			for prior in r.related[:r.related_count] {
				other, _, _ := strings.partition(prior, "@")
				if other == operation do return {}, false
			}
			r.related[r.related_count] = value
			r.related_count += 1
		case "--apply":
			if r.apply != "" do return {}, false
			r.apply = value
		case "--confirm":
			if r.confirm != "" do return {}, false
			r.confirm = value
		case: return {}, false
		}
	}
	if r.role == .Invalid do return {}, false
	if r.schema do return r, true
	if r.account == "" || r.grant == "" || (r.apply == "") != (r.confirm == "") || r.apply != "" && r.plan do return {}, false
	if r.files {
		if r.variables == "" {
			if r.read_count != 1 || r.reads[0] != r.source do return {}, false
		} else {
			if r.read_count != 2 || r.source == r.variables do return {}, false
			if !((r.reads[0] == r.source && r.reads[1] == r.variables) ||
			     (r.reads[1] == r.source && r.reads[0] == r.variables)) do return {}, false
		}
	}
	return r, true
}

@(private)
googleanalytics_document_file :: proc(path: string, a: mem.Allocator) -> (string, bool) {
	absolute := path
	if !strings.has_prefix(absolute, "/") {
		cwd, error := os.get_working_directory(a)
		if error != nil do return "", false
		joined, allocation := strings.concatenate({cwd, "/", path}, a)
		if allocation != nil do return "", false
		absolute = joined
	}
	bytes, _, read := file.read_file(absolute, spec.MAX_DOCUMENT, a)
	return string(bytes), read
}

@(private)
googleanalytics_graphql :: proc(args: []string, a: mem.Allocator) -> int {
	r, parsed := googleanalytics_parse_graphql(args)
	if !parsed do return service_error("{\"errors\":[{\"message\":\"Invalid GraphQL command or grant\"}]}\n", 2)
	if r.schema {
		out, err := make([]u8, spec.MAX_DOCUMENT, a)
		if err != nil do return 1
		n, ok := ga.schema(r.role, out)
		if !ok do return 1
		return help_write(string(out[:n]))
	}
	document_path, variables_path := "", ""
	if r.files {
		document_path, variables_path = r.source, r.variables
		source, read := googleanalytics_document_file(r.source, a)
		if !read do return service_error("{\"errors\":[{\"message\":\"Document file refused\"}]}\n", 2)
		r.source = source
		if r.variables != "" {
			variables, read_vars := googleanalytics_document_file(r.variables, a)
			if !read_vars do return service_error("{\"errors\":[{\"message\":\"Variables file refused\"}]}\n", 2)
			r.variables = variables
		}
	}
	document, diagnostic := ga.parse_document(r.source, r.variables, r.role, a)
	switch diagnostic {
	case .Unsupported: return service_error("{\"errors\":[{\"message\":\"Unsupported Analytics operation\"}]}\n", 2)
	case .Tier: return service_error("{\"errors\":[{\"message\":\"Analytics tier refused\"}]}\n", 2)
	case .Invalid: return service_error("{\"errors\":[{\"message\":\"Invalid Analytics document\"}]}\n", 2)
	case .Ok:
	}
	first := spec.get(document.roots[0].operation)
	if first.name != r.grant do return 2
	commands: [spec.MAX_ROOTS]ga.Command
	used: [spec.MAX_ROOTS-1]bool
	for root, i in document.roots[:document.count] {
		cmd := ga.Command{mode = .Read, id = root.operation, account = r.account, operands = root.operands}
		row := spec.get(root.operation)
		if row.id != first.id {
			cmd.account = ""
			for related, j in r.related[:r.related_count] {
				name, _, account := strings.partition(related, "@")
				if name == row.name {
					used[j], cmd.account = true, account
					break
				}
			}
			if cmd.account == "" do return 2
		}
		if document.mutation {
			cmd.mode = .Plan if r.plan else .Apply
			cmd.source_binding = ga.digest({"noko.googleanalytics.document.v1", document_path, variables_path, r.source, r.variables})
			cmd.deletion = row.effect == .Delete
			cmd.assertion = root.confirmation
			if cmd.deletion != r.delete || r.plan == (r.apply != "") || r.related_count != 0 do return 2
			if cmd.mode == .Apply {
				if !ga.parse_hex(r.apply, cmd.approval.id[:]) || !ga.parse_hex(r.confirm, cmd.approval.confirm[:]) do return 2
				if cmd.deletion && cmd.assertion == "" do return 2
			}
		} else if r.plan || r.apply != "" || r.delete {
			return 2
		}
		if !ga.preflight(cmd, a) do return 2
		commands[i] = cmd
	}
	for checked in used[:r.related_count] {
		if !checked do return 2
	}
	if document.mutation do return googleanalytics_direct(commands[0], a)
	out, allocated := make([]u8, spec.MAX_REPLY, a)
	if allocated != nil do return 1
	posix.signal(.SIGINT, googleanalytics_signal)
	posix.signal(.SIGTERM, googleanalytics_signal)
	h: Google_Analytics_Host
	opened := googleanalytics_open(&h, a, false, false, false, time.tick_add(time.tick_now(), 30*time.Second))
	code := 2
	result: effects.Outcome
	if opened do code, result = ga.run_document_reads(&h.host, commands[:document.count], document, out, context.allocator)
	if !googleanalytics_close(&h) do return 1
	if code != 0 do return service_error("{\"errors\":[{\"message\":\"Analytics read failed or was refused\"}]}\n", code)
	return help_write(string(out[:result.written]))
}
