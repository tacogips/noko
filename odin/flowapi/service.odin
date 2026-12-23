package flowapi

// The owned in-memory service (design.md "Query contract" and "Ownership").
//
// One Impl is allocated once with a saved allocator and initialized in place
// at its final address. The schema arrays, the principal, the frozen snapshot
// and the mounted vendor Server all live inside it, so every interior pointer
// stays valid until service_destroy. Nothing here retains an argv, input,
// header, request or arena slice. Responses belong to the caller, who frees
// each one with the allocator passed to service_execute.

import "core:mem"
import "core:strings"
import gql "../../vendor/odin-graphql/graphql"
import "../../vendor/odin-graphql/graphql/transport"
import fg "../flowgraph"

TOKEN_BYTES :: 64

// The only principal. Its address inside the Impl is the identity.
Principal :: struct {
	magic: u32,
}

// Opaque owned handle. A single caller owns it and serializes calls.
Service :: distinct rawptr

Create_Error :: enum u8 {
	None,
	Bad_Token,
	Out_Of_Memory,
	Rejected, // flowgraph refused the bytes; the flowgraph code says why
	Mismatch,
	Mount,
}

Exec_Status :: enum u8 {
	Ok,
	Unauthenticated,
	Invalid,
	Out_Of_Memory,
}

@(private)
Impl :: struct {
	alloc:          mem.Allocator,
	token:          [TOKEN_BYTES]u8,
	authority:      [32]u8, // "127.0.0.1:PORT" once the host knows the port
	authority_len:  int,
	principal:      Principal,
	snap:           Snapshot,
	rev_hex:        [64]u8, // hex digests copied inline; valid only with snap.has_digests
	inst_hex:       [64]u8,
	fields_meta:    [8]gql.Field_Def,
	fields_node:    [2]gql.Field_Def,
	fields_step:    [2]gql.Field_Def,
	fields_dep:     [2]gql.Field_Def,
	fields_diag:    [2]gql.Field_Def,
	types:          [5]gql.Type_Def,
	page_args:      [2]gql.Input_Field,
	roots:          [5]gql.Root,
	server:         gql.Server,
	limits:         gql.Limits,
	resolver_calls: int,
	// Local execution (local_darwin.odin). A local service holds no credential
	// and drives its own one-slot session from admission to dispatch.
	local:          bool,
	session:        Session,
}

// The finite request budgets of design.md, validated by the engine at mount.
service_limits :: proc() -> gql.Limits {
	return gql.Limits {
		body_bytes          = 32768,
		document_bytes      = 8192,
		tokens              = 1024,
		depth               = 12,
		container_entries   = 128,
		input_value_nodes   = 512,
		selections          = 128,
		aliases             = 32,
		root_fields         = 8,
		fragment_expansions = 32,
		result_nodes        = 2048,
		projected_nodes     = 4096,
		response_bytes      = 65536,
	}
}

@(private)
impl_of :: proc(s: Service) -> ^Impl {
	return cast(^Impl)rawptr(s)
}

// A credential record is exactly 64 lowercase hexadecimal bytes.
token_valid :: proc "contextless" (t: []u8) -> bool {
	if len(t) != TOKEN_BYTES { return false }
	for c in t {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) { return false }
	}
	return true
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

@(private)
init_schema :: proc(im: ^Impl) {
	im.fields_meta = [8]gql.Field_Def {
		{name = "nodeCount", type = gql.ty_nn("Int")},
		{name = "stepCount", type = gql.ty_nn("Int")},
		{name = "dependencyCount", type = gql.ty_nn("Int")},
		{name = "diagnosticCount", type = gql.ty_nn("Int")},
		{name = "entryStep", type = gql.ty_nn("Int")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "instance", type = gql.ty_nn("String")},
		{name = "maxIssues", type = gql.ty_nn("Int")},
	}
	im.fields_node = [2]gql.Field_Def {
		{name = "index", type = gql.ty_nn("Int")},
		{name = "stepCount", type = gql.ty_nn("Int")},
	}
	im.fields_step = [2]gql.Field_Def {
		{name = "index", type = gql.ty_nn("Int")},
		{name = "nodeIndex", type = gql.ty_nn("Int")},
	}
	im.fields_dep = [2]gql.Field_Def {
		{name = "fromStep", type = gql.ty_nn("Int")},
		{name = "toStep", type = gql.ty_nn("Int")},
	}
	im.fields_diag = [2]gql.Field_Def {
		{name = "code", type = gql.ty_nn("String")},
		{name = "stepIndex", type = gql.ty_nn("Int")},
	}
	im.types = [5]gql.Type_Def {
		{name = "Metadata", kind = .Object, fields = im.fields_meta[:]},
		{name = "Node", kind = .Object, fields = im.fields_node[:]},
		{name = "Step", kind = .Object, fields = im.fields_step[:]},
		{name = "Dependency", kind = .Object, fields = im.fields_dep[:]},
		{name = "Diagnostic", kind = .Object, fields = im.fields_diag[:]},
	}
	im.page_args = [2]gql.Input_Field {
		{name = "offset", type = gql.ty_nn("Int")},
		{name = "limit", type = gql.ty_nn("Int")},
	}
	im.roots = [5]gql.Root {
		{name = "metadata", result = gql.ty_nn("Metadata"), resolve = resolve},
		{name = "nodes", args = im.page_args[:], result = gql.ty_nn_list_nn_items("Node"), resolve = resolve},
		{name = "steps", args = im.page_args[:], result = gql.ty_nn_list_nn_items("Step"), resolve = resolve},
		{name = "dependencies", args = im.page_args[:], result = gql.ty_nn_list_nn_items("Dependency"), resolve = resolve},
		{name = "diagnostics", args = im.page_args[:], result = gql.ty_nn_list_nn_items("Diagnostic"), resolve = resolve},
	}
}

