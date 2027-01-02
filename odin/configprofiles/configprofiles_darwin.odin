#+build darwin
package configprofiles

// The GraphQL adapter of profile catalog management. One launch grant mounts
// one root field. A request is admitted in two steps. `admit` validates the
// whole document through the pinned engine with a resolver that has no effect.
// `run` performs the one localconfig operation and writes the selected
// snapshot into storage reserved before the change. Nothing here owns a
// socket, a token or a principal.

import "core:encoding/json"
import "core:mem"
import vmem "core:mem/virtual"
import localconfig "../localconfig"
import gql "../../vendor/odin-graphql/graphql"

// Deepest admitted JSON nesting: envelope, variables, input and its members.
MAX_BODY_DEPTH :: 4
@(private)
PLACEHOLDER_QUERY :: "configurationUnavailable"
@(private)
INPUT_TYPE :: "ProfileConfigurationInput"
@(private)
OUTPUT_TYPE :: "Configuration"

Grant :: enum u8 {
	None,
	Read,
	Create,
	Switch,
	Remove,
}

grant_of :: proc(word: string) -> Grant {
	switch word {
	case "read": return .Read
	case "create-profile": return .Create
	case "switch-profile": return .Switch
	case "remove-profile": return .Remove
	}
	return .None
}

grant_field :: proc(g: Grant) -> string {
	switch g {
	case .Read: return "configuration"
	case .Create: return "createProfileConfiguration"
	case .Switch: return "switchProfileConfiguration"
	case .Remove: return "removeProfileConfiguration"
	case .None:
	}
	return ""
}

Selected :: enum u8 {
	Profile,
	Revision,
	Profiles,
}

@(private)
selected_name :: proc(s: Selected) -> string {
	switch s {
	case .Profile: return "profile"
	case .Revision: return "revision"
	case .Profiles: return "profiles"
	}
	return ""
}

// One admitted request. It owns bounded copies and borrows nothing.
Request :: struct {
	grant:             Grant,
	selected:          [3]Selected,
	selected_count:    int,
	input_valid:       bool,
	expected_revision: i64,
	expected_profile:  localconfig.Profile_Name,
	name:              localconfig.Profile_Name,
	probes:            int,
}

@(private)
Schema :: struct {
	output:    [3]gql.Field_Def,
	input:     [3]gql.Input_Field,
	args:      [1]gql.Input_Field,
	types:     [2]gql.Type_Def,
	queries:   [1]gql.Root,
	mutations: [1]gql.Root,
	schema:    gql.Schema,
}

@(private)
schema_init :: proc(s: ^Schema, grant: Grant) {
	s^ = {}
	s.output = {
		{name = "profile", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("Int")},
		{name = "profiles", type = gql.ty_nn_list_nn_items("String")},
	}
	s.types[0] = {name = OUTPUT_TYPE, kind = .Object, fields = s.output[:]}
	count := 1
	if grant == .Read {
		s.queries[0] = {name = grant_field(grant), result = gql.ty_nn(OUTPUT_TYPE), resolve = probe_resolve}
		s.schema = {types = s.types[:count], queries = s.queries[:]}
		return
	}
	s.input = {
		{name = "expectedRevision", type = gql.ty_nn("Int")},
		{name = "expectedProfile", type = gql.ty_nn("String")},
		{name = "name", type = gql.ty_nn("String")},
	}
	s.types[1] = {name = INPUT_TYPE, kind = .Input_Object, inputs = s.input[:]}
	count = 2
	s.args[0] = {name = "input", type = gql.ty_nn(INPUT_TYPE)}
	// The engine needs a query root. This one always denies.
	s.queries[0] = {name = PLACEHOLDER_QUERY, result = gql.ty("String"), resolve = probe_resolve}
	s.mutations[0] = {name = grant_field(grant), args = s.args[:], result = gql.ty_nn(OUTPUT_TYPE), resolve = probe_resolve}
	s.schema = {types = s.types[:count], queries = s.queries[:], mutations = s.mutations[:]}
}

@(private)
authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	req := cast(^Request)host
	if req == nil || principal == nil {return .Deny}
	want := gql.Op_Kind.Query if req.grant == .Read else gql.Op_Kind.Mutation
	return .Allow if kind == want && field == grant_field(req.grant) else .Deny
}

