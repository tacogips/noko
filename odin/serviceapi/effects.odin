package serviceapi

import catalog "../connectors/catalog"
import sm "../servicemanifest"
import gql "../../vendor/odin-graphql/graphql"
import "base:intrinsics"
import "core:mem"
import "core:strconv"
import "core:strings"

EFFECTS_ROOT_FIELD :: "connectorEffects"

@(private, rodata)
EFFECT_NAMES := [sm.Connector_Effect]string {
	.Invalid = "", .Read_Private = "read_private", .Read_Public = "read_public", .Read_Local = "read_local",
	.Write_Local = "write_local", .Read_Public_Write_Local = "read_public_write_local",
	.Write_Remote = "write_remote", .Delete_Remote = "delete_remote", .Send_Model = "send_model",
}

@(private, rodata)
EFFECT_REASONS := [sm.Effect_Reason]string {
	.Cli_Only = "cli_only", .Activation_Required = "activation_required",
	.Separate_Approval_Required = "separate_approval_required", .Missing_Route = "missing_route",
	.Unsupported_Platform = "unsupported_platform", .Deferred = "deferred",
	.Varies_By_Operation = "varies_by_operation",
}

@(private, rodata)
PLATFORM_NAMES := [catalog.Platform]string{.Darwin = "darwin", .Linux = "linux", .Windows = "windows"}

@(private, rodata)
LIMIT_NAMES := [sm.Effect_Limit]string {
	.Files_Min = "filesMin", .Files_Max = "filesMax", .Leaf_Bytes = "leafBytes", .Directory_Bytes = "directoryBytes",
	.Catalog_Files_Max = "catalogFilesMax", .Input_Default_Bytes = "inputDefaultBytes", .Input_Bytes = "inputBytes",
	.Markdown_Default_Bytes = "markdownDefaultBytes", .Markdown_Bytes = "markdownBytes",
	.Batch_Input_Default_Bytes = "batchInputDefaultBytes", .Batch_Input_Bytes = "batchInputBytes",
	.Batch_Output_Default_Bytes = "batchOutputDefaultBytes", .Batch_Output_Bytes = "batchOutputBytes",
	.Work_Default = "workDefault", .Work_Max = "workMax", .Reads_Default = "readsDefault", .Reads_Max = "readsMax",
	.Release = "release", .Input_Release_1_Bytes = "inputRelease1Bytes", .Input_Release_2_Bytes = "inputRelease2Bytes",
	.Output_Bytes = "outputBytes", .Encoded_Bytes = "encodedBytes", .Url_Bytes = "urlBytes", .Key_Bytes = "keyBytes",
	.Response_Default_Bytes = "responseDefaultBytes", .Response_Bytes = "responseBytes", .Body_Bytes = "bodyBytes",
	.Chars_Default = "charsDefault", .Chars_Max = "charsMax", .Redirects_Default = "redirectsDefault", .Redirects_Max = "redirectsMax",
	.Timeout_Default_Seconds = "timeoutDefaultSeconds", .Timeout_Seconds = "timeoutSeconds",
	.Feed_Default_Items = "feedDefaultItems", .Feed_Items = "feedItems", .Feed_Scan_Entries = "feedScanEntries",
	.Feed_Markup_Angles = "feedMarkupAngles", .Markup_Depth = "markupDepth", .Field_Bytes = "fieldBytes",
	.Collection_Pages = "collectionPages", .Collection_Depth = "collectionDepth", .Collection_Queue = "collectionQueue",
	.Collection_Links = "collectionLinks", .Collection_Items = "collectionItems", .Collection_Requests = "collectionRequests",
	.Collection_Decoded_Bytes = "collectionDecodedBytes", .Request_Timeout_Seconds = "requestTimeoutSeconds",
	.Link_Url_Bytes = "linkUrlBytes", .Strategy_Items = "strategyItems", .Strategy_Bytes = "strategyBytes",
	.Model_Input_Bytes = "modelInputBytes", .Model_Answer_Bytes = "modelAnswerBytes",
}