// gql.mount builds its validation arena from context.allocator.
@(private)
mount_bound :: proc(im: ^Impl) -> gql.Config_Error {
	context.allocator = im.alloc
	schema := gql.Schema {
		types   = im.types[:],
		queries = im.roots[:],
	}
	srv, err := gql.mount(schema, authorize, rawptr(im), im.limits)
	if err != .None { return err }
	im.server = srv
	return .None
}

// The shared page decision. Signed arguments pass as their raw 64-bit pattern
// so a negative value has the high bit set and every guard refuses it before
// any narrowing, subtraction or addition.
@(private)
page_args_of :: proc(n: int, args: gql.Value) -> (offset, limit: u64, ok: bool) {
	ov, ok1 := gql.value_get(args, "offset")
	lv, ok2 := gql.value_get(args, "limit")
	if !ok1 || !ok2 || ov.kind != .Int || lv.kind != .Int { return 0, 0, false }
	offset = u64(ov.i)
	limit = u64(lv.i)
	if n < 0 { return 0, 0, false }
	return offset, limit, page_accepted(u64(n), offset, limit)
}

@(private)
root_len :: proc(im: ^Impl, field: string) -> int {
	switch field {
	case "nodes":        return im.snap.node_count
	case "steps":        return im.snap.step_count
	case "dependencies": return im.snap.edge_count
	case "diagnostics":  return im.snap.diag_count
	}
	return -1
}

// Deny by default. Only this run's principal, Query and the five names with
// valid coerced arguments are allowed.
@(private)
authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	if host == nil || principal == nil { return .Deny }
	im := cast(^Impl)host
	if principal != rawptr(&im.principal) { return .Deny }
	decision := authorize_root(im, kind, field, args)
	if !im.local || decision != .Allow { return decision }
	// One admission per local request. A later root keeps it.
	if im.session.admitted || session_check(&im.session, true) { return .Allow }
	return .Deny
}

@(private)
authorize_root :: proc(im: ^Impl, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	if kind != .Query { return .Deny }
	if field == "metadata" {
		if args.kind == .Object && len(args.fields) != 0 { return .Deny }
		return .Allow
	}
	n := root_len(im, field)
	if n < 0 { return .Deny }
	_, _, ok := page_args_of(n, args)
	return .Allow if ok else .Deny
}

@(private)
rows_alloc :: proc(arena: mem.Allocator, count, width: int) -> (items: []gql.Value, flds: []gql.Field_Value, ok: bool) {
	its, ierr := make([]gql.Value, count, arena)
	if ierr != nil { return nil, nil, false }
	fl, ferr := make([]gql.Field_Value, count * width, arena)
	if ferr != nil { return nil, nil, false }
	return its, fl, true
}