// Record the coerced input and answer with the fixed probe snapshot.
@(private)
probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	req := cast(^Request)host
	if req == nil || principal == nil || field != grant_field(req.grant) || req.probes != 0 {return {}, .Failed}
	req.probes += 1
	if req.grant != .Read {
		input, has := gql.value_get(args, "input")
		if !has {return {}, .Failed}
		revision, has_revision := gql.value_get(input, "expectedRevision")
		expected, has_expected := gql.value_get(input, "expectedProfile")
		name, has_name := gql.value_get(input, "name")
		if !has_revision || !has_expected || !has_name || revision.kind != .Int || expected.kind != .String || name.kind != .String {
			return {}, .Failed
		}
		expected_ok, name_ok: bool
		req.expected_revision = revision.i
		req.expected_profile, expected_ok = localconfig.profile_name(expected.s)
		req.name, name_ok = localconfig.profile_name(name.s)
		req.input_valid = expected_ok && name_ok && revision.i >= 0 && revision.i <= localconfig.CATALOG_MAX_REVISION
	}
	fields, fields_err := make([]gql.Field_Value, 3, arena)
	items, items_err := make([]gql.Value, 1, arena)
	if fields_err != nil || items_err != nil {return {}, .Failed}
	items[0] = gql.v_str(localconfig.CATALOG_DEFAULT_PROFILE)
	fields[0] = {name = "profile", value = gql.v_str(localconfig.CATALOG_DEFAULT_PROFILE)}
	fields[1] = {name = "revision", value = gql.v_int(0)}
	fields[2] = {name = "profiles", value = gql.v_list(items)}
	return gql.v_obj(fields), .None
}

// Bounded writer over reserved storage. ok turns false instead of truncating.
@(private)
Writer :: struct {
	dst: []u8,
	n:   int,
	ok:  bool,
}

@(private)
put :: proc(w: ^Writer, text: string) {
	if !w.ok || len(text) > len(w.dst) - w.n {
		w.ok = false
		return
	}
	w.n += copy(w.dst[w.n:], text)
}

// Profile names are admitted ASCII, so no JSON escaping can be needed.
@(private)
put_quoted :: proc(w: ^Writer, text: string) {
	put(w, `"`)
	put(w, text)
	put(w, `"`)
}

// Write the selected fields of one snapshot, in document order.
@(private)
render_data :: proc(req: ^Request, c: ^localconfig.Catalog, dst: []u8) -> (int, bool) {
	w := Writer{dst = dst, ok = true}
	put(&w, `{"data":{`)
	put_quoted(&w, grant_field(req.grant))
	put(&w, `:{`)
	for i in 0 ..< req.selected_count {
		if i > 0 {put(&w, ",")}
		put_quoted(&w, selected_name(req.selected[i]))
		put(&w, ":")
		switch req.selected[i] {
		case .Profile:
			put_quoted(&w, localconfig.name_string(&c.active))
		case .Revision:
			digits: [20]u8
			put(&w, localconfig.format_u64(&digits, u64(c.revision)))
		case .Profiles:
			put(&w, "[")
			for k in 0 ..< c.count {
				if k > 0 {put(&w, ",")}
				put_quoted(&w, localconfig.name_string(&c.members[k].name))
			}
			put(&w, "]")
		}
	}
	put(&w, `}}}`)
	return w.n, w.ok
}

// The fixed public error of one refused or failed operation.
failure_body :: proc(r: localconfig.Catalog_Reason) -> string {
	switch r {
	case .Conflict:
		return `{"data":null,"errors":[{"message":"Configuration conflict","extensions":{"code":"CONFIGURATION_CONFLICT"}}]}`
	case .Invalid_Operation, .Exhausted:
		return `{"data":null,"errors":[{"message":"Invalid configuration","extensions":{"code":"INVALID_CONFIGURATION"}}]}`
	case .Busy:
		return `{"data":null,"errors":[{"message":"Configuration unavailable","extensions":{"code":"CONFIGURATION_UNAVAILABLE"}}]}`
	case .IO, .Uncertain, .None:
	}
	return `{"data":null,"errors":[{"message":"Configuration storage failed","extensions":{"code":"CONFIGURATION_IO_FAILURE"}}]}`
}

