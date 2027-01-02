// GraphQL request and response layer of the read-only service catalog. It mounts one
// query root, serviceManifest, over a compiled servicemanifest.Catalog and answers it
// with the owner's own discover decision. Transport, authentication, process wiring and
// disk loading belong to the host. Nothing here reads a file, opens a socket, runs a
// handler or retains request bytes.
package serviceapi

import sm "../servicemanifest"
import gql "../../vendor/odin-graphql/graphql"
import "core:mem"

ROOT_FIELD :: "serviceManifest"
SCOPE_TYPE :: "ServiceScope"

// Request budgets. One root, no alias or fragment, a body of 16 KiB, depth 7, 64
// selected fields and a response of 256 KiB. Overflow refuses the whole request.
BODY_BYTES :: 16 * 1024
DEPTH :: 7 // the engine measures the whole resolved value: manifest(1) rows(2) row(3) arguments(4) arg(5) choices(6) text(7)
SELECTIONS :: 64
RESPONSE_BYTES :: 256 * 1024
MAX_ID_BYTES :: sm.EFFECT_ID_BYTES
SCOPE_NAMES_MAX :: 16

limits :: proc "contextless" () -> gql.Limits {
	return gql.Limits {
		body_bytes          = BODY_BYTES,
		document_bytes      = 8192,
		tokens              = 1024,
		depth               = DEPTH,
		container_entries   = sm.MAX_OPERATIONS,
		input_value_nodes   = 64,
		selections          = SELECTIONS,
		aliases             = 1,
		root_fields         = 1,
		fragment_expansions = 1,
		result_nodes        = 65536,
		projected_nodes     = 65536,
		response_bytes      = RESPONSE_BYTES,
	}
}

// Storage for the mounted schema. It must keep one address while it is in use.
Schema_Storage :: struct {
	manifest_fields: [4]gql.Field_Def,
	row_fields:      [12]gql.Field_Def,
	arg_fields:      [7]gql.Field_Def,
	scope_values:    [len(sm.Scope)]string,
	root_args:       [3]gql.Input_Field,
	types:           [4]gql.Type_Def,
	queries:         [1]gql.Root,
	schema:          gql.Schema,
}

// One authenticated channel. The profile name and ceiling are fixed by the launcher
// and never come from a request. The catalog and profile string are borrowed and must
// outlive the Api. Keep the Api at one address while it is in use.
Api_Mode :: enum u8 { None, Manifest, Effects }

Api :: struct {
	mode: Api_Mode,
	effects: ^sm.Effects,
	effects_schema: Effects_Schema,
	catalog:   ^sm.Catalog,
	profile:   string,
	ceiling:   sm.Scopes,
	principal: u8, // its address is the one principal of this channel
	schema:    Schema_Storage,
}

// Prepare the Api in place. False for a nil catalog or an unknown profile, and then
// nothing is mounted.
init :: proc(api: ^Api, catalog: ^sm.Catalog, profile: string) -> bool {
	if api == nil {return false}
	api^ = {}
	ceiling, ok := sm.profile_ceiling(profile)
	if catalog == nil || !ok {return false}
	api.mode = .Manifest
	api.catalog, api.profile, api.ceiling = catalog, profile, ceiling
	schema_init(&api.schema)
	return true
}

// The principal the transport must pass after it authenticated the channel.
principal :: proc(api: ^Api) -> rawptr {
	return rawptr(&api.principal)
}