@(private)
resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	args: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	if host == nil { return {}, .Failed }
	im := cast(^Impl)host
	im.resolver_calls += 1
	if authorize(host, principal, kind, field, args) != .Allow { return {}, .Failed }
	if im.local && !session_dispatch(&im.session) { return {}, .Failed }
	snap := &im.snap

	if field == "metadata" {
		flds, err := make([]gql.Field_Value, 8, arena)
		if err != nil { return {}, .Failed }
		flds[0] = gql.Field_Value{"nodeCount", gql.v_int(i64(snap.node_count))}
		flds[1] = gql.Field_Value{"stepCount", gql.v_int(i64(snap.step_count))}
		flds[2] = gql.Field_Value{"dependencyCount", gql.v_int(i64(snap.edge_count))}
		flds[3] = gql.Field_Value{"diagnosticCount", gql.v_int(i64(snap.diag_count))}
		flds[4] = gql.Field_Value{"entryStep", gql.v_int(i64(snap.entry))}
		rev, inst: string
		if snap.has_digests {
			rev = string(im.rev_hex[:])
			inst = string(im.inst_hex[:])
		}
		flds[5] = gql.Field_Value{"revision", gql.v_str(rev)}
		flds[6] = gql.Field_Value{"instance", gql.v_str(inst)}
		flds[7] = gql.Field_Value{"maxIssues", gql.v_int(i64(snap.max_issues))}
		return gql.v_obj(flds), .None
	}

	n := root_len(im, field)
	offset, limit, ok := page_args_of(n, args)
	if !ok { return {}, .Failed }
	// Both values are within 0..1024 after the guard above.
	start := int(page_start(u64(n), offset, limit))
	count := int(page_count(u64(n), offset, limit))
	items, flds, aok := rows_alloc(arena, count, 2)
	if !aok { return {}, .Failed }
	for i in 0 ..< count {
		idx := start + i
		a, b: gql.Field_Value
		switch field {
		case "nodes":
			a = gql.Field_Value{"index", gql.v_int(i64(idx))}
			b = gql.Field_Value{"stepCount", gql.v_int(i64(snap.node_steps[idx]))}
		case "steps":
			a = gql.Field_Value{"index", gql.v_int(i64(idx))}
			b = gql.Field_Value{"nodeIndex", gql.v_int(i64(snap.step_node[idx]))}
		case "dependencies":
			a = gql.Field_Value{"fromStep", gql.v_int(i64(snap.edge_from[idx]))}
			b = gql.Field_Value{"toStep", gql.v_int(i64(snap.edge_to[idx]))}
		case:
			text := "UNREACHABLE"
			if snap.diag_code[idx] == .Cyclic { text = "CYCLIC" }
			a = gql.Field_Value{"code", gql.v_str(text)}
			b = gql.Field_Value{"stepIndex", gql.v_int(i64(snap.diag_step[idx]))}
		}
		flds[i * 2] = a
		flds[i * 2 + 1] = b
		items[i] = gql.v_obj(flds[i * 2:i * 2 + 2])
	}
	return gql.v_list(items), .None
}

// ---------------------------------------------------------------------------
// Identity
// ---------------------------------------------------------------------------

// Byte-wise ASCII case-insensitive equality. `lower` must already be lower
// case. Non-ASCII bytes never fold (unlike Unicode case folding).
@(private)
ascii_fold_equal :: proc "contextless" (name, lower: string) -> bool {
	if len(name) != len(lower) { return false }
	for i in 0 ..< len(name) {
		c := name[i]
		if c >= 'A' && c <= 'Z' { c += 'a' - 'A' }
		if c != lower[i] { return false }
	}
	return true
}

// Exactly one Authorization header whose trimmed value is `Bearer ` followed
// by the 64 token bytes. All 64 bytes are compared without an early exit.
// When the host set an authority, exactly one Host header must equal it.
@(private)
credentials_ok :: proc(im: ^Impl, headers: []transport.Header) -> bool {
	if im.local { return false }
	auth_count, host_count := 0, 0
	value, host_value: string
	for h in headers {
		if ascii_fold_equal(h.name, "authorization") {
			auth_count += 1
			value = h.value
		} else if ascii_fold_equal(h.name, "host") {
			host_count += 1
			host_value = h.value
		}
	}
	if auth_count != 1 { return false }
	if im.authority_len > 0 {
		if host_count != 1 || host_value != string(im.authority[:im.authority_len]) { return false }
	}
	value = strings.trim(value, " \t")
	if len(value) != 7 + TOKEN_BYTES || value[:7] != "Bearer " { return false }
	diff: u8
	for i in 0 ..< TOKEN_BYTES {
		diff |= value[7 + i] ~ im.token[i]
	}
	return diff == 0
}

// The transport identity callback. Returns the unique live principal of this
// owner, never a caller-supplied one.
@(private)
identify_headers :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	if ctx == nil { return nil, false }
	im := cast(^Impl)ctx
	if !credentials_ok(im, headers) { return nil, false }
	return rawptr(&im.principal), true
}

// ---------------------------------------------------------------------------
// Public library API
// ---------------------------------------------------------------------------

// Creation options for service_create_ex: strict mode always admits
// through the compiler; check_agent evaluates the hypothetical local
// agent grant on read surfaces.
Create_Options :: struct {
	strict:      bool,
	check_agent: bool,
}

@(private)
hex_into :: proc(out: []u8, v: [32]u8) {
	digits := "0123456789abcdef"
	for i in 0 ..< 32 {
		out[i * 2] = digits[v[i] >> 4]
		out[i * 2 + 1] = digits[v[i] & 15]
	}
}