@(private)
Effects_Schema :: struct {
	result_fields: [5]gql.Field_Def,
	row_fields: [7]gql.Field_Def,
	operation_fields: [12]gql.Field_Def,
	limit_fields: [len(sm.Effect_Limit)]gql.Field_Def,
	scope_values: [len(sm.Scope)]string,
	root_args: [2]gql.Input_Field,
	types: [5]gql.Type_Def,
	queries: [1]gql.Root,
	schema: gql.Schema,
}

@(private)
effects_schema_init :: proc(s: ^Effects_Schema) {
	s.result_fields = {
		{name = "schema", type = gql.ty_nn("String")},
		{name = "profile", type = gql.ty_nn("String")},
		{name = "scopes", type = gql.ty_nn_list_nn_items(SCOPE_TYPE)},
		{name = "platform", type = gql.ty_nn("String")},
		{name = "rows", type = gql.ty_nn_list_nn_items("ConnectorEffectRow")},
	}
	s.row_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "version", type = gql.ty_nn("Int")},
		{name = "family", type = gql.ty_nn("String")},
		{name = "visibilityScopes", type = gql.ty_nn_list_nn_items(SCOPE_TYPE)},
		{name = "reason", type = gql.ty_nn("String")},
		{name = "serviceInvocation", type = gql.ty_nn("Boolean")},
		{name = "operations", type = gql.ty_nn_list_nn_items("ConnectorEffectOperation")},
	}
	s.operation_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "cli", type = gql.ty_nn("String")},
		{name = "input", type = gql.ty_nn("String")},
		{name = "output", type = gql.ty_nn("String")},
		{name = "effect", type = gql.ty_nn("String")},
		{name = "requiredGrants", type = gql.ty_nn_list_nn_items("String")},
		{name = "persistence", type = gql.ty_nn("String")},
		{name = "requirements", type = gql.ty_nn("String")},
		{name = "platforms", type = gql.ty_nn_list_nn_items("String")},
		{name = "routeSupported", type = gql.ty_nn("Boolean")},
		{name = "reason", type = gql.ty_nn("String")},
		{name = "limits", type = gql.ty_nn("ConnectorEffectLimits")},
	}
	for name, f in LIMIT_NAMES {s.limit_fields[f] = {name = name, type = gql.ty("Int")}}
	for sc in sm.Scope {s.scope_values[sc] = sm.scope_name(sc)}
	s.root_args = {
		{name = "scopes", type = gql.ty_list_nn_items(SCOPE_TYPE)},
		{name = "id", type = gql.ty("String")},
	}
	s.types = {
		{name = "ConnectorEffects", kind = .Object, fields = s.result_fields[:]},
		{name = "ConnectorEffectRow", kind = .Object, fields = s.row_fields[:]},
		{name = "ConnectorEffectOperation", kind = .Object, fields = s.operation_fields[:]},
		{name = "ConnectorEffectLimits", kind = .Object, fields = s.limit_fields[:]},
		{name = SCOPE_TYPE, kind = .Enum, values = s.scope_values[:]},
	}
	s.queries = {{name = EFFECTS_ROOT_FIELD, args = s.root_args[:], result = gql.ty_nn("ConnectorEffects"), resolve = resolve_effects}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

// Prepare the exclusive effects schema in place. Snapshot and profile are
// immutable borrows through the last execute, as for init's catalog borrow.
init_effects :: proc(api: ^Api, snapshot: ^sm.Effects, profile: string) -> bool {
	if api == nil {return false}
	api^ = {}
	ceiling, ok := sm.profile_ceiling(profile)
	if snapshot == nil || !snapshot.valid || !ok {return false}
	api.mode = .Effects
	api.effects, api.profile, api.ceiling = snapshot, profile, ceiling
	effects_schema_init(&api.effects_schema)
	return true
}

@(private)
authorize_effects :: proc(api: ^Api, field: string, args: gql.Value) -> gql.Decision {
	if field != EFFECTS_ROOT_FIELD {return .Deny}
	req, ok := parse_request(args)
	if !ok {return .Deny}
	_, err := sm.effects_select(api.effects, api.ceiling, req)
	#partial switch err {
	case .None, .Unknown_Id: return .Allow
	case .Denied, .Not_Granted: return .Deny
	}
	return .Error
}

