#+build darwin
package main

// `noko routine serve`: one authenticated loopback GraphQL request over the same
// operator path as the CLI. The launch line fixes the store, the single allowed
// action and, for a write, the target or workflow, request ID, expected
// revision and catalog token. The private stdin credential fixes the caller
// identity and scope. A request supplies only the edit content.
//
// The wire shape follows the legacy machine SDL. A write is first compiled by
// the engine against a side effect free probe that returns the worst case
// projection. Only a request that passes it is dispatched, once, so a committed
// write can always be answered.
// See docs/migration/noko-routine-owner-payload.md.

import "core:mem"
import "core:strings"
import "core:time"
import catalog "../../catalog"
import flowapi "../../flowapi"
import pdfcli "../../pdfcli"
import routine "../../routine"
import routinestore "../../routine/store"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

ROUTINE_SERVE_USAGE :: "usage: noko routine serve --routine-store ROOT --once (--read [--target ID] | --mutate ACTION [--target ID] [--workflow ID --catalog-token SNAPSHOT] [--request-id R] [--expected-revision N])\n"
ROUTINE_SERVE_HELP :: `usage: noko routine serve --routine-store ROOT --once --read [--target ID]
       noko routine serve --routine-store ROOT --once --mutate create --workflow ID --catalog-token SNAPSHOT --request-id R
       noko routine serve --routine-store ROOT --once --mutate disable|set-status|set-overlap-policy|complete|delete --target ID --request-id R --expected-revision N
Serve exactly one request on 127.0.0.1 over GraphQL. stdin carries either 64
lowercase hex characters and one LF (the local owner, Operate scope) or the
launcher record "noko-routine-credential-v1", the 64 hex token, the owner ID
and read, operate or admin, one per line, then EOF. The request sends the token
as "Authorization: Bearer <secret>". stdout receives the URL. The server stops
after 60 seconds (hard alarm at 61) and the response is at most 64 KiB.
Query:    routine(routineId, active, queued)  routines(filter)
Mutation: createRoutine setRoutineStatus setRoutineOverlapPolicy
          completeRoutine deleteRoutine (each takes input)
--read mounts only the two queries. --mutate mounts only the one mutation.
`

ROUTINE_QUERY_PLACEHOLDER :: "routineUnavailable"
ROUTINE_DIAGNOSTIC :: "Recorded locally. It fires only while noko events serve runs with this routine store."
ROUTINE_CREDENTIAL_HEADER :: "noko-routine-credential-v1\n"
ROUTINE_CREDENTIAL_MAX :: 512

Routine_Launch :: struct {
	root:     string,
	read:     bool,
	mutate:   Routine_Verb,
	target:   string,
	workflow: string,
	request:  string,
	command:  routine.Command, // launch bound fields only
}

// Every flag is checked before stdin, a bind or the store.
routine_serve_parse :: proc(tail: []string) -> (out: Routine_Launch, help: bool, ok: bool) {
	if len(tail) == 1 && tail[0] == "--help" { return {}, true, true }
	FLAGS :: [?]string{"--routine-store", "--target", "--workflow", "--catalog-token", "--request-id", "--expected-revision", "--mutate", "--once", "--read"}
	flags := FLAGS
	values: [len(FLAGS)]string
	seen: [len(FLAGS)]bool
	i := 0
	for i < len(tail) {
		slot := -1
		for f, k in flags {
			if f == tail[i] { slot = k }
		}
		if slot < 0 || seen[slot] { return }
		seen[slot] = true
		if tail[i] == "--once" || tail[i] == "--read" {
			i += 1
			continue
		}
		if i + 1 >= len(tail) { return }
		values[slot] = tail[i + 1]
		i += 2
	}
	root, has_root := values[0], seen[0]
	target, has_target := values[1], seen[1]
	workflow, has_workflow := values[2], seen[2]
	token, has_token := values[3], seen[3]
	request, has_request := values[4], seen[4]
	revision, has_revision := values[5], seen[5]
	action, has_mutate := values[6], seen[6]
	once, read := seen[7], seen[8]
	if !has_root || len(root) == 0 || root[0] != '/' || !once || read == has_mutate { return }
	out.root, out.read = root, read
	if has_target {
		if !routine.hex_id_valid(target) { return }
		out.target = target
	}
	if read {
		if has_workflow || has_token || has_request || has_revision { return }
		return out, false, true
	}
	out.mutate = routine_verb(action) or_return
	if out.mutate == .Inspect || out.mutate == .List { return }
	if !has_request || !routine.hex_id_valid(request) { return }
	out.request = request
	c := &out.command
	if out.mutate == .Create {
		if has_target || has_revision || !has_workflow || !has_token { return }
		snapshot := catalog.cli_snapshot(token) or_return
		if !routine.workflow_valid(workflow) || snapshot.id != workflow { return }
		out.workflow = workflow
		c.action, c.workflow = .Create, workflow
		c.authority, c.sequence = snapshot.authority, snapshot.sequence
	} else {
		if has_workflow || has_token || !has_target || !has_revision { return }
		c.target = target
		c.expected = routine_decimal(revision) or_return
	}
	return out, false, true
}

// ---------------------------------------------------------------------------
// Caller identity
// ---------------------------------------------------------------------------

// The identity and scope the launcher provisioned. No request can change them.
Routine_Identity :: struct {
	authenticated: bool,
	scope:         routine.Scope,
	owner:         [routine.OWNER_MAX]u8,
	owner_len:     int,
}

