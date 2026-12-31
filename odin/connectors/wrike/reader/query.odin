package wrike_reader

import "core:encoding/json"
import "core:mem"
import "core:strings"
import gql "../../../../vendor/odin-graphql/graphql"
import "../spec"
import "../wire"

Authorize :: proc(rawptr, Request) -> bool
Resolve :: proc(rawptr, Request, mem.Allocator) -> (gql.Value, bool)

// A local document interpreter. Authorize is called on every expanded root
// before Resolve is called. Query errors carry no partial output to callers.
Query :: struct {
	document, operation, variables, tenant: string,
	grants: [spec.ID]bool,
	single: bool,
	max_result: int,
	ctx: rawptr,
	authorize: Authorize,
	resolve: Resolve,
}

@(private)
Interpreter :: struct {
	query: ^Query,
	download: bool,
	admitted, dispatched: int,
}

@(private)
arg :: proc(v: gql.Value, key: string) -> gql.Value {
	result, _ := gql.value_get(v, key)
	return result
}

@(private)
boolean :: proc(v: gql.Value, key: string) -> Maybe(bool) {
	x := arg(v, key)
	if x.kind == .Bool {return x.b}
	return nil
}

@(private)
decode_request :: proc(op: spec.ID, args: gql.Value, tenant: string) -> (Request, bool) {
	r := Request{op = op}
	if spec.listing(op) {
		scope := arg(args, "scope")
		r.target = {.Account, tenant}
		if scope.kind == .Object {
			count := 0
			for field in scope.fields {
				if field.value.kind == .Absent || field.value.kind == .Null {continue}
				count += 1
				r.target.id = field.value.s
				switch field.name {
				case "accountId": r.target.kind = .Account
				case "folderId": r.target.kind = .Folder
				case "projectId": r.target.kind = .Project
				case "spaceId": r.target.kind = .Space
				case "taskId": r.target.kind = .Task
				case: return {}, false
				}
			}
			if count != 1 {return {}, false}
		}
	} else {
		r.target.id = arg(args, "id").s
		#partial switch op {
		case .Tasks_Get: r.target.kind = .Task
		case .Folders_Get: r.target.kind = .Folder
		case .Attachments_Get, .Attachments_Download: r.target.kind = .Attachment
		case: return {}, false
		}
	}
	page := arg(args, "page")
	if size := arg(page, "pageSize"); size.kind == .Int {
		if size.i < 1 || size.i > spec.MAX_PAGE_SIZE {return {}, false}
		r.page_size = int(size.i)
	}
	r.cursor = arg(page, "nextPageToken").s
	r.destination = arg(args, "destination").s
	r.filters = {
		status = arg(args, "status").s, importance = arg(args, "importance").s,
		title = arg(args, "title").s, permalink = arg(args, "permalink").s,
		metadata = arg(args, "metadata").s, start = arg(arg(args, "updatedDate"), "start").s,
		end = arg(arg(args, "updatedDate"), "end").s,
		created_date = arg(args, "createdDate").s, sub_tasks = boolean(args, "subTasks"),
		descendants = boolean(args, "descendants"), deleted = boolean(args, "deleted"),
		versions = boolean(args, "versions"), with_urls = boolean(args, "withUrls"),
	}
	if list := arg(args, "responsibles"); list.kind == .List {
		if gql.list_was_implicit(list) || len(list.items) == 0 {return {}, false}
		values, err := make([]string, len(list.items), context.temp_allocator)
		if err != nil {return {}, false}
		for item, i in list.items {values[i] = item.s}
		r.filters.responsibles = values
	}
	return r, valid(r)
}

@(private)
authorize_query :: proc(host, _: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	w := (^Interpreter)(host)
	q := w.query
	op := spec.resolve(field, true)
	if kind != .Query || op == .Invalid || !q.grants[op] || w.download ||
	   op == .Attachments_Download && w.admitted != 0 {return .Deny}
	r, ok := decode_request(op, args, q.tenant)
	if !ok || !q.authorize(q.ctx, r) {return .Deny}
	w.admitted += 1
	w.download = op == .Attachments_Download
	return .Allow
}

@(private)
resolve_query :: proc(host, _: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value,
                      arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	w := (^Interpreter)(host)
	q := w.query
	op := spec.resolve(field, true)
	if kind != .Query || op == .Invalid || !q.grants[op] {return {}, .Failed}
	r, valid := decode_request(op, args, q.tenant)
	if !valid {return {}, .Failed}
	w.dispatched += 1
	if q.resolve == nil {return gql.v_null(), .None}
	res, ok := q.resolve(q.ctx, r, arena)
	return res, .None if ok else .Failed
}

execute :: proc(q: ^Query, allocator := context.allocator) -> ([]u8, bool) {
	if q == nil || q.authorize == nil || q.document == "" || len(q.document) > spec.MAX_DOCUMENT ||
	   len(q.variables) > spec.MAX_DOCUMENT || q.operation != "" && !spec.identifier(q.operation) {
		return nil, false
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = scratch
	// Validate and embed actual JSON variables without concatenating raw syntax.
	variables: json.Value
	if q.variables != "" {
		vars, valid := wire.parse(q.variables, spec.MAX_DOCUMENT, scratch)
		if _, object := vars.(json.Object); !valid || !object {return nil, false}
		variables = vars
	}
	envelope := struct {
		query: string,
		operationName: string `json:",omitempty"`,
		variables: json.Value `json:",omitempty"`,
	}{q.document, q.operation, variables}
	body, err := json.marshal(envelope, {}, scratch)
	if err != nil {return nil, false}
	w := Interpreter{query = q}
	limits := gql.default_limits()
	limits.body_bytes, limits.document_bytes = 8 * spec.MAX_DOCUMENT, spec.MAX_DOCUMENT
	limits.depth, limits.root_fields = 8, 1 if q.single else 10
	limits.response_bytes = spec.MAX_BODY
	if q.max_result > 0 {limits.response_bytes = min(q.max_result, limits.response_bytes)}
	server, mount_error := gql.mount({types = types[:], queries = query_roots[:]}, authorize_query, &w, limits)
	if mount_error != .None {return nil, false}
	answer, executed := gql.execute_json(&server, nil, body, limits, allocator)
	defer gql.destroy_response(&answer, allocator)
	// A dry execution deliberately returns null; a non-null result's output
	// failure comes after all roots and selections have been validated.
	if executed != .None || w.admitted == 0 || w.dispatched == 0 && answer.outcome != .Data {return nil, false}
	if q.resolve == nil {return nil, true}
	if answer.outcome != .Data {return nil, false}
	encoded, err_copy := make([]u8, len(answer.body), allocator)
	if err_copy != nil {return nil, false}
	copy(encoded, answer.body)
	return encoded, true
}

// Constructs a direct operation with variables, keeping operand bytes out of
// GraphQL syntax. The same closed schema checks a direct --select as a document.
direct :: proc(r: Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool) {
	if !valid(r) {return "", "", false}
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

// Shape validation uses the same closed interpreter as execution, without
// supplying a resolver or opening an account.
validate :: proc(q: Query, sink_grant: string, allocator := context.allocator) -> bool {
	found: bool
	probe := q
	probe.tenant = "tenant"
	probe.ctx = &found
	probe.resolve = nil
	probe.authorize = proc(ctx: rawptr, request: Request) -> bool {
		if request.op != .Attachments_Download {return true}
		(^bool)(ctx)^ = true
		return spec.safe_path(request.destination)
	}
	_, ok := execute(&probe, allocator)
	return ok && found == (sink_grant != "")
}