@(private)
resolve_effects :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	api := cast(^Api)host
	if api == nil || api.mode != .Effects || who != principal(api) || kind != .Query || field != EFFECTS_ROOT_FIELD {
		return {}, .Failed
	}
	req, ok := parse_request(args)
	if !ok {return {}, .Failed}
	selected, err := sm.effects_select(api.effects, api.ceiling, req)
	if err != .None {return {}, .Failed}
	value, projected := project_effects(api.effects, selected, api.profile, arena)
	return value, .None if projected else .Failed
}

@(private)
project_effect_operation :: proc(o: sm.Effect_Operation, platform: catalog.Platform, arena: mem.Allocator) -> (gql.Value, bool) {
	grants, gerr := make([]gql.Value, len(o.grants), arena)
	if gerr != nil {return {}, false}
	for s, i in o.grants {grants[i] = gql.v_str(s)}
	platforms, perr := make([]gql.Value, int(intrinsics.count_ones(transmute(u8)o.platforms)), arena)
	if perr != nil {return {}, false}
	n := 0
	for p in catalog.Platform {
		if p not_in o.platforms {continue}
		platforms[n] = gql.v_str(PLATFORM_NAMES[p])
		n += 1
	}
	limits, lerr := make([]gql.Field_Value, int(intrinsics.count_ones(transmute(u64)o.limits.present)), arena)
	if lerr != nil {return {}, false}
	n = 0
	for field in sm.Effect_Limit {
		if field not_in o.limits.present {continue}
		limits[n] = {LIMIT_NAMES[field], gql.v_int(i64(o.limits.values[field]))}
		n += 1
	}
	fields, err := make([]gql.Field_Value, 12, arena)
	if err != nil {return {}, false}
	fields[0] = {"id", gql.v_str(o.id)}
	fields[1] = {"cli", gql.v_str(o.cli)}
	fields[2] = {"input", gql.v_str(o.input)}
	fields[3] = {"output", gql.v_str(o.output)}
	fields[4] = {"effect", gql.v_str(EFFECT_NAMES[o.effect])}
	fields[5] = {"requiredGrants", gql.v_list(grants)}
	fields[6] = {"persistence", gql.v_str(o.persistence)}
	fields[7] = {"requirements", gql.v_str(o.requirements)}
	fields[8] = {"platforms", gql.v_list(platforms)}
	fields[9] = {"routeSupported", gql.v_bool(o.linked && platform in o.platforms)}
	fields[10] = {"reason", gql.v_str(EFFECT_REASONS[sm.effect_reason(o, platform)])}
	fields[11] = {"limits", gql.v_obj(limits)}
	return gql.v_obj(fields), true
}