routine_identity_owner :: proc(id: ^Routine_Identity) -> string {
	return string(id.owner[:id.owner_len])
}

@(private = "file")
routine_token_ok :: proc(s: string) -> bool {
	if len(s) != CATALOG_SERVE_TOKEN_BYTES { return false }
	for i in 0 ..< len(s) {
		b := s[i]
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')) { return false }
	}
	return true
}

// Exactly one of the two credential forms. Mixed or extra bytes are refused.
routine_credential_parse :: proc(data: string, token: ^[CATALOG_SERVE_TOKEN_BYTES]u8, id: ^Routine_Identity) -> bool {
	if len(data) == 0 || data[len(data) - 1] != '\n' { return false }
	secret, owner := "", ROUTINE_PRINCIPAL
	scope := routine.Scope.Operate
	if strings.has_prefix(data, ROUTINE_CREDENTIAL_HEADER) {
		rest := data[len(ROUTINE_CREDENTIAL_HEADER):]
		lines: [3]string
		for &line in lines {
			end := strings.index_byte(rest, '\n')
			if end < 0 { return false }
			line, rest = rest[:end], rest[end + 1:]
		}
		if rest != "" { return false }
		secret, owner = lines[0], lines[1]
		switch lines[2] {
		case "read": scope = .Read
		case "operate": scope = .Operate
		case "admin": scope = .Admin
		case: return false
		}
		if !routine.text_valid(owner, routine.OWNER_MAX, true) { return false }
		for i in 0 ..< len(owner) {
			if owner[i] < 0x20 || owner[i] == 0x7f { return false }
		}
	} else {
		secret = data[:len(data) - 1]
	}
	if !routine_token_ok(secret) { return false }
	copy(token[:], secret)
	id.scope = scope
	id.owner_len = copy(id.owner[:], owner)
	return true
}

// The whole private stdin up to EOF, never a terminal.
@(private = "file")
routine_secret_read :: proc(ctx: rawptr, out: ^[CATALOG_SERVE_TOKEN_BYTES]u8) -> bool {
	server := cast(^Routine_Server)ctx
	if server == nil { return false }
	stage: [ROUTINE_CREDENTIAL_MAX + 1]u8
	defer mem.zero_explicit(raw_data(stage[:]), len(stage))
	total, ok := catalog_serve_read_all(stage[:])
	return ok && routine_credential_parse(string(stage[:total]), out, &server.identity)
}

// ---------------------------------------------------------------------------
// Refusals
// ---------------------------------------------------------------------------

Routine_Refusal :: enum u8 {
	None,
	Unauthenticated,
	Scope,
	Grant,
	Server_Store,
	Invalid,
	Missing,
	Stale,
	Request_Conflict,
	Unapproved,
	Transition,
	Exhausted,
	Time,
	Busy,
	Missing_Store,
	Range,
	Corrupt,
	Unsafe,
	Storage,
	Unknown_Commit,
	Unreleased_Commit,
	Memory,
}

@(private = "file", rodata)
ROUTINE_REFUSALS := [Routine_Refusal][2]string {
	.None             = {"", ""},
	.Unauthenticated  = {"UNAUTHENTICATED", "identity"},
	.Scope            = {"FORBIDDEN", "scope"},
	.Grant            = {"FORBIDDEN", "grant"},
	.Server_Store     = {"INVALID_ROUTINE", "server-managed-store"},
	.Invalid          = {"INVALID_ROUTINE", "invalid"},
	.Missing          = {"INVALID_ROUTINE", "missing"},
	.Stale            = {"INVALID_ROUTINE", "stale"},
	.Request_Conflict = {"INVALID_ROUTINE", "request-conflict"},
	.Unapproved       = {"INVALID_ROUTINE", "unapproved"},
	.Transition       = {"INVALID_ROUTINE", "transition"},
	.Exhausted        = {"INVALID_ROUTINE", "exhausted"},
	.Time             = {"INVALID_ROUTINE", "time"},
	.Busy             = {"ROUTINE_UNAVAILABLE", "busy"},
	.Missing_Store    = {"ROUTINE_UNAVAILABLE", "missing-store"},
	.Range            = {"ROUTINE_IO_FAILURE", "range"},
	.Corrupt          = {"ROUTINE_IO_FAILURE", "corrupt"},
	.Unsafe           = {"ROUTINE_IO_FAILURE", "unsafe"},
	.Storage          = {"ROUTINE_IO_FAILURE", "storage"},
	.Unknown_Commit   = {"ROUTINE_IO_FAILURE", "unknown-commit"},
	.Unreleased_Commit = {"ROUTINE_IO_FAILURE", "committed-unreleased"},
	.Memory           = {"ROUTINE_IO_FAILURE", "memory"},
}

@(private = "file")
routine_refusal_of :: proc(e: routine.Error) -> Routine_Refusal {
	switch e {
	case .None: return .None
	case .Invalid: return .Invalid
	case .Missing: return .Missing
	case .Stale: return .Stale
	case .Transition: return .Transition
	case .Unapproved: return .Unapproved
	case .Exhausted: return .Exhausted
	case .Time: return .Time
	case .Request_Conflict: return .Request_Conflict
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe
	case .Corrupt: return .Corrupt
	case .Missing_Store: return .Missing_Store
	case .Storage: return .Storage
	case .Unknown: return .Unknown_Commit
	case .Out_Of_Memory: return .Memory
	}
	return .Storage
}

