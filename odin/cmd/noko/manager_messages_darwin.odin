#+build darwin
package main

// The historical manager schema of `noko workflow serve --manager ... --legacy`
// (docs/migration/noko-graphql-manager-operations.md). The roots and their
// execution live in odin/managergraphql. This host supplies the one-shot
// session, the launch fence and the one owner call through manager_perform.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import mg "../../managergraphql"
import mj "../../managerjournal"
import mp "../../managerpolicy"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// The literal launch operand of the owner-wide manager read grant.
MANAGER_LOOKUP :: "lookup"

// A complete history needs more room than one typed page.
MANAGER_LEGACY_RESPONSE_BYTES :: 1 << 20
MANAGER_LEGACY_RESULT_NODES :: 4096
MANAGER_LEGACY_PROJECTED_NODES :: 8192

// Keep this storage at a stable address until the mounted server is unused.
Manager_Legacy :: struct {
	session:           rs.Runtime_Session,
	registry:          mg.Registry,
	principal:         u8, // its address is the one principal of this host
	root:              string, // borrowed from argv
	run_id:            u64, // zero only for the owner-wide read grant
	revision:          u64, // launch revision, zero for reads
	faults:            mj.Faults,
	perform:           Manager_Perform_Proc,
	perform_ctx:       rawptr,
	project_allocator: mem.Allocator, // tests only, unset in production
	start:             time.Tick,
	placeholder:       [1]gql.Root,
	schema:            gql.Schema,
	request_allocator: mem.Allocator,
}

manager_legacy_principal :: proc(server: ^Manager_Legacy) -> rawptr {
	return rawptr(&server.principal)
}

manager_legacy_limits :: proc() -> gql.Limits {
	limits := manager_limits()
	limits.response_bytes = MANAGER_LEGACY_RESPONSE_BYTES
	limits.result_nodes = MANAGER_LEGACY_RESULT_NODES
	limits.projected_nodes = MANAGER_LEGACY_PROJECTED_NODES
	return limits
}

manager_legacy_action :: proc(allow: Manager_Allow) -> mg.Action {
	switch allow {
	case .Read: return .Read
	case .Send: return .Send
	case .Replay: return .Replay
	case .Retry: return .Retry
	}
	return .Read
}

// Prepare the server in place. False for an unusable launch tuple. A zero run
// is the owner-wide lookup grant and only ever reads.
manager_legacy_init :: proc(server: ^Manager_Legacy, allow: Manager_Allow, root: string, run_id, revision: u64, perform: Manager_Perform_Proc, perform_ctx: rawptr) -> bool {
	if server == nil || len(root) == 0 || perform == nil || (allow == .Read) != (revision == 0) || (run_id == 0 && allow != .Read) { return false }
	server^ = {}
	server.root, server.run_id, server.revision = root, run_id, revision
	server.perform, server.perform_ctx = perform, perform_ctx
	server.start = time.tick_now()
	rs.rs_init(&server.session)
	if !mg.register(&server.registry, {manager_legacy_action(allow)}, manager_legacy_principal(server), manager_legacy_owner, manager_legacy_fence, rawptr(server), manager_legacy_resolve) {
		return false
	}
	types, queries, mutations := mg.definitions(&server.registry)
	if len(queries) == 0 {
		server.placeholder[0] = {name = MANAGER_QUERY_PLACEHOLDER, result = gql.ty("String"), resolve = manager_legacy_resolve}
		queries = server.placeholder[:]
	}
	server.schema = {types = types, queries = queries, mutations = mutations}
	return true
}

manager_legacy_mount_ok :: proc(server: ^Manager_Legacy) -> bool {
	_, err := gql.mount(server.schema, manager_legacy_authorize, rawptr(server), manager_legacy_limits())
	return err == .None
}

// The registry decides principal, grant and kind. This session admits once.
@(private = "file")
manager_legacy_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Manager_Legacy)host
	if server == nil { return .Deny }
	allowed := mg.authorize(&server.registry, principal, kind, field) == .Allow
	if server.registry.projecting { return .Allow if allowed && server.session.base.admitted else .Deny }
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
manager_legacy_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Manager_Legacy)host
	if server == nil { return {}, .Failed }
	return mg.resolve_root(&server.registry, principal, kind, field, args, arena)
}

// Writes name only the launch run and carry the launch revision.
@(private = "file")
manager_legacy_fence :: proc(ctx: rawptr, execution: string) -> (run_id, revision: u64, code: mp.Code) {
	server := cast(^Manager_Legacy)ctx
	buf: [24]u8
	if server.run_id == 0 || execution != fmt.bprintf(buf[:], "%d", server.run_id) { return 0, 0, .Session_Not_Found }
	return server.run_id, server.revision, .None
}