// Validate and freeze `input`, copy `token` and mount the schema. The token
// check comes first, then one read_view decision builds the frozen
// snapshot before mount; `detail` (caller-owned, may be nil) receives the
// by-value compiler diagnostic. The input and token are borrowed only for
// this call. On any failure nothing is published and nothing leaks.
service_create_ex :: proc(input, token: []u8, opts: Create_Options, detail: ^fg.Detail, a: mem.Allocator) -> (s: Service, err: Create_Error, code: fg.Code) {
	if !token_valid(token) { return nil, .Bad_Token, .None }
	return create_service(input, token, opts, detail, a)
}

// service_create_ex after the token check. An empty token is valid only for a
// local service, which refuses every credential.
@(private)
create_service :: proc(input, token: []u8, opts: Create_Options, detail: ^fg.Detail, a: mem.Allocator) -> (s: Service, err: Create_Error, code: fg.Code) {
	im, nerr := new(Impl, a)
	if nerr != nil { return nil, .Out_Of_Memory, .None }
	im.alloc = a
	im.limits = service_limits()
	copy(im.token[:], token)

	mode := fg.Mode.Strict if opts.strict else fg.Mode.Plain
	berr, fcode := build_snapshot_ex(input, &im.snap, mode, opts.check_agent, detail, a)
	if berr != .None {
		mem.zero_explicit(raw_data(im.token[:]), len(im.token))
		free(im, a)
		switch berr {
		case .Out_Of_Memory: return nil, .Out_Of_Memory, .None
		case .Rejected:      return nil, .Rejected, fcode
		case .Mismatch:      return nil, .Mismatch, .None
		case .None:
		}
		return nil, .Mismatch, .None
	}
	if im.snap.has_digests {
		hex_into(im.rev_hex[:], im.snap.revision)
		hex_into(im.inst_hex[:], im.snap.instance)
	}
	init_schema(im)
	if merr := mount_bound(im); merr != .None {
		mem.zero_explicit(raw_data(im.token[:]), len(im.token))
		free(im, a)
		if merr == .Out_Of_Memory { return nil, .Out_Of_Memory, .None }
		return nil, .Mount, .None
	}
	return Service(rawptr(im)), .None, .None
}

// The file profile schema without any input, for SDL derivation. The schema is
// valid only during the visit. False when allocation or the visit fails.
Schema_Visitor :: #type proc(ctx: rawptr, schema: gql.Schema) -> bool

with_service_schema :: proc(visit: Schema_Visitor, ctx: rawptr, a: mem.Allocator) -> bool {
	im, err := new(Impl, a)
	if err != nil { return false }
	defer free(im, a)
	init_schema(im)
	return visit(ctx, gql.Schema{types = im.types[:], queries = im.roots[:]})
}

// Plain default wrapper: preview for unversioned input, admission for
// versioned input, exactly as build_snapshot.
service_create :: proc(input, token: []u8, a: mem.Allocator) -> (s: Service, err: Create_Error, code: fg.Code) {
	return service_create_ex(input, token, {}, nil, a)
}

// Authenticated in-memory JSON execution. The credential check is the same as
// the transport's; a failure never reaches the engine. A successful response
// is owned by the caller: destroy it exactly once with `a`, independent of the
// service lifetime.
service_execute :: proc(s: Service, headers: []transport.Header, body: []u8, a: mem.Allocator) -> (resp: gql.Response, st: Exec_Status) {
	if s == nil { return {}, .Invalid }
	im := impl_of(s)
	if !credentials_ok(im, headers) { return {}, .Unauthenticated }
	r, err := gql.execute_json(&im.server, rawptr(&im.principal), body, im.limits, a)
	switch err {
	case .None:
		return r, .Ok
	case .Out_Of_Memory:
		return {}, .Out_Of_Memory
	case .Invalid_Limits:
		return {}, .Invalid
	}
	return {}, .Invalid
}

// Clear the owner's slot, wipe the credential and free once with the original
// allocator. Safe on a nil slot or a handle already destroyed.
service_destroy :: proc(slot: ^Service) {
	if slot == nil || slot^ == nil { return }
	im := impl_of(slot^)
	slot^ = nil
	a := im.alloc
	mem.zero_explicit(raw_data(im.token[:]), len(im.token))
	free(im, a)
}

// Number of resolver entries since creation (instrumentation).
service_resolver_calls :: proc(s: Service) -> int {
	if s == nil { return 0 }
	return impl_of(s).resolver_calls
}

// Record the numeric authority the transport must see in Host.
@(private)
service_set_authority :: proc(s: Service, authority: string) -> bool {
	if s == nil || len(authority) == 0 { return false }
	im := impl_of(s)
	if len(authority) > len(im.authority) { return false }
	copy(im.authority[:], authority)
	im.authority_len = len(authority)
	return true
}