@(private)
project_effects :: proc(snapshot: ^sm.Effects, selected: sm.Effect_Selection, profile: string, arena: mem.Allocator) -> (gql.Value, bool) {
	items, err := make([]gql.Value, selected.count, arena)
	if err != nil {return {}, false}
	for i in 0 ..< selected.count {
		index := selected.indices[i]
		row := snapshot.rows[index]
		ops, oerr := make([]gql.Value, len(row.operations), arena)
		if oerr != nil {return {}, false}
		for op, j in row.operations {
			val, ok := project_effect_operation(op, snapshot.platform, arena)
			if !ok {return {}, false}
			ops[j] = val
		}
		visibility: sm.Scopes = {.Discover, .Read} if row.private_read else {.Discover}
		scopes, sok := v_scopes(visibility, arena)
		if !sok {return {}, false}
		fields, ferr := make([]gql.Field_Value, 7, arena)
		if ferr != nil {return {}, false}
		fields[0] = {"id", gql.v_str(row.id)}
		fields[1] = {"version", gql.v_int(i64(row.version))}
		fields[2] = {"family", gql.v_str(row.family)}
		fields[3] = {"visibilityScopes", scopes}
		fields[4] = {"reason", gql.v_str(EFFECT_REASONS[sm.effect_row_reason(row, snapshot.platform)])}
		fields[5] = {"serviceInvocation", gql.v_bool(false)}
		fields[6] = {"operations", gql.v_list(ops)}
		items[i] = gql.v_obj(fields)
	}
	scopes, ok := v_scopes(selected.scopes, arena)
	if !ok {return {}, false}
	fields, ferr := make([]gql.Field_Value, 5, arena)
	if ferr != nil {return {}, false}
	fields[0] = {"schema", gql.v_str(sm.EFFECTS_SCHEMA)}
	fields[1] = {"profile", gql.v_str(profile)}
	fields[2] = {"scopes", scopes}
	fields[3] = {"platform", gql.v_str(PLATFORM_NAMES[snapshot.platform])}
	fields[4] = {"rows", gql.v_list(items)}
	return gql.v_obj(fields), true
}

Effects_Output_Error :: enum { None, Invalid, Memory, Too_Large }

// Render the same typed projection as the resolver into caller-owned storage.
// The returned line borrows that storage. Failure returns no publishable bytes.
render_effects_json :: proc(output: []u8, snapshot: ^sm.Effects, selected: sm.Effect_Selection, profile: string, allocator := context.allocator) -> (string, Effects_Output_Error) {
	if snapshot == nil || !snapshot.valid || selected.count < 0 || selected.count > snapshot.count {return "", .Invalid}
	for index in 0 ..< selected.count {
		i := selected.indices[index]
		if i < 0 || i >= snapshot.count {return "", .Invalid}
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	v, ok := project_effects(snapshot, selected, profile, mem.dynamic_arena_allocator(&arena))
	if !ok {return "", .Memory}
	b := strings.builder_from_bytes(output[:min(len(output), RESPONSE_BYTES)])
	if !write_effect_value(&b, v) {return "", .Too_Large}
	if _, err := strings.write_byte(&b, '\n'); err != nil {return "", .Too_Large}
	return strings.to_string(b), .None
}

// Exact size before using the shared string quoting routine, which can then
// write without growing its fixed backing store.
@(private)
write_effect_string :: proc(b: ^strings.Builder, text: string) -> bool {
	left := cap(b.buf) - len(b.buf) - 2
	for ch in transmute([]u8)text {
		switch ch {
		case '"', '\\', '\n': left -= 2
		case: left -= 6 if ch < 0x20 else 1
		}
		if left < 0 {return false}
	}
	if left < 0 {return false}
	write_string(b, text)
	return true
}

@(private)
write_effect_value :: proc(b: ^strings.Builder, v: gql.Value) -> bool {
	#partial switch v.kind {
	case .String, .Enum:
		return write_effect_string(b, v.s)
	case .Bool:
		_, err := strings.write_string(b, "true" if v.b else "false")
		return err == nil
	case .Int:
		digits: [32]u8
		_, err := strings.write_string(b, strconv.write_int(digits[:], v.i, 10))
		return err == nil
	case .Object, .List:
		obj := v.kind == .Object
		if _, err := strings.write_byte(b, '{' if obj else '['); err != nil {return false}
		for i in 0 ..< (len(v.fields) if obj else len(v.items)) {
			if i > 0 {
				if _, err := strings.write_byte(b, ','); err != nil {return false}
			}
			if obj {
				f := v.fields[i]
				if !write_effect_string(b, f.name) {return false}
				if _, err := strings.write_byte(b, ':'); err != nil {return false}
				if !write_effect_value(b, f.value) {return false}
			} else if !write_effect_value(b, v.items[i]) {
				return false
			}
		}
		_, err := strings.write_byte(b, '}' if obj else ']')
		return err == nil
	}
	return false
}
