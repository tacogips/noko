package wrike

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "operands"
import "spec"
import "wire"

direct_request :: operands.direct_request

mutation_from :: proc(s: ^spec.Selection, allocator: mem.Allocator, workflow: Workflow_Preview = {}) -> (Mutation, bool) {
	effect, parsed := operands.effect_from(s, allocator)
	if !parsed {return {}, false}
	o := s.options
	m := Mutation{account = s.account, host = o[.Host], reader_account = o[.Reader], workflow = workflow, effect = effect}
	if s.seen[.Reader_Grant] {
		m.reader_grant = spec.resolve(o[.Reader_Grant])
		if m.reader_grant == .Invalid {return {}, false}
	}
	return m, mutation_valid(&m, allocator)
}

// The historical "operation" form takes the operation's argument object.
// Construct fixed variable declarations and references from the closed row.
operation_document :: proc(op: spec.ID, select, variables: string, a: mem.Allocator) -> (string, bool) {
	if spec.get(op).role != .Reader {return "", false}
	args: json.Object
	if variables != "" {
		value, valid := wire.parse(variables, spec.MAX_DOCUMENT, a)
		object, is_object := value.(json.Object)
		if !valid || !is_object {return "", false}
		args = object
	}
	known := [?]struct {name, kind: string}{
		{"id", "ID!"}, {"destination", "String!"}, {"scope", "ScopeInput"}, {"page", "PageInput"},
		{"status", "TaskStatus"}, {"importance", "TaskImportance"}, {"title", "String"},
		{"responsibles", "[ID!]"}, {"subTasks", "Boolean"}, {"descendants", "Boolean"},
		{"permalink", "String"}, {"deleted", "Boolean"}, {"metadata", "String"},
		{"start", "String"}, {"end", "String"}, {"versions", "Boolean"}, {"withUrls", "Boolean"},
		{"createdDate", "String"},
	}
	defs, refs: wire.Buffer
	defs.data.allocator, refs.data.allocator = a, a
	count := 0
	for arg in known {
		if arg.name not_in args {continue}
		wire.put(&defs, "(" if count == 0 else ",", "$", arg.name, ":", arg.kind)
		wire.put(&refs, "(" if count == 0 else ",", arg.name, ":$", arg.name)
		count += 1
	}
	if count != len(args) {return "", false}
	if count != 0 {
		wire.put(&defs, ")")
		wire.put(&refs, ")")
	}
	if defs.failed || refs.failed {return "", false}
	field := spec.get(op).field
	defaults := "id title"
	#partial switch op {
	case .Attachments_Get, .Attachments_List: defaults = "id name"
	case .Attachments_Download: defaults = "path byteCount contentType"
	}
	wrap := op == .Tasks_List
	doc, err := strings.concatenate({"query ", string(defs.data[:]), " { ", field, string(refs.data[:]),
		" { nodes { " if wrap else " { ", select if select != "" else defaults,
		" } pageInfo { resultCount nextPageToken } } }" if wrap else " } }"}, a)
	return doc, err == nil
}
