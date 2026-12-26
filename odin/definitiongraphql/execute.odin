package definitiongraphql

// Execution of one request. odin-graphql owns parsing, coercion, selection and
// limits. This file adds grants, the closed domain error channel and the pure
// decisions of each operation.

import "core:mem"
import "core:strings"
import gql "../../vendor/odin-graphql/graphql"

// Reserved below response_bytes for envelope differences between the probe and
// the real answer, such as longer version numbers.
@(private)
RESPONSE_SLACK :: 4096

// Keep the Api at one address while it is in use. The hooks and the principal
// id are borrowed from the host, which may lower grants between requests.
Api :: struct {
	principal: Principal,
	hooks:     Host_Hooks,
	storage:   Schema_Storage,
	schema:    gql.Schema,
	marker:    u8, // its address is the one principal of this channel
}

// State of one request. It is the host pointer of gql.mount and is never
// shared between requests. One root per request means at most one failure.
Request :: struct {
	api:         ^Api,
	failure:     Domain_Error,
	out_of_memory: bool,
	over_budget: bool,
	budget:      int, // escaped bytes that each selected document may occupy
}

init :: proc(api: ^Api, who: Principal, hooks: Host_Hooks) {
	api^ = {principal = who, hooks = hooks}
	part := register(&api.storage, resolve)
	api.schema = {types = part.types, queries = part.queries, mutations = part.mutations}
}

principal :: proc(api: ^Api) -> rawptr {
	return rawptr(&api.marker)
}

@(private)
operation_of :: proc(kind: gql.Op_Kind, field: string) -> (Operation, bool) {
	for name, op in OPERATION_NAMES {
		if name == field && (kind == .Query) == (int(op) < QUERY_COUNT) {return op, true}
	}
	return .History, false
}

authorize :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	request := cast(^Request)host
	if request == nil || who != principal(request.api) {return .Deny}
	op, known := operation_of(kind, field)
	if !known {return .Deny}
	if !(REQUIRED_GRANTS[op] <= request.api.principal.grants) {
		request.failure = .Scope_Insufficient
		return .Deny
	}
	return .Allow
}

resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	request := cast(^Request)host
	if request == nil || who != principal(request.api) {return {}, .Failed}
	op, known := operation_of(kind, field)
	if !known || !(REQUIRED_GRANTS[op] <= request.api.principal.grants) {
		request.failure = .Scope_Insufficient
		return {}, .Failed
	}
	value: gql.Value
	failure: Domain_Error
	switch op {
	case .History: value, failure = history_query(request, args, arena)
	case .Definition: value, failure = definition_query(request, args, arena)
	case .Diff: value, failure = diff_query(request, args, arena)
	case .Update, .Update_Prompt, .Restore, .Undo, .Redo: value, failure = navigate(request, op, args, arena)
	case .Import: value, failure = import_definition(request, args, arena)
	case .Export: value, failure = export_definition(request, args, arena)
	}
	if request.out_of_memory {return {}, .Failed}
	if failure != .None {
		request.failure = failure
		return {}, .Failed
	}
	return value, .None
}

// ---------------------------------------------------------------------------
// Arguments and values
// ---------------------------------------------------------------------------

@(private)
text_arg :: proc(args: gql.Value, name: string) -> (string, bool) {
	member, found := gql.value_get(args, name)
	if !found || member.kind != .String {return "", false}
	return member.s, true
}

@(private)
int_arg :: proc(args: gql.Value, name: string) -> (i64, bool) {
	member, found := gql.value_get(args, name)
	if !found || member.kind != .Int {return 0, false}
	return member.i, true
}

@(private)
flag_arg :: proc(args: gql.Value, name: string) -> bool {
	member, found := gql.value_get(args, name)
	return found && member.kind == .Bool && member.b
}

