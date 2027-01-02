// The historical manager GraphQL roots as reusable registration
// (docs/migration/noko-graphql-manager-operations.md). Depends only on pinned
// odin-graphql and the pure manager policy. The caller supplies authority: the
// principal, the grant, the revision fence and the one owner that touches
// storage. No CLI, transport, filesystem, provider or database imports.
package managergraphql

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"
import mp "../managerpolicy"

Action :: enum u8 {Read, Send, Replay, Retry}
Grant :: bit_set[Action]

SESSION_ROOT :: "managerSession"
SEND_ROOT :: "sendManagerMessage"
REPLAY_ROOT :: "replayCommunication"
RETRY_ROOT :: "retryCommunicationDelivery"

// The historical status of a confirmed acceptance into the local inbox.
QUEUED :: "queued"

root_name :: proc(action: Action) -> string {
	switch action {
	case .Read: return SESSION_ROOT
	case .Send: return SEND_ROOT
	case .Replay: return REPLAY_ROOT
	case .Retry: return RETRY_ROOT
	}
	return ""
}

action_of :: proc(field: string) -> (Action, bool) {
	for action in Action {
		if root_name(action) == field { return action, true }
	}
	return .Read, false
}

// One typed call. Strings live until the request ends. policy is complete and
// shape-checked for writes; a read carries only manager.
Request :: struct {
	action:  Action,
	manager: string,
	policy:  mp.Request,
}

// One publication of a read. An empty manager, message or node was absent.
Row :: struct {
	id:                     string,
	order:                  i64,
	status:                 mp.Status,
	manager, message, node: string,
	actions, attachments:   bool, // an explicit empty array
}

Session :: struct {
	found:     bool,
	execution: u64,
	workflow:  string,
	revision:  u64,
	terminal:  bool,
	rows:      []Row,
}

// Filled by the owner. Every string and slice is allocated in the arena given
// to the owner.
Reply :: struct {
	code:    mp.Code,
	id:      string, // the published communication of a write
	session: Session,
}

Owner_Proc :: #type proc(ctx: rawptr, request: ^Request, reply: ^Reply, arena: mem.Allocator)

// Trusted host context for one write: the authorized run and the revision the
// write is fenced to. It must not open storage.
Fence_Proc :: #type proc(ctx: rawptr, execution: string) -> (run_id, revision: u64, code: mp.Code)

// Keep a registry at one address while any mount that uses it is in use.
Registry :: struct {
	grant:     Grant,
	principal: rawptr,
	owner:     Owner_Proc,
	fence:     Fence_Proc,
	ctx:       rawptr,
	// Registration storage.
	session_view:   [2]gql.Field_Def,
	send_payload:   [9]gql.Field_Def,
	intent_summary: [3]gql.Field_Def,
	replay_payload: [4]gql.Field_Def,
	retry_payload:  [3]gql.Field_Def,
	send_input:     [8]gql.Input_Field,
	requeue_input:  [6]gql.Input_Field,
	read_args:      [1]gql.Input_Field,
	input_args:     [3][1]gql.Input_Field,
	types:          [9]gql.Type_Def,
	type_count:     int,
	queries:        [1]gql.Root,
	query_count:    int,
	mutations:      [3]gql.Root,
	mutation_count: int,
	// Request-local context.
	arena:       mem.Allocator,
	request:     Request,
	reply:       Reply,
	refusal:     mp.Code,
	denied:      bool,
	projecting:  bool,
	probes:      int,
	owner_calls: int,
	projections: int,
}

@(private)
add_type :: proc(r: ^Registry, def: gql.Type_Def) {
	r.types[r.type_count] = def
	r.type_count += 1
}

@(private)
add_mutation :: proc(r: ^Registry, action: Action, input, payload: string, resolve: gql.Resolve_Proc) {
	k := r.mutation_count
	r.input_args[k][0] = {name = "input", type = gql.ty_nn(input)}
	r.mutations[k] = {name = root_name(action), args = r.input_args[k][:], result = gql.ty_nn(payload), resolve = resolve}
	r.mutation_count += 1
}