// A fixed errors-only envelope. It never carries SQL, paths, owners or input.
@(private = "file")
routine_refused_response :: proc(refusal: Routine_Refusal, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	entry := ROUTINE_REFUSALS[refusal]
	body, err := strings.concatenate({
		`{"errors":[{"message":"Routine request refused","extensions":{"code":"`, entry[0],
		`","reason":"`, entry[1], `"}}]}`,
	}, allocator)
	if err != nil { return {}, .Out_Of_Memory }
	return gql.Response{body = transmute([]u8)body, outcome = .Rejected, code = .Resolver}, .None
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

Routine_Phase :: enum u8 {
	Probe,
	Answer,
}

// Keep at a stable address for the whole run.
Routine_Server :: struct {
	session:    rs.Runtime_Session,
	identity:   Routine_Identity,
	launch:     Routine_Launch,
	phase:      Routine_Phase,
	refusal:    Routine_Refusal, // first refusal of the current request
	command:    routine.Command, // owned by allocator during one request
	allocator:  mem.Allocator, // the transport's, never the engine arena
	probed:     bool,
	result:     ^routinestore.Snapshot, // the committed record during the answer
	dispatches: int,

	status_values:   [3]string,
	policy_values:   [4]string,
	record_fields:   [26]gql.Field_Def,
	simulation:      [3]gql.Field_Def,
	error_fields:    [2]gql.Field_Def,
	list_fields:     [2]gql.Field_Def,
	query_fields:    [2]gql.Field_Def,
	mutation_fields: [4]gql.Field_Def,
	filter_inputs:   [4]gql.Input_Field,
	create_inputs:   [15]gql.Input_Field,
	complete_inputs: [3]gql.Input_Field,
	status_inputs:   [3]gql.Input_Field,
	overlap_inputs:  [5]gql.Input_Field,
	delete_inputs:   [2]gql.Input_Field,
	types:           [14]gql.Type_Def,
	read_args:       [4]gql.Input_Field,
	list_args:       [1]gql.Input_Field,
	write_args:      [1]gql.Input_Field,
	queries:         [2]gql.Root,
	mutations:       [1]gql.Root,
	schema:          gql.Schema,
	shot:            Oneshot,
}

routine_root_name :: proc(v: Routine_Verb) -> string {
	#partial switch v {
	case .Create: return "createRoutine"
	case .Disable, .Set_Status: return "setRoutineStatus"
	case .Set_Overlap_Policy: return "setRoutineOverlapPolicy"
	case .Complete: return "completeRoutine"
	case .Delete: return "deleteRoutine"
	}
	return ""
}

routine_input_name :: proc(v: Routine_Verb) -> string {
	#partial switch v {
	case .Create: return "CreateRoutineInput"
	case .Disable, .Set_Status: return "SetRoutineStatusInput"
	case .Set_Overlap_Policy: return "SetRoutineOverlapPolicyInput"
	case .Complete: return "CompleteRoutineInput"
	case .Delete: return "DeleteRoutineInput"
	}
	return ""
}

routine_principal :: proc(s: ^Routine_Server) -> rawptr {
	return rawptr(&s.identity)
}

