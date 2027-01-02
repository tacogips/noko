package wrike_direct

import "core:encoding/json"
import "core:mem"
import "core:strings"
import req "../request"
import spec "../../spec"
import wire "../../wire"

// The request and selection borrow input for this call. The generated
// document and variables borrow the caller's arena until reset or destruction.
// Discard both strings on failure.
build :: proc(r: req.Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool) {
	if !req.valid(r) {return "", "", false}
	row := spec.get(r.op)
	syntax, refs, defaults := "($id: ID!)", "(id: $id)", "id"
	if spec.listing(r.op) {
		syntax, refs, defaults = "($scope: ScopeInput!)", "(scope: $scope)", "id title"
		if r.op == .Attachments_List {defaults = "id name"}
		if r.op == .Tasks_List {
			syntax, refs = "($scope: ScopeInput!, $page: PageInput)", "(scope: $scope, page: $page)"
		}
	} else if r.op == .Attachments_Download {
		syntax, refs, defaults = "($id: ID!, $destination: String!)", "(id: $id, destination: $destination)", "path byteCount contentType"
	}
	fields := selection if selection != "" else defaults
	wrapping := r.op == .Tasks_List
	doc, de := strings.concatenate({"query ", syntax, " { ", row.field, refs,
		" { nodes { " if wrapping else " { ", fields,
		" } pageInfo { resultCount nextPageToken } } }" if wrapping else " } }"}, allocator)
	if de != nil {return "", "", false}
	vars := wire.Buffer{}
	vars.data.allocator = allocator
	write_json := proc(b: ^wire.Buffer, name, value: string, comma := false) {
		encoded, err := json.marshal(value, {}, b.data.allocator)
		if err != nil {b.failed = true; return}
		if comma {wire.put(b, ",")}
		wire.put(b, "\"", name, "\":", string(encoded))
	}
	wire.put(&vars, "{")
	if spec.listing(r.op) {
		kind := ""
		#partial switch r.target.kind {
		case .Account: kind = "accountId"
		case .Folder: kind = "folderId"
		case .Project: kind = "projectId"
		case .Space: kind = "spaceId"
		case .Task: kind = "taskId"
		case: return "", "", false
		}
		wire.put(&vars, "\"scope\":{")
		write_json(&vars, kind, r.target.id)
		wire.put(&vars, "}")
		if r.page_size > 0 || r.cursor != "" {
			wire.put(&vars, ",\"page\":{")
			if r.page_size > 0 {
				encoded, err := json.marshal(r.page_size, {}, allocator)
				if err != nil {return "", "", false}
				wire.put(&vars, "\"pageSize\":", string(encoded))
			}
			if r.cursor != "" {write_json(&vars, "nextPageToken", r.cursor, r.page_size > 0)}
			wire.put(&vars, "}")
		}
	} else {
		write_json(&vars, "id", r.target.id)
		if r.destination != "" {write_json(&vars, "destination", r.destination, true)}
	}
	wire.put(&vars, "}")
	return doc, string(vars.data[:]), !vars.failed
}
