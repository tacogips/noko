package wrike

import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import "reader"
import "spec"
import "wire"
import "writer"
import "admin"

direct_request :: proc(s: ^spec.Selection) -> (reader.Request, bool) {
	if s == nil || s.mode != .Read {return {}, false}
	r := reader.Request{op = s.op}
	if spec.listing(s.op) {
		for option in ([?]spec.Option{.Tenant, .Folder, .Project, .Space, .Task}) {
			if !s.seen[option] {continue}
			if r.target.kind != .Invalid {return {}, false}
			kind := spec.Target_Kind.Invalid
			#partial switch option {
			case .Tenant: kind = .Account
			case .Folder: kind = .Folder
			case .Project: kind = .Project
			case .Space: kind = .Space
			case .Task: kind = .Task
			}
			r.target = {kind, s.options[option]}
		}
		if s.seen[.ID] {return {}, false}
	} else {
		for option in ([?]spec.Option{.Tenant, .Folder, .Project, .Space, .Task}) {
			if s.seen[option] {return {}, false}
		}
		kind := spec.Target_Kind.Invalid
		#partial switch s.op {
		case .Tasks_Get: kind = .Task
		case .Folders_Get: kind = .Folder
		case .Attachments_Get, .Attachments_Download: kind = .Attachment
		}
		r.target = {kind, s.options[.ID]}
	}
	if s.seen[.Page_Size] {
		value, good := strconv.parse_uint(s.options[.Page_Size], 10)
		if !good || value < 1 || value > spec.MAX_PAGE_SIZE {return {}, false}
		r.page_size = int(value)
	}
	r.cursor, r.destination = s.options[.Cursor], s.options[.Destination]
	return r, reader.valid(r) && (r.destination != "") == s.seen[.Sink_Grant] &&
	       (r.destination == "" || r.destination == s.options[.Sink_Grant] && safe_path(r.destination))
}

@(private)
ids :: proc(text: string, allocator: mem.Allocator) -> ([]string, bool) {
	if text == "" {return nil, true}
	parts, err := strings.split(text, ",", allocator)
	if err != nil || len(parts) > writer.MAX_LIST {return nil, false}
	for part in parts {if !spec.identifier(part) {return nil, false}}
	return parts, true
}

mutation_from :: proc(s: ^spec.Selection, allocator: mem.Allocator, workflow: Workflow_Preview = {}) -> (Mutation, bool) {
	if s == nil || !(s.mode == .Plan || s.mode == .Apply) {return {}, false}
	o := s.options
	m := Mutation{account = s.account, host = o[.Host], reader_account = o[.Reader], workflow = workflow}
	if s.seen[.Reader_Grant] {
		m.reader_grant = spec.resolve(o[.Reader_Grant])
		if m.reader_grant == .Invalid {return {}, false}
	}
	if s.op == .Groups_Delete {
		for option in ([?]spec.Option{.ID, .Folder, .Task, .Parent, .Title, .Description, .Task_Status, .Importance,
		                             .Responsible, .Follower, .Add_Responsible, .Remove_Responsible, .Custom_Status,
		                             .Share, .Add_Share, .Remove_Share, .Correlation}) {
			if s.seen[option] {return {}, false}
		}
		m.effect = admin.Group_Removal{o[.Group], o[.Confirm_Group]}
		return m, mutation_valid(&m, allocator)
	}
	if s.seen[.Group] || s.seen[.Confirm_Group] {return {}, false}
	target_option: spec.Option
	kind := spec.Target_Kind.Folder
	#partial switch s.op {
	case .Tasks_Create, .Folders_Update: target_option = .Folder
	case .Tasks_Update: target_option, kind = .Task, .Task
	case .Folders_Create: target_option = .Parent
	case: return {}, false
	}
	for option in ([?]spec.Option{.ID, .Folder, .Task, .Parent}) {
		if s.seen[option] != (option == target_option) {return {}, false}
	}
	c := writer.Change{
		op = s.op, target = {kind, o[target_option]}, title = o[.Title], status = o[.Task_Status],
		importance = o[.Importance], custom_status = o[.Custom_Status], correlation = o[.Correlation],
	}
	if s.seen[.Description] {c.description = o[.Description]}
	for field in ([?]struct {into: ^[]string, option: spec.Option}{
		{&c.responsibles, .Responsible}, {&c.followers, .Follower}, {&c.add_responsibles, .Add_Responsible},
		{&c.remove_responsibles, .Remove_Responsible}, {&c.shares, .Share}, {&c.add_shares, .Add_Share},
		{&c.remove_shares, .Remove_Share},
	}) {
		parsed, ok := ids(o[field.option], allocator)
		if !ok {return {}, false}
		field.into^ = parsed
	}
	m.effect = c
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