// A linear, non-recursive depth bound that runs before any recursive parser.
@(private)
depth_bounded :: proc(body: []u8) -> bool {
	depth := 0
	quoted, escaped := false, false
	for b in body {
		if quoted {
			if escaped {
				escaped = false
			} else if b == '\\' {
				escaped = true
			} else if b == '"' {
				quoted = false
			}
			continue
		}
		switch b {
		case '"': quoted = true
		case '{', '[':
			depth += 1
			if depth > MAX_BODY_DEPTH {return false}
		case '}', ']': depth -= 1
		}
	}
	return true
}

@(private)
Lexer :: struct {
	text: string,
	pos:  int,
}

@(private)
name_byte :: proc(c: u8, first: bool) -> bool {
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' {return true}
	return !first && c >= '0' && c <= '9'
}

// The next token. Empty means the end. Spreads, directives, block strings and
// unknown bytes are refused.
@(private)
next_token :: proc(l: ^Lexer) -> (token: string, ok: bool) {
	for l.pos < len(l.text) {
		c := l.text[l.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ',' {
			l.pos += 1
		} else if c == '#' {
			for l.pos < len(l.text) && l.text[l.pos] != '\n' && l.text[l.pos] != '\r' {l.pos += 1}
		} else {
			break
		}
	}
	if l.pos >= len(l.text) {return "", true}
	start := l.pos
	c := l.text[start]
	switch {
	case name_byte(c, true):
		for l.pos < len(l.text) && name_byte(l.text[l.pos], false) {l.pos += 1}
	case c == '-' || (c >= '0' && c <= '9'):
		l.pos += 1
		for l.pos < len(l.text) {
			d := l.text[l.pos]
			if !((d >= '0' && d <= '9') || d == '.' || d == 'e' || d == 'E' || d == '+' || d == '-') {break}
			l.pos += 1
		}
	case c == '"':
		if start + 2 < len(l.text) && l.text[start + 1] == '"' && l.text[start + 2] == '"' {return "", false}
		l.pos += 1
		for l.pos < len(l.text) && l.text[l.pos] != '"' {
			if l.text[l.pos] == '\\' {l.pos += 1}
			l.pos += 1
		}
		if l.pos >= len(l.text) {return "", false}
		l.pos += 1
	case c == '!' || c == '$' || c == '(' || c == ')' || c == ':' || c == '=' || c == '[' || c == ']' || c == '{' || c == '}':
		l.pos += 1
	case:
		return "", false
	}
	return l.text[start:l.pos], true
}

// Skip a parenthesized list whose "(" was already read. Lists do not nest.
@(private)
skip_arguments :: proc(l: ^Lexer) -> bool {
	for {
		token := next_token(l) or_return
		if token == "" || token == "(" {return false}
		if token == ")" {return true}
	}
}

@(private)
plain_name :: proc(token: string) -> bool {
	if len(token) == 0 || !name_byte(token[0], true) {return false}
	return len(token) < 2 || token[:2] != "__"
}

// The admitted document shape: one operation, one unaliased root and unique
// plain scalar selections. The engine validates names, types and arguments.
// Records the selection order into req.
scan_document :: proc(document: string, req: ^Request) -> bool {
	l := Lexer{text = document}
	token := next_token(&l) or_return
	if token == "query" || token == "mutation" {
		token = next_token(&l) or_return
		if plain_name(token) {token = next_token(&l) or_return}
		if token == "(" {
			skip_arguments(&l) or_return
			token = next_token(&l) or_return
		}
	}
	if token != "{" {return false}
	root := next_token(&l) or_return
	if !plain_name(root) {return false}
	token = next_token(&l) or_return
	if token == "(" {
		skip_arguments(&l) or_return
		token = next_token(&l) or_return
	}
	if token != "{" {return false}
	req.selected_count = 0
	for {
		token = next_token(&l) or_return
		if token == "}" {break}
		selected: Selected
		switch token {
		case "profile": selected = .Profile
		case "revision": selected = .Revision
		case "profiles": selected = .Profiles
		case: return false
		}
		for i in 0 ..< req.selected_count {
			if req.selected[i] == selected {return false}
		}
		req.selected[req.selected_count] = selected
		req.selected_count += 1
	}
	if req.selected_count == 0 {return false}
	token = next_token(&l) or_return
	if token != "}" {return false}
	token = next_token(&l) or_return
	return token == ""
}

// Validate one request without any effect. On false the returned response is
// the fixed refusal and the caller owns it.
admit :: proc(grant: Grant, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (req: Request, refusal: gql.Response, ok: bool) {
	req.grant = grant
	if grant == .None || principal == nil {
		return req, gql.error_response(.Unauthenticated, allocator = allocator), false
	}
	if len(body) > limits.body_bytes {
		return req, gql.error_response(.Resource_Limit, .Body_Bytes, allocator), false
	}
	if !depth_bounded(body) {
		return req, gql.error_response(.Bad_Request, allocator = allocator), false
	}
	{
		// The decoded body is scratch. A growing arena honors map alignment.
		arena: vmem.Arena
		if vmem.arena_init_growing(&arena) != .None {
			return req, gql.error_response(.Internal, allocator = allocator), false
		}
		defer vmem.arena_destroy(&arena)
		scratch := vmem.arena_allocator(&arena)
		context.allocator = scratch
		parsed, err := json.parse(body, .JSON, true, scratch)
		context.allocator = allocator
		if err != .None {
			return req, gql.error_response(.Bad_Request, allocator = allocator), false
		}
		envelope, is_object := parsed.(json.Object)
		if !is_object {
			return req, gql.error_response(.Bad_Request, allocator = allocator), false
		}
		document, has_document := envelope["query"].(json.String)
		if !has_document {
			return req, gql.error_response(.Bad_Request, allocator = allocator), false
		}
		if len(document) > limits.document_bytes {
			return req, gql.error_response(.Resource_Limit, .Document_Bytes, allocator), false
		}
		if !scan_document(string(document), &req) {
			return req, gql.error_response(.Validation, allocator = allocator), false
		}
	}

	schema: Schema
	schema_init(&schema, grant)
	mounted, mount_err := gql.mount(schema.schema, authorize, rawptr(&req), limits)
	if mount_err != .None {
		return req, gql.error_response(.Internal, allocator = allocator), false
	}
	probe, exec_err := gql.execute_single_json(&mounted, principal, body, limits, allocator)
	if exec_err != .None {
		return req, gql.error_response(.Internal, allocator = allocator), false
	}
	if probe.outcome != .Data {
		return req, probe, false
	}
	// The probe envelope must equal this adapter's own rendering of the same
	// snapshot, so the committed reply has the engine's shape.
	initial: localconfig.Catalog
	localconfig.catalog_initial(&initial)
	want: [512]u8
	n, rendered := render_data(&req, &initial, want[:])
	matched := rendered && req.probes == 1 && string(want[:n]) == string(probe.body)
	gql.destroy_response(&probe, allocator)
	if !matched {
		return req, gql.error_response(.Validation, allocator = allocator), false
	}
	return req, {}, true
}

@(private)
Commit :: struct {
	req: ^Request,
	dst: []u8,
	n:   int,
}

// Render the success body before the change is published.
@(private)
prepare_commit :: proc(ctx: rawptr, next: ^localconfig.Catalog) -> bool {
	commit := cast(^Commit)ctx
	n, ok := render_data(commit.req, next, commit.dst)
	commit.n = n
	return ok
}

// Perform the one admitted operation against root. The whole response storage
// is reserved first, so nothing can fail after publication. confirmed is true
// only when the returned body carries data.
run :: proc(root: string, req: ^Request, limits: gql.Limits, allocator: mem.Allocator) -> (response: gql.Response, confirmed: bool) {
	storage, storage_err := make([]u8, limits.response_bytes, allocator)
	if storage_err != nil {
		return gql.error_response(.Internal, allocator = allocator), false
	}
	reason := localconfig.Catalog_Reason.Invalid_Operation
	commit := Commit{req = req, dst = storage}
	current: localconfig.Catalog
	if req.grant == .Read {
		reason = localconfig.catalog_observe(root, &current)
		if reason == .None && !prepare_commit(&commit, &current) {reason = .IO}
	} else if req.input_valid {
		op := localconfig.Catalog_Op.Create
		if req.grant == .Switch {op = .Switch}
		if req.grant == .Remove {op = .Remove}
		input := localconfig.Catalog_Input {
			op                = op,
			expected_revision = req.expected_revision,
			expected_profile  = localconfig.name_string(&req.expected_profile),
			name              = localconfig.name_string(&req.name),
		}
		reason = localconfig.catalog_change(root, input, &current, prepare_commit, &commit)
	}
	if reason == .None {
		return gql.Response{body = storage[:commit.n], outcome = .Data}, true
	}
	n := copy(storage, failure_body(reason))
	return gql.Response{body = storage[:n], outcome = .Failed, code = .Resolver}, false
}