@(private)
schema_init :: proc(s: ^Schema_Storage) {
	s^ = {}
	s.manifest_fields = {
		{name = "revision", type = gql.ty_nn("String")},
		{name = "profile", type = gql.ty_nn("String")},
		{name = "scopes", type = gql.ty_nn_list_nn_items(SCOPE_TYPE)},
		{name = "rows", type = gql.ty_nn_list_nn_items("ServiceRow")},
	}
	s.row_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "version", type = gql.ty_nn("Int")},
		{name = "kind", type = gql.ty_nn("String")},
		{name = "origin", type = gql.ty_nn("String")},
		{name = "originDigest", type = gql.ty_nn("String")},
		{name = "digest", type = gql.ty_nn("String")},
		{name = "requiredScopes", type = gql.ty_nn_list_nn_items(SCOPE_TYPE)},
		{name = "input", type = gql.ty_nn("String")},
		{name = "output", type = gql.ty_nn("String")},
		{name = "availability", type = gql.ty_nn("String")},
		{name = "reason", type = gql.ty_nn("String")},
		{name = "arguments", type = gql.ty_nn_list_nn_items("ServiceArgument")},
	}
	s.arg_fields = {
		{name = "name", type = gql.ty_nn("String")},
		{name = "type", type = gql.ty_nn("String")},
		{name = "required", type = gql.ty_nn("Boolean")},
		{name = "repeatable", type = gql.ty_nn("Boolean")},
		{name = "min", type = gql.ty("Int")},
		{name = "max", type = gql.ty("Int")},
		{name = "choices", type = gql.ty_nn_list_nn_items("String")},
	}
	for sc in sm.Scope {s.scope_values[int(sc)] = sm.scope_name(sc)}
	s.root_args = {
		{name = "scopes", type = gql.ty_list_nn_items(SCOPE_TYPE)},
		{name = "id", type = gql.ty("String")},
		{name = "executableOnly", type = gql.ty("Boolean")},
	}
	s.types = {
		{name = "ServiceManifest", kind = .Object, fields = s.manifest_fields[:]},
		{name = "ServiceRow", kind = .Object, fields = s.row_fields[:]},
		{name = "ServiceArgument", kind = .Object, fields = s.arg_fields[:]},
		{name = SCOPE_TYPE, kind = .Enum, values = s.scope_values[:]},
	}
	s.queries = {{name = ROOT_FIELD, args = s.root_args[:], result = gql.ty_nn("ServiceManifest"), resolve = resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

// -- request ----------------------------------------------------------------

// Map the coerced arguments to the owner's Discover input. Anything else is refused,
// there is no way to name a profile, grant, origin or path here.
@(private)
parse_request :: proc(args: gql.Value) -> (req: sm.Request, ok: bool) {
	if args.kind != .Object {return {}, false}
	for f in args.fields {
		switch f.name {
		case "scopes":
			#partial switch f.value.kind {
			case .Absent, .Null:
			case .List:
				if len(f.value.items) == 0 {return {}, false}
				// More names than scopes cannot be valid. Decoding is the owner's, the
				// same one the CLI uses, so both refuse unknown and repeated names alike.
				names: [SCOPE_NAMES_MAX]string
				if len(f.value.items) > len(names) {return {}, false}
				for it, k in f.value.items {
					if it.kind != .Enum && it.kind != .String {return {}, false}
					names[k] = it.s
				}
				decoded, derr := sm.request_from_names(names[:len(f.value.items)], "", false)
				if derr != .None {return {}, false}
				req.requested = decoded.requested
				req.has_requested = decoded.has_requested
			case:
				return {}, false
			}
		case "id":
			#partial switch f.value.kind {
			case .Absent, .Null:
			case .String:
				if len(f.value.s) == 0 || len(f.value.s) > MAX_ID_BYTES {return {}, false}
				req.id = f.value.s
			case:
				return {}, false
			}
		case "executableOnly":
			#partial switch f.value.kind {
			case .Absent, .Null:
			case .Bool: req.executable_only = f.value.b
			case:
				return {}, false
			}
		case:
			return {}, false
		}
	}
	return req, true
}

// The owner decision for one request, shared by authorize and resolve.
@(private)
decide_rows :: proc(api: ^Api, req: sm.Request, allocator: mem.Allocator) -> (rows: []int, err: sm.Error) {
	return sm.discover(api.catalog, api.ceiling, req, allocator)
}

@(private)
authorize :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	api := cast(^Api)host
	if api == nil || who == nil || who != principal(api) {return .Deny}
	if kind != .Query {return .Deny}
	if api.mode == .Effects {return authorize_effects(api, field, args)}
	if field != ROOT_FIELD {return .Deny}
	req, ok := parse_request(args)
	if !ok {return .Deny}
	rows, err := decide_rows(api, req, context.allocator)
	delete(rows)
	#partial switch err {
	case .None, .Unknown_Id: return .Allow // an unknown ID fails in the resolver
	case .Denied, .Not_Granted: return .Deny
	}
	return .Error
}