routine_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
routine_schema_init :: proc(s: ^Routine_Server) {
	s.status_values = {"ACTIVE", "DISABLED", "COMPLETED"}
	s.policy_values = {"skip", "cancelRunning", "queue", "concurrent"}
	s.record_fields = {
		{name = "routineId", type = gql.ty_nn("String")},
		{name = "name", type = gql.ty_nn("String")},
		{name = "instruction", type = gql.ty("String")},
		{name = "task", type = gql.ty_nn("String")},
		{name = "schedule", type = gql.ty_nn("String")},
		{name = "timezone", type = gql.ty("String")},
		{name = "workflowName", type = gql.ty_nn("String")},
		{name = "completionCriteria", type = gql.ty("String")},
		{name = "status", type = gql.ty_nn("GraphqlRoutineStatus")},
		{name = "createdAt", type = gql.ty_nn("String")},
		{name = "updatedAt", type = gql.ty_nn("String")},
		{name = "completedAt", type = gql.ty("String")},
		{name = "completionNote", type = gql.ty("String")},
		{name = "lastRunAt", type = gql.ty("String")},
		{name = "runCount", type = gql.ty_nn("Int")},
		{name = "sourceId", type = gql.ty_nn("String")},
		{name = "bindingId", type = gql.ty_nn("String")},
		{name = "deactivateWorkflowOnCompletion", type = gql.ty_nn("Boolean")},
		{name = "overlapPolicy", type = gql.ty("EventOverlapPolicy")},
		{name = "maxQueuedRuns", type = gql.ty("Int")},
		{name = "maxConcurrentRuns", type = gql.ty("Int")},
		{name = "botId", type = gql.ty("String")},
		// Local additive projections.
		{name = "revision", type = gql.ty_nn("String")},
		{name = "deleted", type = gql.ty_nn("Boolean")},
		{name = "every", type = gql.ty_nn("String")},
		{name = "simulation", type = gql.ty("RoutineSimulation")},
	}
	s.simulation = {
		{name = "decision", type = gql.ty_nn("String")},
		{name = "active", type = gql.ty_nn("String")},
		{name = "queued", type = gql.ty_nn("String")},
	}
	s.error_fields = {
		{name = "code", type = gql.ty_nn("String")},
		{name = "message", type = gql.ty_nn("String")},
	}
	s.list_fields = {
		{name = "routines", type = gql.ty_nn_list_nn_items("Routine")},
		{name = "errors", type = gql.ty_nn_list_nn_items("RoutineError")},
	}
	s.query_fields = {
		{name = "routine", type = gql.ty("Routine")},
		{name = "errors", type = gql.ty_nn_list_nn_items("RoutineError")},
	}
	s.mutation_fields = {
		{name = "accepted", type = gql.ty_nn("Boolean")},
		{name = "routine", type = gql.ty("Routine")},
		{name = "diagnostics", type = gql.ty_nn_list_nn_items("String")},
		{name = "errors", type = gql.ty_nn_list_nn_items("RoutineError")},
	}
	s.filter_inputs = {
		{name = "status", type = gql.ty("GraphqlRoutineStatus")},
		{name = "workflowName", type = gql.ty("String")},
		{name = "limit", type = gql.ty("Int")},
		{name = "routineStoreRoot", type = gql.ty("String")},
	}
	s.create_inputs = {
		{name = "name", type = gql.ty_nn("String")},
		{name = "instruction", type = gql.ty("String")},
		{name = "task", type = gql.ty_nn("String")},
		{name = "schedule", type = gql.ty("String")},
		{name = "every", type = gql.ty("String")},
		{name = "timezone", type = gql.ty("String")},
		{name = "workflowName", type = gql.ty_nn("String")},
		{name = "completionCriteria", type = gql.ty("String")},
		{name = "eventRoot", type = gql.ty("String")},
		{name = "routineStoreRoot", type = gql.ty("String")},
		{name = "deactivateWorkflowOnCompletion", type = gql.ty("Boolean")},
		{name = "overlapPolicy", type = gql.ty("EventOverlapPolicy")},
		{name = "maxQueuedRuns", type = gql.ty("Int")},
		{name = "maxConcurrentRuns", type = gql.ty("Int")},
		{name = "botId", type = gql.ty("String")},
	}
	s.complete_inputs = {
		{name = "routineId", type = gql.ty_nn("String")},
		{name = "note", type = gql.ty("String")},
		{name = "routineStoreRoot", type = gql.ty("String")},
	}
	s.status_inputs = {
		{name = "routineId", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("GraphqlRoutineStatus")},
		{name = "routineStoreRoot", type = gql.ty("String")},
	}
	s.overlap_inputs = {
		{name = "routineId", type = gql.ty_nn("String")},
		{name = "overlapPolicy", type = gql.ty("EventOverlapPolicy")},
		{name = "maxQueuedRuns", type = gql.ty("Int")},
		{name = "maxConcurrentRuns", type = gql.ty("Int")},
		{name = "routineStoreRoot", type = gql.ty("String")},
	}
	s.delete_inputs = {
		{name = "routineId", type = gql.ty_nn("String")},
		{name = "routineStoreRoot", type = gql.ty("String")},
	}
	s.types = {
		{name = "Routine", kind = .Object, fields = s.record_fields[:]},
		{name = "RoutineSimulation", kind = .Object, fields = s.simulation[:]},
		{name = "RoutineError", kind = .Object, fields = s.error_fields[:]},
		{name = "RoutineListPayload", kind = .Object, fields = s.list_fields[:]},
		{name = "RoutineQueryPayload", kind = .Object, fields = s.query_fields[:]},
		{name = "RoutineMutationPayload", kind = .Object, fields = s.mutation_fields[:]},
		{name = "GraphqlRoutineStatus", kind = .Enum, values = s.status_values[:]},
		{name = "EventOverlapPolicy", kind = .Enum, values = s.policy_values[:]},
		{name = "RoutineFilter", kind = .Input_Object, inputs = s.filter_inputs[:]},
		{name = "CreateRoutineInput", kind = .Input_Object, inputs = s.create_inputs[:]},
		{name = "CompleteRoutineInput", kind = .Input_Object, inputs = s.complete_inputs[:]},
		{name = "SetRoutineStatusInput", kind = .Input_Object, inputs = s.status_inputs[:]},
		{name = "SetRoutineOverlapPolicyInput", kind = .Input_Object, inputs = s.overlap_inputs[:]},
		{name = "DeleteRoutineInput", kind = .Input_Object, inputs = s.delete_inputs[:]},
	}
	if s.launch.read {
		s.read_args = {
			{name = "routineId", type = gql.ty_nn("String")},
			{name = "routineStoreRoot", type = gql.ty("String")},
			{name = "active", type = gql.ty("String")},
			{name = "queued", type = gql.ty("String")},
		}
		s.list_args = {{name = "filter", type = gql.ty("RoutineFilter")}}
		s.queries = {
			{name = "routine", args = s.read_args[:], result = gql.ty_nn("RoutineQueryPayload"), resolve = routine_resolve},
			{name = "routines", args = s.list_args[:], result = gql.ty_nn("RoutineListPayload"), resolve = routine_resolve},
		}
		s.schema = {types = s.types[:], queries = s.queries[:]}
		return
	}
	s.write_args = {{name = "input", type = gql.ty_nn(routine_input_name(s.launch.mutate))}}
	s.queries[0] = {name = ROUTINE_QUERY_PLACEHOLDER, result = gql.ty("String"), resolve = routine_resolve}
	s.mutations[0] = {name = routine_root_name(s.launch.mutate), args = s.write_args[:], result = gql.ty_nn("RoutineMutationPayload"), resolve = routine_resolve}
	s.schema = {types = s.types[:], queries = s.queries[:1], mutations = s.mutations[:]}
}