// Register the granted roots in place. resolve is the caller's procedure that
// finds this registry from its mount host and calls resolve_root.
register :: proc(r: ^Registry, grant: Grant, principal: rawptr, owner: Owner_Proc, fence: Fence_Proc, ctx: rawptr, resolve: gql.Resolve_Proc) -> bool {
	if r == nil || grant == {} || principal == nil || owner == nil || fence == nil || resolve == nil { return false }
	r^ = {}
	r.grant, r.principal, r.owner, r.fence, r.ctx = grant, principal, owner, fence, ctx
	text := gql.ty_nn("String")
	optional := gql.ty("String")
	if .Read in grant {
		json := gql.ty_nn("JSON")
		r.session_view = {{name = "session", type = json}, {name = "messages", type = json}}
		add_type(r, {name = "ManagerSessionView", kind = .Object, fields = r.session_view[:]})
		r.read_args = {{name = "managerSessionId", type = optional}}
		r.queries[0] = {name = SESSION_ROOT, args = r.read_args[:], result = gql.ty("ManagerSessionView"), resolve = resolve}
		r.query_count = 1
	}
	if .Send in grant {
		strings_type := gql.ty_nn_list_nn_items("String")
		r.send_payload = {
			{name = "accepted", type = gql.ty_nn("Boolean")}, {name = "managerMessageId", type = text},
			{name = "parsedIntent", type = gql.ty_nn_list_nn_items("ManagerIntentSummary")},
			{name = "createdCommunicationIds", type = strings_type}, {name = "queuedNodeIds", type = strings_type},
			{name = "rejectionReason", type = optional}, {name = "workflowId", type = text},
			{name = "workflowExecutionId", type = text}, {name = "managerSessionId", type = text},
		}
		r.intent_summary = {{name = "kind", type = text}, {name = "targetId", type = optional}, {name = "reason", type = optional}}
		r.send_input = {
			{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text},
			{name = "message", type = optional}, {name = "actions", type = gql.ty("JSON")},
			{name = "attachments", type = gql.ty("JSON")}, {name = "idempotencyKey", type = optional},
			{name = "managerSessionId", type = optional}, {name = "managerNodeExecId", type = optional},
		}
		add_type(r, {name = "SendManagerMessagePayload", kind = .Object, fields = r.send_payload[:]})
		add_type(r, {name = "ManagerIntentSummary", kind = .Object, fields = r.intent_summary[:]})
		add_type(r, {name = "SendManagerMessageInput", kind = .Input_Object, inputs = r.send_input[:]})
		add_mutation(r, .Send, "SendManagerMessageInput", "SendManagerMessagePayload", resolve)
	}
	if grant & {.Replay, .Retry} != {} {
		r.requeue_input = {
			{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text},
			{name = "communicationId", type = text}, {name = "reason", type = optional},
			{name = "idempotencyKey", type = optional}, {name = "managerSessionId", type = optional},
		}
	}
	if .Replay in grant {
		r.replay_payload = {
			{name = "sourceCommunicationId", type = text}, {name = "workflowExecutionId", type = text},
			{name = "replayedCommunicationId", type = text}, {name = "status", type = text},
		}
		add_type(r, {name = "ReplayCommunicationPayload", kind = .Object, fields = r.replay_payload[:]})
		add_type(r, {name = "ReplayCommunicationInput", kind = .Input_Object, inputs = r.requeue_input[:]})
		add_mutation(r, .Replay, "ReplayCommunicationInput", "ReplayCommunicationPayload", resolve)
	}
	if .Retry in grant {
		r.retry_payload = {
			{name = "communicationId", type = text}, {name = "activeDeliveryAttemptId", type = text},
			{name = "status", type = text},
		}
		add_type(r, {name = "RetryCommunicationDeliveryPayload", kind = .Object, fields = r.retry_payload[:]})
		add_type(r, {name = "RetryCommunicationDeliveryInput", kind = .Input_Object, inputs = r.requeue_input[:]})
		add_mutation(r, .Retry, "RetryCommunicationDeliveryInput", "RetryCommunicationDeliveryPayload", resolve)
	}
	return true
}

// The granted definitions for a caller composing its own schema.
definitions :: proc(r: ^Registry) -> (types: []gql.Type_Def, queries, mutations: []gql.Root) {
	return r.types[:r.type_count], r.queries[:r.query_count], r.mutations[:r.mutation_count]
}

// Only the registered principal, a granted root and its operation kind.
authorize :: proc(r: ^Registry, principal: rawptr, kind: gql.Op_Kind, field: string) -> gql.Decision {
	if r == nil { return .Deny }
	action, known := action_of(field)
	want: gql.Op_Kind = .Query if action == .Read else .Mutation
	if !known || principal == nil || principal != r.principal || action not_in r.grant || kind != want {
		r.denied = true
		return .Deny
	}
	return .Allow
}