@(private = "file")
manager_legacy_copy :: proc(s: string, arena: mem.Allocator, code: ^mp.Code) -> string {
	copied, err := strings.clone(s, arena)
	if err != nil { code^ = .Unavailable }
	return copied
}

// One complete read. A numeric launch reads only its run. The owner-wide grant
// takes the claimed run as a hint that the borrowed read must confirm.
@(private = "file")
manager_legacy_read :: proc(server: ^Manager_Legacy, request: ^mg.Request, reply: ^mg.Reply, arena: mem.Allocator) {
	run := server.run_id
	if run == 0 {
		located, found, ok := mj.locate(server.root, request.manager)
		if !ok {
			reply.code = .Unavailable
			return
		}
		// A miss creates nothing and reads nothing.
		if !found { return }
		run = located
	}
	history, err := new(mj.History, server.request_allocator)
	if err != nil {
		reply.code = .Unavailable
		return
	}
	defer free(history, server.request_allocator)
	defer mj.history_destroy(history, server.request_allocator)
	call := Manager_Call{
		allow = .Read, channel = .GraphQL, run_id = run, manager = request.manager, history = history,
		allocator = server.request_allocator, faults = server.faults,
	}
	server.perform(server.perform_ctx, server.root, &call)
	defer mj.destroy(&call.reply, server.request_allocator)
	reply.code = call.reply.code
	if reply.code != .None { return }
	if !call.reply.found {
		// A hinted claim that its run does not confirm is changed evidence.
		if server.run_id == 0 { reply.code = .Unavailable }
		return
	}
	rows, rows_err := make([]mg.Row, history.count, arena)
	if rows_err != nil {
		reply.code = .Unavailable
		return
	}
	for i in 0 ..< history.count {
		entry := &history.rows[i]
		rows[i] = {
			id = manager_legacy_copy(entry.id, arena, &reply.code),
			order = entry.order,
			status = entry.status,
			manager = manager_legacy_copy(entry.manager, arena, &reply.code),
			message = manager_legacy_copy(entry.body, arena, &reply.code),
			node = manager_legacy_copy(entry.node, arena, &reply.code),
			actions = entry.actions,
			attachments = entry.attachments,
		}
	}
	reply.session = {
		found = true,
		execution = run,
		workflow = manager_legacy_copy(string(call.workflow[:]), arena, &reply.code),
		revision = call.revision,
		terminal = call.terminal,
		rows = rows,
	}
}

@(private = "file")
manager_legacy_write :: proc(server: ^Manager_Legacy, request: ^mg.Request, reply: ^mg.Reply, arena: mem.Allocator) {
	call := Manager_Call{
		allow = .Send if request.action == .Send else .Replay if request.action == .Replay else .Retry,
		channel = .GraphQL, req = request.policy, run_id = request.policy.run_id,
		allocator = server.request_allocator, faults = server.faults,
	}
	server.perform(server.perform_ctx, server.root, &call)
	defer mj.destroy(&call.reply, server.request_allocator)
	reply.code = call.reply.code
	id, err := strings.clone(call.reply.message.id, arena)
	if err != nil {
		reply.code = .Unavailable
		return
	}
	reply.id = id
}

// Enter the owner exactly once, under the one dispatch of this session.
@(private = "file")
manager_legacy_owner :: proc(ctx: rawptr, request: ^mg.Request, reply: ^mg.Reply, arena: mem.Allocator) {
	server := cast(^Manager_Legacy)ctx
	expired := catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
	if expired || !rs.rs_dispatch(&server.session) {
		reply.code = .Unavailable
		return
	}
	if request.action == .Read {
		manager_legacy_read(server, request, reply, arena)
	} else {
		manager_legacy_write(server, request, reply, arena)
	}
	_ = rs.rs_settle(&server.session, reply.code == .None)
}

// Production transport callback. ctx must be the Manager_Legacy.
manager_legacy_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Manager_Legacy)ctx
	if server == nil || principal == nil || principal != manager_legacy_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, mount_err := gql.mount(server.schema, manager_legacy_authorize, rawptr(server), lim)
	if mount_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.request_allocator = allocator
	project := server.project_allocator if server.project_allocator.procedure != nil else allocator
	out, err := mg.execute(&mounted, &server.registry, principal, body, lim, allocator, project)
	if err == .None && out.outcome == .Data && server.registry.probes != 1 {
		// The only root was skipped. No call was made and nothing is returned.
		gql.destroy_response(&out, allocator)
		return mg.refusal_response(.Invalid_Input, allocator)
	}
	return out, err
}