// Positive signed 64-bit decimal without sign or leading zero.
parse_version :: proc "contextless" (text: string) -> (i64, bool) {
	if len(text) == 0 || text[0] == '0' {return 0, false}
	n: i64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		digit := i64(c - '0')
		if n > (max(i64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

@(private)
optional_version :: proc(args: gql.Value, name: string) -> (sequence: i64, present: bool, failure: Domain_Error) {
	text, found := text_arg(args, name)
	if !found {return 0, false, .None}
	parsed, ok := parse_version(text)
	if !ok {return 0, false, .Invalid_Version}
	return parsed, true, .None
}

@(private)
valid_reason :: proc(reason: string) -> bool {
	return len(reason) <= MAX_REASON_BYTES && len(strings.trim_space(reason)) > 0
}

@(private)
object :: proc(a: mem.Allocator, out_of_memory: ^bool, fields: ..gql.Field_Value) -> gql.Value {
	if out_of_memory^ {return {}}
	out, err := make([]gql.Field_Value, len(fields), a)
	if err != nil {
		out_of_memory^ = true
		return {}
	}
	copy(out, fields)
	return gql.v_obj(out)
}

@(private)
decimal :: proc(n: i64, a: mem.Allocator, out_of_memory: ^bool) -> gql.Value {
	digits: [20]u8
	at := len(digits)
	for rest := n; rest > 0; rest /= 10 {
		at -= 1
		digits[at] = u8('0' + rest % 10)
	}
	text, err := strings.clone(string(digits[at:]), a)
	if err != nil {
		out_of_memory^ = true
		return {}
	}
	return gql.v_str(text)
}

@(private)
optional_text :: proc(present: bool, text: string) -> gql.Value {
	return gql.v_str(text) if present else gql.v_null()
}

@(private)
projected :: proc(request: ^Request, raw: []u8, a: mem.Allocator) -> (Json, Domain_Error) {
	api := request.api
	document, ok := api.hooks.project_document(api.hooks.ctx, api.principal, raw, a)
	if !ok {return {}, .Projection_Failed}
	value, parsed := json_parse(string(document), a)
	if !parsed {return {}, .Projection_Failed}
	return value, .None
}

@(private)
version_value :: proc(request: ^Request, info: Version_Info, a: mem.Allocator) -> (gql.Value, Domain_Error) {
	if info.revision > MAX_REVISION {return {}, .Revision_Out_Of_Range}
	// Without the source grant the selection cannot reach documentJson.
	document := ""
	if .Source in request.api.principal.grants {
		tree, failure := projected(request, info.document, a)
		if failure != .None {return {}, failure}
		document = json_write(tree, a)
		if document == "" {return {}, .Projection_Failed}
	}
	return object(a, &request.out_of_memory, {"versionId", decimal(info.version, a, &request.out_of_memory)}, {"revision", gql.v_int(info.revision)}, {"documentJson", gql.v_str(document)}), .None
}

@(private)
diff_value :: proc(rows: []Diff_Row, a: mem.Allocator, out_of_memory: ^bool) -> gql.Value {
	items, err := make([]gql.Value, len(rows), a)
	if err != nil {
		out_of_memory^ = true
		return {}
	}
	for row, i in rows {
		items[i] = object(a, out_of_memory,
			{"path", gql.v_str(row.path)},
			{"op", gql.v_str(row.op)},
			{"before", optional_text(row.has_before, row.before)},
			{"after", optional_text(row.has_after, row.after)},
		)
	}
	return gql.v_list(items)
}

@(private)
workflow_of :: proc(request: ^Request, args: gql.Value) -> (string, Domain_Error) {
	api := request.api
	name, _ := text_arg(args, "workflowName")
	id, ok := api.hooks.resolve_workflow(api.hooks.ctx, api.principal, name)
	if !ok || id == "" {return "", .Workflow_Not_Found}
	return id, .None
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

// The resolver of workflowDefinitionHistory, also used by a composed host. The
// caller has already checked the read grant.
history_query :: proc(request: ^Request, args: gql.Value, a: mem.Allocator) -> (value: gql.Value, failure: Domain_Error) {
	api := request.api
	workflow := workflow_of(request, args) or_return
	_, has_scope := text_arg(args, "storeScope")
	_, has_node := text_arg(args, "nodeId")
	if has_scope || has_node {return {}, .Definition_Unavailable}
	limit, has_limit := int_arg(args, "limit")
	if !has_limit {limit = DEFAULT_HISTORY_LIMIT}
	if limit < 0 || limit > MAX_HISTORY_LIMIT {return {}, .Invalid_Limit}
	rows := api.hooks.history(api.hooks.ctx, api.principal, workflow, int(limit), a) or_return
	rows = rows[:min(len(rows), int(limit))]
	name, _ := text_arg(args, "workflowName")
	items, err := make([]gql.Value, len(rows), a)
	if err != nil {
		request.out_of_memory = true
		return {}, .Definition_Unavailable
	}
	for row, i in rows {
		actor, reason, ok := api.hooks.project_audit(api.hooks.ctx, api.principal, row.actor, row.reason, a)
		if !ok {return {}, .Projection_Failed}
		items[i] = object(a, &request.out_of_memory,
			{"auditId", decimal(row.audit_id, a, &request.out_of_memory)},
			{"workflowName", gql.v_str(name)},
			{"versionId", decimal(row.version_id, a, &request.out_of_memory)},
			{"operation", gql.v_str(row.operation)},
			{"actor", gql.v_str(actor)},
			{"reason", gql.v_str(reason)},
			{"createdAt", optional_text(row.has_created_at, row.created_at)},
			{"retained", gql.v_bool(row.retained)},
		)
	}
	if request.out_of_memory {return {}, .Definition_Unavailable}
	return gql.v_list(items), .None
}

@(private)
current_of :: proc(request: ^Request, workflow: string, a: mem.Allocator) -> (Version_Info, bool, Domain_Error) {
	api := request.api
	return api.hooks.current(api.hooks.ctx, api.principal, workflow, a)
}

@(private)
content_of :: proc(request: ^Request, workflow: string, sequence: i64, a: mem.Allocator) -> ([]u8, Domain_Error) {
	api := request.api
	return api.hooks.version(api.hooks.ctx, api.principal, workflow, sequence, a)
}

@(private)
definition_query :: proc(request: ^Request, args: gql.Value, a: mem.Allocator) -> (value: gql.Value, failure: Domain_Error) {
	workflow := workflow_of(request, args) or_return
	if _, has := text_arg(args, "storeScope"); has {return {}, .Definition_Unavailable}
	wanted, has_wanted := optional_version(args, "versionId") or_return
	info, found := current_of(request, workflow, a) or_return
	if !has_wanted {
		if !found {return gql.v_null(), .None}
		return version_value(request, info, a)
	}
	if !found {return {}, .Definition_Unavailable}
	document := content_of(request, workflow, wanted, a) or_return
	// Both reads must observe one head.
	again, still := current_of(request, workflow, a) or_return
	if !still || again.revision != info.revision {return {}, .Definition_Unavailable}
	return version_value(request, {version = wanted, revision = info.revision, document = document}, a)
}

@(private)
diff_query :: proc(request: ^Request, args: gql.Value, a: mem.Allocator) -> (value: gql.Value, failure: Domain_Error) {
	api := request.api
	workflow := workflow_of(request, args) or_return
	if _, has := text_arg(args, "storeScope"); has {return {}, .Definition_Unavailable}
	from, has_from := optional_version(args, "fromVersionId") or_return
	to, has_to := optional_version(args, "toVersionId") or_return
	source_needed := !has_to && (flag_arg(args, "againstFile") || !has_from)
	info, found := current_of(request, workflow, a) or_return
	if !found {return {}, .Definition_Unavailable}
	before := info.document
	if has_from {before = content_of(request, workflow, from, a) or_return}
	after := info.document
	if source_needed {
		source, ok := api.hooks.load_source(api.hooks.ctx, api.principal, workflow, a)
		if !ok {return {}, .Definition_Unavailable}
		after = source
	} else if has_to {
		after = content_of(request, workflow, to, a) or_return
	}
	left := projected(request, before, a) or_return
	right := projected(request, after, a) or_return
	rows := json_diff(left, right, a, &request.out_of_memory)
	if request.out_of_memory {return {}, .Definition_Unavailable}
	return diff_value(rows, a, &request.out_of_memory), .None
}

// ---------------------------------------------------------------------------
// Mutations
// ---------------------------------------------------------------------------

@(private)
Gate :: struct {
	request: ^Request,
	arena:   mem.Allocator,
}

@(private)
fits :: proc(request: ^Request, text: string) -> bool {
	if escaped_size(text) <= request.budget {return true}
	request.over_budget = true
	return false
}

// Projection and response size are settled before anything is committed.
@(private)
admit :: proc(gate: rawptr, document: []u8) -> Domain_Error {
	g := cast(^Gate)gate
	if .Source not_in g.request.api.principal.grants {
		_ = projected(g.request, document, g.arena) or_return
		return .None
	}
	tree := projected(g.request, document, g.arena) or_return
	document_json := json_write(tree, g.arena)
	if document_json == "" {return .Projection_Failed}
	if !fits(g.request, document_json) {return .Definition_Unavailable}
	return .None
}

@(private)
publish :: proc(request: ^Request, publication: Publication, a: mem.Allocator) -> (Version_Info, Domain_Error) {
	api := request.api
	gate := Gate{request, a}
	fenced := publication
	fenced.admit = admit
	fenced.gate = &gate
	return api.hooks.publish(api.hooks.ctx, api.principal, fenced, a)
}

// Cursor version and live revision must both match. A moved head is left to
// publish, which accepts only the exact replay of an earlier request.
@(private)
check_fence :: proc(request: ^Request, workflow: string, version, revision: i64, a: mem.Allocator) -> Domain_Error {
	info, found := current_of(request, workflow, a) or_return
	if !found {return .Definition_Conflict_Or_Invalid}
	if info.revision == revision {
		return .None if info.version == version else .Definition_Conflict_Or_Invalid
	}
	head, head_failure := content_of(request, workflow, revision, a)
	cursor, cursor_failure := content_of(request, workflow, version, a)
	if head_failure != .None || cursor_failure != .None || string(head) != string(cursor) {
		return .Definition_Conflict_Or_Invalid
	}
	return .None
}

// The patched document of the fenced base, refused when nothing changes.
@(private)
patched :: proc(request: ^Request, workflow: string, revision: i64, patch: []Patch_Operation, a: mem.Allocator) -> ([]u8, Domain_Error) {
	base, failure := content_of(request, workflow, revision, a)
	if failure != .None {return nil, .Definition_Conflict_Or_Invalid}
	tree, ok := json_parse(string(base), a)
	if !ok {return nil, .Definition_Unavailable}
	before := json_write(tree, a)
	if before == "" {return nil, .Definition_Unavailable}
	if !apply_patch(&tree, patch, a) {return nil, .Definition_Conflict_Or_Invalid}
	after := json_write(tree, a)
	if after == "" {return nil, .Definition_Unavailable}
	if after == before || len(after) > MAX_PATCH_BYTES {return nil, .Definition_Conflict_Or_Invalid}
	return transmute([]u8)after, .None
}

@(private)
navigate :: proc(request: ^Request, op: Operation, args: gql.Value, a: mem.Allocator) -> (value: gql.Value, failure: Domain_Error) {
	input, _ := gql.value_get(args, "input")
	workflow := workflow_of(request, input) or_return

	patch_text, has_patch := text_arg(input, "patchJson")
	node, has_node := text_arg(input, "nodeId")
	field, has_field := text_arg(input, "field")
	text, has_text := text_arg(input, "text")
	if op == .Update && !has_patch {return {}, .Invalid_Patch}
	if op == .Update_Prompt && (!has_node || !has_field || !has_text) {return {}, .Invalid_Prompt}

	publication := Publication{workflow = workflow}
	if op == .Restore {
		target, has_target := optional_version(input, "versionId") or_return
		if !has_target {return {}, .Invalid_Version}
		publication.target = target
	}
	expected, _ := text_arg(input, "expectedVersionId")
	version, valid := parse_version(expected)
	if !valid {return {}, .Invalid_Version}
	reason, has_reason := text_arg(input, "reason")
	if !has_reason {reason = DEFAULT_REASON}
	if !valid_reason(reason) {return {}, .Definition_Conflict_Or_Invalid}
	revision, _ := int_arg(input, "expectedRevision")
	if revision <= 0 {return {}, .Definition_Conflict_Or_Invalid}
	if revision >= MAX_REVISION {return {}, .Revision_Out_Of_Range}
	publication.version, publication.revision, publication.reason = version, revision, reason
	publication.request_id, _ = text_arg(input, "requestId")

	#partial switch op {
	case .Update:
		patch, ok := parse_patch(patch_text, a)
		if !ok {return {}, .Invalid_Patch}
		check_fence(request, workflow, version, revision, a) or_return
		publication.kind = .Document
		publication.document = patched(request, workflow, revision, patch, a) or_return
	case .Update_Prompt:
		if field != "prompt" || node == "" {return {}, .Definition_Conflict_Or_Invalid}
		publication.kind, publication.node, publication.text = .Prompt, node, text
	case .Restore:
		check_fence(request, workflow, version, revision, a) or_return
		publication.kind = .Restore
	case .Undo:
		publication.kind = .Undo
	case .Redo:
		publication.kind = .Redo
	}
	info := publish(request, publication, a) or_return
	version_object := version_value(request, info, a) or_return
	return object(a, &request.out_of_memory, {"version", version_object}), .None
}

@(private)
import_definition :: proc(request: ^Request, args: gql.Value, a: mem.Allocator) -> (value: gql.Value, failure: Domain_Error) {
	api := request.api
	input, _ := gql.value_get(args, "input")
	workflow := workflow_of(request, input) or_return
	source, ok := api.hooks.load_source(api.hooks.ctx, api.principal, workflow, a)
	if !ok {return {}, .Definition_Unavailable}
	source_tree := projected(request, source, a) or_return

	publication := Publication{kind = .Seed, workflow = workflow, document = source, reason = DEFAULT_REASON}
	publication.request_id, _ = text_arg(input, "requestId")
	if retention, has := int_arg(input, "historyRetention"); has {
		if retention < 0 || retention > MAX_HISTORY_RETENTION {return {}, .Invalid_Retention}
		if !api.hooks.supports_retention {return {}, .Definition_Unavailable}
		publication.has_retention, publication.retention = true, int(retention)
	}
	reason, has_reason := text_arg(input, "reason")
	if has_reason {
		if !valid_reason(reason) {return {}, .Definition_Conflict_Or_Invalid}
		publication.reason = reason
	}
	force := flag_arg(input, "force")
	if force {
		expected, has_expected := text_arg(input, "expectedVersionId")
		revision, has_revision := int_arg(input, "expectedRevision")
		if !has_expected || !has_revision || !has_reason || revision <= 0 {return {}, .Definition_Conflict_Or_Invalid}
		version, valid := parse_version(expected)
		if !valid {return {}, .Invalid_Version}
		if revision >= MAX_REVISION {return {}, .Revision_Out_Of_Range}
		publication.kind = .Force
		publication.version, publication.revision = version, revision
	}

	info, found := current_of(request, workflow, a) or_return
	outcome: string
	rows: []Diff_Row
	switch {
	case force:
		check_fence(request, workflow, publication.version, publication.revision, a) or_return
		info = publish(request, publication, a) or_return
		outcome = "forceUpdated"
	case !found:
		info = publish(request, publication, a) or_return
		outcome = "seeded"
	case:
		current_tree := projected(request, info.document, a) or_return
		rows = json_diff(current_tree, source_tree, a, &request.out_of_memory)
		if request.out_of_memory {return {}, .Definition_Unavailable}
		outcome = "unchanged" if len(rows) == 0 else "differs"
	}
	version_object := version_value(request, info, a) or_return
	return object(a, &request.out_of_memory, {"outcome", gql.v_str(outcome)}, {"version", version_object}, {"diff", diff_value(rows, a, &request.out_of_memory)}), .None
}

@(private)
export_definition :: proc(request: ^Request, args: gql.Value, a: mem.Allocator) -> (value: gql.Value, failure: Domain_Error) {
	api := request.api
	input, _ := gql.value_get(args, "input")
	workflow := workflow_of(request, input) or_return
	wanted, has_wanted := optional_version(input, "versionId") or_return
	info, found := current_of(request, workflow, a) or_return
	if !found {return {}, .Definition_Unavailable}
	document := info.document
	if has_wanted {document = content_of(request, workflow, wanted, a) or_return}
	tree := projected(request, document, a) or_return
	content := json_write(tree, a)
	if content == "" {return {}, .Projection_Failed}
	write := flag_arg(input, "writeToSource")
	files, err := make([]gql.Value, 1, a)
	if err != nil {
		request.out_of_memory = true
		return {}, .Definition_Unavailable
	}
	files[0] = object(a, &request.out_of_memory, {"path", gql.v_str("workflow.json")}, {"content", gql.v_str(content)})
	result := object(a, &request.out_of_memory, {"files", gql.v_list(files)}, {"wroteToSource", gql.v_bool(write)})
	if request.out_of_memory {return {}, .Definition_Unavailable}
	if write {
		if !fits(request, content) {return {}, .Definition_Unavailable}
		if !api.hooks.export_source(api.hooks.ctx, api.principal, workflow, transmute([]u8)content) {
			return {}, .Definition_Unavailable
		}
	}
	return result, .None
}

// ---------------------------------------------------------------------------
// Selection probe
// ---------------------------------------------------------------------------

// The same operation runs against typed sample values. Only the protected text
// differs between runs, so the engine itself decides what a selection reaches.
// No hook is called and no store is opened.
@(private)
Probe :: struct {
	api:       ^Api,
	mark:      string,
	any_grant: bool,
	called:    bool,
	failure:   Domain_Error,
	out_of_memory: bool,
}

@(private)
probe_authorize :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	probe := cast(^Probe)host
	if probe == nil || who != principal(probe.api) {return .Deny}
	op, known := operation_of(kind, field)
	if !known {return .Deny}
	if !probe.any_grant && !(REQUIRED_GRANTS[op] <= probe.api.principal.grants) {
		probe.failure = .Scope_Insufficient
		return .Deny
	}
	return .Allow
}

@(private)
probe_resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, a: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	probe := cast(^Probe)host
	if probe == nil {return {}, .Failed}
	op, known := operation_of(kind, field)
	if !known {return {}, .Failed}
	probe.called = true
	value := probe_value(probe, op, a)
	if probe.out_of_memory {return {}, .Failed}
	return value, .None
}

@(private)
probe_value :: proc(probe: ^Probe, op: Operation, a: mem.Allocator) -> gql.Value {
	mark := gql.v_str(probe.mark)
	one := gql.v_str("1")
	version := object(a, &probe.out_of_memory, {"versionId", one}, {"revision", gql.v_int(1)}, {"documentJson", mark})
	row := object(a, &probe.out_of_memory, {"path", gql.v_str("/a")}, {"op", gql.v_str("replace")}, {"before", mark}, {"after", mark})
	rows, rows_err := make([]gql.Value, 1, a)
	if rows_err != nil {
		probe.out_of_memory = true
		return {}
	}
	rows[0] = row
	switch op {
	case .History:
		audit, err := make([]gql.Value, 1, a)
		if err != nil {
			probe.out_of_memory = true
			return {}
		}
		audit[0] = object(a, &probe.out_of_memory,
			{"auditId", one},
			{"workflowName", gql.v_str("w")},
			{"versionId", one},
			{"operation", gql.v_str("update")},
			{"actor", gql.v_str("a")},
			{"reason", gql.v_str("r")},
			{"createdAt", gql.v_str("t")},
			{"retained", gql.v_bool(true)},
		)
		return gql.v_list(audit)
	case .Definition: return version
	case .Diff: return gql.v_list(rows)
	case .Update, .Update_Prompt, .Restore, .Undo, .Redo: return object(a, &probe.out_of_memory, {"version", version})
	case .Import: return object(a, &probe.out_of_memory, {"outcome", gql.v_str("differs")}, {"version", version}, {"diff", gql.v_list(rows)})
	case .Export:
		files, err := make([]gql.Value, 1, a)
		if err != nil {
			probe.out_of_memory = true
			return {}
		}
		files[0] = object(a, &probe.out_of_memory, {"path", gql.v_str("workflow.json")}, {"content", mark})
		return object(a, &probe.out_of_memory, {"files", gql.v_list(files)}, {"wroteToSource", gql.v_bool(false)})
	}
	return {}
}

@(private)
refuse :: proc(code: gql.Error_Code, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	r := gql.error_response(code, .None, allocator)
	if r.body == nil {return {}, .Out_Of_Memory}
	return r, .None
}

@(private)
probe_run :: proc(probe: ^Probe, body: []byte, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	storage: Schema_Storage
	part := register(&storage, probe_resolve)
	schema := gql.Schema{types = part.types, queries = part.queries, mutations = part.mutations}
	lim := limits()
	server, err := gql.mount(schema, probe_authorize, rawptr(probe), lim)
	if err == .Out_Of_Memory {return {}, .Out_Of_Memory}
	if err != .None {return refuse(.Internal, allocator)}
	response, exec_err := gql.execute_json(&server, principal(probe.api), body, lim, allocator)
	if probe.out_of_memory {
		gql.destroy_response(&response, allocator)
		return {}, .Out_Of_Memory
	}
	return response, exec_err
}

// True when the body is an operation of this schema. No effect and no grant
// follows from the answer.
admits :: proc(api: ^Api, body: []byte, allocator := context.allocator) -> bool {
	if api == nil || len(body) > limits().body_bytes {return false}
	probe := Probe{api = api, mark = "a", any_grant = true}
	response, err := probe_run(&probe, body, allocator)
	if err != .None {return false}
	defer gql.destroy_response(&response, allocator)
	return response.outcome == .Data && probe.called
}

// Fixed vocabulary only. No request text, name or document byte is echoed.
domain_response :: proc(failure: Domain_Error, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	denied := failure == .Scope_Insufficient
	head := `{"errors":[{"message":"` if denied else `{"data":null,"errors":[{"message":"`
	tail := `","extensions":{"code":"FORBIDDEN"}}]}` if denied else `","extensions":{"code":"RESOLVER"}}]}`
	message := DOMAIN_MESSAGES[failure]
	body, err := make([]u8, len(head) + len(message) + len(tail), allocator)
	if err != nil {return {}, .Out_Of_Memory}
	at := copy(body, head)
	at += copy(body[at:], message)
	copy(body[at:], tail)
	if denied {return {body = body, outcome = .Rejected, code = .Forbidden}, .None}
	return {body = body, outcome = .Failed, code = .Resolver}, .None
}

// Settle what the selection reaches before any resolver with effects runs.
// cleared is false when response is the final refusal.
@(private)
preflight :: proc(api: ^Api, body: []byte, allocator: mem.Allocator) -> (budget: int, response: gql.Response, err: gql.Exec_Error, cleared: bool) {
	budget = max(int)
	first := Probe{api = api, mark = "a"}
	base, base_err := probe_run(&first, body, allocator)
	if base_err != .None {return budget, {}, base_err, false}
	defer gql.destroy_response(&base, allocator)
	if first.failure != .None {
		response, err = domain_response(first.failure, allocator)
		return
	}
	// A rejected probe never reached a value. The real run reports the same.
	if base.outcome != .Data || !first.called {return budget, {}, .None, true}
	if .Source not_in api.principal.grants {
		second := Probe{api = api, mark = "b"}
		other, other_err := probe_run(&second, body, allocator)
		if other_err != .None {return budget, {}, other_err, false}
		same := other.outcome == .Data && string(other.body) == string(base.body)
		gql.destroy_response(&other, allocator)
		if !same {
			response, err = domain_response(.Scope_Insufficient, allocator)
			return
		}
	}
	wide := Probe{api = api, mark = "aa"}
	longer, longer_err := probe_run(&wide, body, allocator)
	if longer_err != .None {return budget, {}, longer_err, false}
	defer gql.destroy_response(&longer, allocator)
	if copies := len(longer.body) - len(base.body); copies > 0 {
		budget = (limits().response_bytes - len(base.body) - RESPONSE_SLACK) / copies
	}
	return budget, {}, .None, true
}

// Answer one JSON request body. The caller releases the response with
// gql.destroy_response.
execute :: proc(api: ^Api, who: rawptr, body: []byte, allocator := context.allocator) -> (gql.Response, gql.Exec_Error) {
	if api == nil || who != principal(api) {return refuse(.Unauthenticated, allocator)}
	lim := limits()
	if len(body) > lim.body_bytes {return refuse(.Resource_Limit, allocator)}
	budget, early, early_err, cleared := preflight(api, body, allocator)
	if !cleared {return early, early_err}
	request := Request{api = api, budget = budget}
	server, err := gql.mount(api.schema, authorize, rawptr(&request), lim)
	if err == .Out_Of_Memory {return {}, .Out_Of_Memory}
	if err != .None {return refuse(.Internal, allocator)}
	response, exec_err := gql.execute_json(&server, who, body, lim, allocator)
	if request.out_of_memory {
		gql.destroy_response(&response, allocator)
		return {}, .Out_Of_Memory
	}
	if exec_err != .None {return response, exec_err}
	if request.over_budget {
		gql.destroy_response(&response, allocator)
		return refuse(.Resource_Limit, allocator)
	}
	if response.outcome != .Data && request.failure != .None {
		gql.destroy_response(&response, allocator)
		return domain_response(request.failure, allocator)
	}
	return response, .None
}

// The transport callback shape. The service limits are fixed.
transport_execute :: proc(ctx, who: rawptr, body: []byte, _: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return execute(cast(^Api)ctx, who, body, allocator)
}