routine_server_init :: proc(server: ^Routine_Server, launch: Routine_Launch) {
	server^ = {}
	server.launch = launch
	rs.rs_init(&server.session)
	routine_schema_init(server)
}

routine_server_mount_ok :: proc(server: ^Routine_Server) -> bool {
	_, err := gql.mount(server.schema, routine_authorize, rawptr(server), routine_limits())
	return err == .None
}

// ---------------------------------------------------------------------------
// Admission
// ---------------------------------------------------------------------------

// An argument that was supplied with a value.
@(private = "file")
routine_arg :: proc(args: gql.Value, name: string) -> (gql.Value, bool) {
	v, found := gql.value_get(args, name)
	if !found || v.kind == .Null || v.kind == .Absent { return {}, false }
	return v, true
}

@(private = "file")
routine_text_arg :: proc(args: gql.Value, name: string) -> (string, bool) {
	v, found := routine_arg(args, name)
	return v.s, found
}

// The launch ceiling: one root, and for a write one target or workflow.
@(private = "file")
routine_granted :: proc(launch: Routine_Launch, kind: gql.Op_Kind, field: string, input: gql.Value) -> bool {
	if launch.read {
		if kind != .Query { return false }
		if field == "routines" { return launch.target == "" }
		id, _ := routine_text_arg(input, "routineId")
		return field == "routine" && (launch.target == "" || id == launch.target)
	}
	if kind != .Mutation || field != routine_root_name(launch.mutate) { return false }
	if launch.mutate == .Create {
		workflow, _ := routine_text_arg(input, "workflowName")
		return workflow == launch.workflow
	}
	id, _ := routine_text_arg(input, "routineId")
	if launch.mutate == .Disable {
		status, _ := routine_text_arg(input, "status")
		if status != "DISABLED" { return false }
	}
	return id == launch.target
}

// Identity, scope, grant and server managed roots, all before any resolver.
@(private = "file")
routine_gate :: proc(server: ^Routine_Server, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> Routine_Refusal {
	authenticated := principal != nil && principal == routine_principal(server) && server.identity.authenticated
	input := args
	if v, has := routine_arg(args, "input"); has { input = v }
	if field == "routines" {
		input, _ = routine_arg(args, "filter")
	}
	need := routine.Scope.Read if kind == .Query else routine.Scope.Operate
	switch routine.admit(authenticated, server.identity.scope, need, routine_granted(server.launch, kind, field, input)) {
	case .Unauthenticated: return .Unauthenticated
	case .Scope_Insufficient: return .Scope
	case .Grant_Mismatch: return .Grant
	case .Allow:
	}
	_, store_root := routine_arg(input, "routineStoreRoot")
	_, event_root := routine_arg(input, "eventRoot")
	return .Server_Store if store_root || event_root else .None
}

@(private = "file")
routine_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Routine_Server)host
	if server == nil { return .Deny }
	if refusal := routine_gate(server, principal, kind, field, args); refusal != .None {
		if server.refusal == .None { server.refusal = refusal }
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// Caps are positive GraphQL integers.
@(private = "file")
routine_cap_arg :: proc(input: gql.Value, name: string, arena: mem.Allocator) -> (text: string, present: bool, ok: bool) {
	v, found := routine_arg(input, name)
	if !found { return "", false, true }
	if v.i < 1 || v.i > i64(max(i32)) { return "", false, false }
	out := make([]u8, 20, arena)
	n := len(out)
	rest := v.i
	for rest > 0 && n > 0 {
		n -= 1
		out[n] = u8('0' + rest % 10)
		rest /= 10
	}
	return string(out[n:]), true, true
}

@(private = "file")
routine_status_arg :: proc(name: string) -> (routine.Status, bool) {
	switch name {
	case "ACTIVE": return .Active, true
	case "DISABLED": return .Disabled, true
	case "COMPLETED": return .Completed, true
	}
	return {}, false
}

// The typed edit of one admitted mutation. Strings borrow the engine arena.
@(private = "file")
routine_request :: proc(server: ^Routine_Server, args: gql.Value, arena: mem.Allocator) -> (c: routine.Command, ok: bool) {
	c = server.launch.command
	input := routine_arg(args, "input") or_return
	policy_text, has_policy := routine_text_arg(input, "overlapPolicy")
	queue_cap, has_queue := routine_cap_arg(input, "maxQueuedRuns", arena) or_return
	concurrency_cap, has_concurrency := routine_cap_arg(input, "maxConcurrentRuns", arena) or_return
	#partial switch server.launch.mutate {
	case .Create:
		c.name = routine_text_arg(input, "name") or_return
		c.task = routine_text_arg(input, "task") or_return
		every, has_every := routine_text_arg(input, "every")
		schedule, has_schedule := routine_text_arg(input, "schedule")
		if has_every == has_schedule { return }
		if has_every {
			c.step_minutes = routine.parse_every(every) or_return
		} else {
			c.step_minutes = routine.parse_schedule(schedule) or_return
		}
		c.criteria, c.has_criteria = routine_text_arg(input, "completionCriteria")
		c.instruction, c.has_instruction = routine_text_arg(input, "instruction")
		c.timezone, c.has_timezone = routine_text_arg(input, "timezone")
		c.bot_id, c.has_bot_id = routine_text_arg(input, "botId")
		if flag, has := routine_arg(input, "deactivateWorkflowOnCompletion"); has && flag.b { return }
		c.policy, c.cap = routine_overlap(policy_text, queue_cap, concurrency_cap, has_policy, has_queue, has_concurrency) or_return
	case .Disable, .Set_Status:
		status := routine_text_arg(input, "status") or_return
		c.action = .Set_Status
		c.status = routine_status_arg(status) or_return
	case .Set_Overlap_Policy:
		// Absent policy and caps clear the override.
		c.action = .Set_Overlap
		c.policy, c.cap = routine_overlap(policy_text, queue_cap, concurrency_cap, has_policy, has_queue, has_concurrency) or_return
	case .Complete:
		c.action = .Complete
		c.note, c.has_note = routine_text_arg(input, "note")
	case .Delete:
		c.action = .Delete
	case:
		return
	}
	if !routine.command_valid(c) { return }
	return c, true
}