// -- projection -------------------------------------------------------------

@(private)
v_hex :: proc(d: sm.Digest, arena: mem.Allocator) -> (gql.Value, bool) {
	h := hex_digest(d)
	buf, err := make([]u8, HEX_LEN, arena)
	if err != nil {return {}, false}
	copy(buf, h[:])
	return gql.v_str(string(buf)), true
}

@(private)
v_scopes :: proc(s: sm.Scopes, arena: mem.Allocator) -> (gql.Value, bool) {
	n := card(s)
	items, err := make([]gql.Value, n, arena)
	if err != nil {return {}, false}
	k := 0
	for sc in sm.Scope {
		if sc not_in s {continue}
		items[k] = gql.v_enum(sm.scope_name(sc))
		k += 1
	}
	return gql.v_list(items), true
}

@(private)
v_checked_int :: proc(v: u64) -> (gql.Value, bool) {
	if !int_ok(v) {return {}, false}
	return gql.v_int(i64(v)), true
}

@(private)
project_arg :: proc(a: sm.Arg_Spec, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 7, arena)
	choices, cerr := make([]gql.Value, len(a.choices), arena)
	if err != nil || cerr != nil {return {}, false}
	for ch, i in a.choices {choices[i] = gql.v_str(ch)}
	lo, hi := gql.v_null(), gql.v_null()
	if has_bounds(a) {
		ok_lo, ok_hi: bool
		lo, ok_lo = v_checked_int(a.min)
		hi, ok_hi = v_checked_int(a.max)
		if !ok_lo || !ok_hi {return {}, false}
	}
	fields[0] = {"name", gql.v_str(a.name)}
	fields[1] = {"type", gql.v_str(arg_kind_name(a.kind))}
	fields[2] = {"required", gql.v_bool(a.required)}
	fields[3] = {"repeatable", gql.v_bool(a.repeatable)}
	fields[4] = {"min", lo}
	fields[5] = {"max", hi}
	fields[6] = {"choices", gql.v_list(choices)}
	return gql.v_obj(fields), true
}

@(private)
project_row :: proc(r: sm.Row, arena: mem.Allocator) -> (val: gql.Value, ok: bool) {
	fields, err := make([]gql.Field_Value, 12, arena)
	args, aerr := make([]gql.Value, len(r.args), arena)
	if err != nil || aerr != nil {return {}, false}
	version, version_ok := v_checked_int(u64(r.version))
	origin_digest, od_ok := v_hex(r.origin_digest, arena)
	digest, d_ok := v_hex(r.digest, arena)
	required, req_ok := v_scopes(r.required, arena)
	if !version_ok || !od_ok || !d_ok || !req_ok {return {}, false}
	for a, i in r.args {
		av, aok := project_arg(a, arena)
		if !aok {return {}, false}
		args[i] = av
	}
	fields[0] = {"id", gql.v_str(r.id)}
	fields[1] = {"version", version}
	fields[2] = {"kind", gql.v_str(r.kind)}
	fields[3] = {"origin", gql.v_str(origin_name(r.origin))}
	fields[4] = {"originDigest", origin_digest}
	fields[5] = {"digest", digest}
	fields[6] = {"requiredScopes", required}
	fields[7] = {"input", gql.v_str(r.input)}
	fields[8] = {"output", gql.v_str(r.output)}
	fields[9] = {"availability", gql.v_str(availability_name(r.availability))}
	fields[10] = {"reason", gql.v_str(sm.availability_reason(r.availability))}
	fields[11] = {"arguments", gql.v_list(args)}
	return gql.v_obj(fields), true
}

// Copy the decided rows into the request arena. Any failed allocation or value that
// does not fit fails the whole copy, so no partial answer exists.
@(private)
project :: proc(api: ^Api, rows: []int, effective: sm.Scopes, arena: mem.Allocator) -> (val: gql.Value, ok: bool) {
	fields, err := make([]gql.Field_Value, 4, arena)
	items, ierr := make([]gql.Value, len(rows), arena)
	if err != nil || ierr != nil {return {}, false}
	revision, rev_ok := v_hex(api.catalog.revision, arena)
	scopes, sc_ok := v_scopes(effective, arena)
	if !rev_ok || !sc_ok {return {}, false}
	for ri, i in rows {
		if ri < 0 || ri >= len(api.catalog.rows) {return {}, false}
		rv, rok := project_row(api.catalog.rows[ri], arena)
		if !rok {return {}, false}
		items[i] = rv
	}
	fields[0] = {"revision", revision}
	fields[1] = {"profile", gql.v_str(api.profile)}
	fields[2] = {"scopes", scopes}
	fields[3] = {"rows", gql.v_list(items)}
	return gql.v_obj(fields), true
}

// Any failure is resolver Failed. No request or catalog bytes enter a diagnostic.
@(private)
resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	api := cast(^Api)host
	if api == nil || who == nil || who != principal(api) || kind != .Query || field != ROOT_FIELD {return {}, .Failed}
	req, ok := parse_request(args)
	if !ok {return {}, .Failed}
	rows, err := decide_rows(api, req, context.allocator)
	defer delete(rows)
	if err != .None {return {}, .Failed}
	value, pok := project(api, rows, effective_scopes(api.ceiling, req), arena)
	if !pok {return {}, .Failed}
	return value, .None
}

@(private)
card :: proc "contextless" (s: sm.Scopes) -> int {
	n := 0
	for sc in sm.Scope {
		if sc in s {n += 1}
	}
	return n
}

// -- execution ----------------------------------------------------------------

@(private)
refuse :: proc(code: gql.Error_Code, limit: gql.Limit_Kind, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	r := gql.error_response(code, limit, allocator)
	if r.body == nil {return {}, .Out_Of_Memory}
	return r, .None
}

// Answer one JSON request body with the fixed limits. The body and principal are
// borrowed. The response is owned by the caller and must be released with
// gql.destroy_response. A principal other than this channel's is refused first.
// Every refusal is an errors only response with no data member.
execute :: proc(api: ^Api, who: rawptr, body: []byte, allocator := context.allocator) -> (gql.Response, gql.Exec_Error) {
	return execute_with(api, who, body, limits(), allocator)
}

// The transport callback shape. ctx must be the Api. The engine limits passed by the
// transport are ignored, the service limits are fixed.
transport_execute :: proc(ctx, who: rawptr, body: []byte, _: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return execute(cast(^Api)ctx, who, body, allocator)
}

@(private)
execute_with :: proc(api: ^Api, who: rawptr, body: []byte, lim: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	if api == nil || who == nil || who != principal(api) {
		return refuse(.Unauthenticated, .None, allocator)
	}
	schema: gql.Schema
	switch api.mode {
	case .None:
		return refuse(.Unauthenticated, .None, allocator)
	case .Manifest:
		if api.catalog == nil {return refuse(.Unauthenticated, .None, allocator)}
		schema = api.schema.schema
	case .Effects:
		if api.effects == nil {return refuse(.Unauthenticated, .None, allocator)}
		schema = api.effects_schema.schema
	}
	if len(body) > lim.body_bytes {return refuse(.Resource_Limit, .Body_Bytes, allocator)}
	switch admit_body(body, lim.selections, allocator) {
	case .Ok:
	case .Bad_Request: return refuse(.Bad_Request, .None, allocator)
	case .Syntax: return refuse(.Syntax, .None, allocator)
	case .Unsupported: return refuse(.Unsupported, .None, allocator)
	case .Validation: return refuse(.Validation, .None, allocator)
	case .Depth: return refuse(.Resource_Limit, .Depth, allocator)
	case .Selections: return refuse(.Resource_Limit, .Selections, allocator)
	case .Out_Of_Memory: return {}, .Out_Of_Memory
	}
	server, err := gql.mount(schema, authorize, rawptr(api), lim)
	if err != .None {return refuse(.Internal, .None, allocator)}
	return gql.execute_single_json(&server, who, body, lim, allocator)
}