// ---------------------------------------------------------------------------
// Projection
// ---------------------------------------------------------------------------

@(private = "file")
routine_gql_status :: proc(status: string) -> string {
	switch status {
	case "active": return "ACTIVE"
	case "disabled": return "DISABLED"
	}
	return "COMPLETED"
}

@(private = "file")
routine_text_value :: proc(s: string, present: bool, arena: mem.Allocator, failed: ^bool) -> gql.Value {
	if !present { return gql.v_null() }
	out, err := strings.clone(s, arena)
	if err != nil { failed^ = true }
	return gql.v_str(out)
}

@(private = "file")
routine_object :: proc(fields: []gql.Field_Value, arena: mem.Allocator) -> (gql.Value, bool) {
	out, err := make([]gql.Field_Value, len(fields), arena)
	if err != nil { return {}, false }
	copy(out, fields)
	return gql.v_obj(out), true
}

// Copies a view into the request arena as a Routine object. A cap that does not
// fit a GraphQL Int is refused, never truncated.
@(private = "file")
routine_value :: proc(v: Routine_View, simulation: gql.Value, arena: mem.Allocator) -> (gql.Value, Routine_Refusal) {
	if v.queue_cap > u32(max(i32)) || v.concurrency_cap > u32(max(i32)) { return {}, .Range }
	failed := false
	source, serr := strings.concatenate({v.id, "-cron"}, arena)
	binding, berr := strings.concatenate({v.id, "-binding"}, arena)
	if serr != nil || berr != nil { return {}, .Memory }
	a := arena
	fields := [26]gql.Field_Value {
		{"routineId", routine_text_value(v.id, true, a, &failed)},
		{"name", routine_text_value(v.name, true, a, &failed)},
		{"instruction", routine_text_value(v.meta.instruction, v.meta.has_instruction, a, &failed)},
		{"task", routine_text_value(v.task, true, a, &failed)},
		{"schedule", routine_text_value(v.schedule, true, a, &failed)},
		{"timezone", routine_text_value(v.meta.timezone, v.meta.has_timezone, a, &failed)},
		{"workflowName", routine_text_value(v.workflow, true, a, &failed)},
		{"completionCriteria", routine_text_value(v.criteria, v.has_criteria, a, &failed)},
		{"status", routine_text_value(routine_gql_status(v.status), true, a, &failed)},
		{"createdAt", routine_text_value(v.created, true, a, &failed)},
		{"updatedAt", routine_text_value(v.updated, true, a, &failed)},
		{"completedAt", routine_text_value(v.completed, v.has_completed, a, &failed)},
		{"completionNote", routine_text_value(v.note, v.has_note, a, &failed)},
		{"lastRunAt", gql.v_null()},
		{"runCount", gql.v_int(0)},
		{"sourceId", gql.v_str(source)},
		{"bindingId", gql.v_str(binding)},
		{"deactivateWorkflowOnCompletion", gql.v_bool(false)},
		{"overlapPolicy", routine_text_value(v.policy, v.has_policy, a, &failed)},
		{"maxQueuedRuns", gql.v_int(i64(v.queue_cap)) if v.queue_cap != 0 else gql.v_null()},
		{"maxConcurrentRuns", gql.v_int(i64(v.concurrency_cap)) if v.concurrency_cap != 0 else gql.v_null()},
		{"botId", routine_text_value(v.meta.bot_id, v.meta.has_bot_id, a, &failed)},
		{"revision", routine_text_value(v.revision, true, a, &failed)},
		{"deleted", gql.v_bool(v.deleted)},
		{"every", routine_text_value(v.every, true, a, &failed)},
		{"simulation", simulation},
	}
	out, ok := routine_object(fields[:], arena)
	if !ok || failed { return {}, .Memory }
	return out, .None
}

@(private = "file")
routine_mutation_payload :: proc(record: gql.Value, arena: mem.Allocator) -> (gql.Value, Routine_Refusal) {
	diagnostics, err := make([]gql.Value, 1, arena)
	if err != nil { return {}, .Memory }
	diagnostics[0] = gql.v_str(ROUTINE_DIAGNOSTIC)
	fields := [4]gql.Field_Value {
		{"accepted", gql.v_bool(true)},
		{"routine", record},
		{"diagnostics", gql.v_list(diagnostics)},
		{"errors", gql.v_list(nil)},
	}
	out, ok := routine_object(fields[:], arena)
	return out, .None if ok else .Memory
}

// The widest values the committed record can have, so that a probe response
// that fits guarantees that the real one fits.
@(private = "file")
routine_probe_view :: proc(c: routine.Command, prior: routine.Record) -> Routine_View {
	v := Routine_View {
		id = "00000000000000000000000000000000", name = prior.name, task = prior.task, workflow = prior.workflow,
		schedule = "*/60 * * * *", every = "60m",
		criteria = prior.criteria, has_criteria = prior.has_criteria,
		status = "completed", policy = "cancelRunning", has_policy = true,
		created = "0000-00-00T00:00:00.000Z", updated = "0000-00-00T00:00:00.000Z",
		completed = "0000-00-00T00:00:00.000Z", has_completed = true,
		note = prior.note, has_note = prior.has_note,
		revision = "9223372036854775807", queue_cap = u32(max(i32)), concurrency_cap = u32(max(i32)),
		meta = prior.meta,
	}
	if c.action == .Create {
		v.name, v.task, v.workflow = c.name, c.task, c.workflow
		v.criteria, v.has_criteria = c.criteria, c.has_criteria
		v.meta = c.meta
	}
	if c.has_note { v.note, v.has_note = c.note, true }
	return v
}

// ---------------------------------------------------------------------------
// Resolvers
// ---------------------------------------------------------------------------

@(private = "file")
routine_read :: proc(server: ^Routine_Server, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, Routine_Refusal) {
	root := server.launch.root
	actor := routine_identity_owner(&server.identity)
	admin := server.identity.scope == .Admin
	if field == "routines" {
		filter := routinestore.Filter{limit = routine.LIST_MAX}
		input, _ := routine_arg(args, "filter")
		if status, has := routine_text_arg(input, "status"); has {
			s, ok := routine_status_arg(status)
			if !ok { return {}, .Invalid }
			filter.status, filter.has_status = s, true
		}
		if workflow, has := routine_text_arg(input, "workflowName"); has {
			if !routine.workflow_valid(workflow) { return {}, .Invalid }
			filter.workflow = workflow
		}
		if limit, has := routine_arg(input, "limit"); has {
			if limit.i < 1 || limit.i > routine.LIST_MAX { return {}, .Invalid }
			filter.limit = int(limit.i)
		}
		page, err := routinestore.list(root, actor, filter, context.allocator, admin)
		if err != .None { return {}, routine_refusal_of(err) }
		defer routinestore.destroy_page(&page)
		items, aerr := make([]gql.Value, len(page.items), arena)
		if aerr != nil { return {}, .Memory }
		for item, i in page.items {
			value, refusal := routine_value(routine_view(item.record, arena), gql.v_null(), arena)
			if refusal != .None { return {}, refusal }
			items[i] = value
		}
		fields := [2]gql.Field_Value{{"routines", gql.v_list(items)}, {"errors", gql.v_list(nil)}}
		out, ok := routine_object(fields[:], arena)
		return out, .None if ok else .Memory
	}
	id, _ := routine_text_arg(args, "routineId")
	active, has_active := routine_text_arg(args, "active")
	queued, has_queued := routine_text_arg(args, "queued")
	if has_active != has_queued { return {}, .Invalid }
	counts: routine.Counts
	if has_active {
		a, aok := routine_u32(active, true)
		q, qok := routine_u32(queued, true)
		if !aok || !qok { return {}, .Invalid }
		counts = {a, q}
	}
	snap, err := routinestore.get(root, actor, id, context.allocator, admin)
	if err != .None { return {}, routine_refusal_of(err) }
	defer routinestore.destroy(&snap)
	simulation := gql.v_null()
	if has_active {
		// The catalog selection must not live in the engine's request arena.
		context.allocator = server.allocator
		verdict, next := routine_simulate(snap.record, counts, actor)
		active_text := strings.builder_make(arena)
		queued_text := strings.builder_make(arena)
		strings.write_u64(&active_text, u64(next.active))
		strings.write_u64(&queued_text, u64(next.queued))
		fields := [3]gql.Field_Value {
			{"decision", gql.v_str(routine_verdict_name(verdict))},
			{"active", gql.v_str(strings.to_string(active_text))},
			{"queued", gql.v_str(strings.to_string(queued_text))},
		}
		value, ok := routine_object(fields[:], arena)
		if !ok { return {}, .Memory }
		simulation = value
	}
	record, refusal := routine_value(routine_view(snap.record, arena), simulation, arena)
	if refusal != .None { return {}, refusal }
	fields := [2]gql.Field_Value{{"routine", record}, {"errors", gql.v_list(nil)}}
	out, ok := routine_object(fields[:], arena)
	return out, .None if ok else .Memory
}

// The side effect free half of a write. It refuses what the receipt or the
// visible row already decides and otherwise answers with the widest payload.
@(private = "file")
routine_probe :: proc(server: ^Routine_Server, args: gql.Value, arena: mem.Allocator) -> (gql.Value, Routine_Refusal) {
	command, ok := routine_request(server, args, arena)
	if !ok { return {}, .Invalid }
	// The arguments live in the engine arena. Keep owned copies for the dispatch.
	// A failed copy refuses here, so no truncated edit is ever committed.
	owned := server.allocator
	texts := [?]^string{
		&command.name, &command.task, &command.workflow, &command.criteria, &command.note,
		&command.target, &command.instruction, &command.timezone, &command.bot_id,
	}
	for text, i in texts {
		copied, cerr := strings.clone(text^, owned)
		if cerr != nil {
			for done in texts[:i] { delete(done^, owned) }
			return {}, .Memory
		}
		text^ = copied
	}
	server.command = command
	prior: routinestore.Snapshot
	defer routinestore.destroy(&prior)
	if command.action != .Create {
		actor := routine_identity_owner(&server.identity)
		admin := server.identity.scope == .Admin
		// A retry of a committed write answers from its receipt.
		replayed, found, rerr := routinestore.replay(server.launch.root, actor, server.launch.request, command, owned, admin)
		if rerr != .None { return {}, routine_refusal_of(rerr) }
		if found {
			prior = replayed
		} else {
			current, gerr := routinestore.get(server.launch.root, actor, command.target, owned, admin)
			if gerr != .None { return {}, routine_refusal_of(gerr) }
			prior = current
		}
		// The committed answer keeps this cap, so refuse it before any write.
		keeps_cap := found || command.action != .Set_Overlap
		if keeps_cap && prior.record.cap > u32(max(i32)) { return {}, .Range }
	}
	record, refusal := routine_value(routine_probe_view(command, prior.record), gql.v_null(), arena)
	if refusal != .None { return {}, refusal }
	payload, prefusal := routine_mutation_payload(record, arena)
	server.probed = prefusal == .None
	return payload, prefusal
}

@(private = "file")
routine_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Routine_Server)host
	if server == nil || principal == nil || principal != routine_principal(server) { return {}, .Failed }
	value: gql.Value
	refusal: Routine_Refusal
	if server.launch.read {
		if kind != .Query || !rs.rs_dispatch(&server.session) { return {}, .Failed }
		server.dispatches += 1
		value, refusal = routine_read(server, field, args, arena)
		if !rs.rs_settle(&server.session, refusal == .None) { return {}, .Failed }
	} else {
		if kind != .Mutation || field != routine_root_name(server.launch.mutate) { return {}, .Failed }
		if server.phase == .Answer {
			if server.result == nil { return {}, .Failed }
			record, rrefusal := routine_value(routine_view(server.result.record, arena), gql.v_null(), arena)
			if rrefusal != .None {
				refusal = rrefusal
			} else {
				value, refusal = routine_mutation_payload(record, arena)
			}
		} else {
			value, refusal = routine_probe(server, args, arena)
		}
	}
	if refusal != .None {
		server.refusal = refusal
		return {}, .Failed
	}
	return value, .None
}

@(private = "file")
routine_command_destroy :: proc(c: ^routine.Command, allocator: mem.Allocator) {
	delete(c.name, allocator)
	delete(c.task, allocator)
	delete(c.workflow, allocator)
	delete(c.criteria, allocator)
	delete(c.note, allocator)
	delete(c.target, allocator)
	delete(c.instruction, allocator)
	delete(c.timezone, allocator)
	delete(c.bot_id, allocator)
	c^ = {}
}

// Production transport callback.
routine_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Routine_Server)ctx
	if server == nil { return gql.error_response(.Internal, allocator = allocator), .None }
	if principal == nil || principal != routine_principal(server) || !server.identity.authenticated {
		return routine_refused_response(.Unauthenticated, allocator)
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema, routine_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.phase, server.probed, server.refusal, server.allocator = .Probe, false, .None, allocator
	defer routine_command_destroy(&server.command, allocator)
	first, ferr := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	// Every refusal is answered here with nothing dispatched.
	if server.refusal != .None {
		gql.destroy_response(&first, allocator)
		return routine_refused_response(server.refusal, allocator)
	}
	if server.launch.read || ferr != .None || first.outcome != .Data || !server.probed { return first, ferr }
	gql.destroy_response(&first, allocator)

	if !rs.rs_dispatch(&server.session) { return gql.error_response(.Resolver, allocator = allocator), .None }
	server.dispatches += 1
	result, written, werr := routine_write(
		server.launch.root, routine_identity_owner(&server.identity), server.launch.request, server.command,
		context.allocator, server.identity.scope == .Admin,
	)
	_ = rs.rs_settle(&server.session, written == .Committed)
	switch written {
	case .Refused: return routine_refused_response(routine_refusal_of(werr), allocator)
	case .Unreleased: return routine_refused_response(.Unreleased_Commit, allocator)
	case .Committed:
	}
	defer routinestore.destroy(&result)
	server.phase, server.result = .Answer, &result
	response, xerr := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	server.result = nil
	if server.refusal != .None {
		gql.destroy_response(&response, allocator)
		return routine_refused_response(server.refusal, allocator)
	}
	return response, xerr
}

@(private = "file")
routine_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	server := cast(^Routine_Server)ctx
	if server == nil { return nil, false }
	server.shot.session = &server.session
	server.shot.principal = routine_principal(server)
	principal, ok := oneshot_identify(&server.shot, headers, arena)
	server.identity.authenticated = ok
	return principal, ok
}

@(private = "file")
routine_mount_proc :: proc(ctx: rawptr) -> bool {
	return routine_server_mount_ok(cast(^Routine_Server)ctx)
}

routine_serve_main :: proc(tail: []string) -> int {
	launch, help, ok := routine_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, ROUTINE_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, ROUTINE_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := routine_serve_run(launch, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
routine_serve_run :: proc(launch: Routine_Launch, start: time.Tick) -> int {
	server: Routine_Server
	routine_server_init(&server, launch)
	defer mem.zero_explicit(&server, size_of(server))
	server.shot.session = &server.session
	server.shot.principal = routine_principal(&server)
	defer oneshot_close(&server.shot, &server.session)
	return oneshot_run(
		&server.shot, &server.session, routine_mount_proc, rawptr(&server),
		routine_server_execute_proc, rawptr(&server), routine_identify, rawptr(&server),
		routine_limits(), start, routine_secret_read, rawptr(&server),
	)
}
