#+build darwin
package webhost

// Transport of the local GraphQL mount. webhost admits the head, retains one
// bounded body and passes it to the composed callback. It holds no schema,
// reads no store and imports no execution package.

import "core:mem"
import "core:sys/posix"
import "core:time"
import lw "../localweb"
import wr "../webreads"

// The locators `noko serve` initialized. An empty root is an absent service.
Graphql_Service :: enum u8 {
	Instances,
	Definitions,
	Runs, // the confirmed session store of the public profile
	Config,
	Console,
	Routines,
	Providers,
	Tasks,
	Catalog,
	Manager,
}

Graphql_Services :: struct {
	roots: [Graphql_Service]string,
}

// The operands of one separate launch grant. Strings borrow argv. webhost only
// forwards them and the composed context checks their grammar.
LAUNCH_OPERANDS_MAX :: 8
CONFIG_GRANTS_MAX :: 2 // the read and one mutation
PROVIDER_GRANTS_MAX :: 3 // list, show and one mutation

Launch_Grant :: struct {
	name:     string,
	operands: [LAUNCH_OPERANDS_MAX]string,
	count:    int,
}

CATALOG_BUNDLES_MAX :: 16

// The public workflow registry opt-ins. The zero value mounts nothing. Strings
// borrow argv. A zero source bound means the default.
Catalog_Launch :: struct {
	registry, source, author, delete, activate, deactivate, consolidate: bool,
	project, project_config, local_root: string,
	consolidate_min, consolidate_max:    int,
	bundles:                             [CATALOG_BUNDLES_MAX]string, // HANDLE=FILE
	bundle_count:                        int,
}

// Launch grants. public selects the composite JSON profile and grants nothing.
// config and provider each add exactly the named fields. console adds the three
// read-only console roots.
Graphql_Grants :: struct {
	public:         bool,
	scope:          lw.Graphql_Scope,
	write:          bool,
	config:         [CONFIG_GRANTS_MAX]Launch_Grant,
	config_count:   int,
	provider:       [PROVIDER_GRANTS_MAX]Launch_Grant,
	provider_count: int,
	catalog:        Catalog_Launch,
	console:        bool,
}

// Borrowed for the whole serve call.
Graphql_Config :: struct {
	profile:  string,
	store:    Store,
	services: Graphql_Services,
	grants:   Graphql_Grants,
	// The configuration directory paired with services.roots[.Catalog].
	catalog_config: string,
	// The read-only console locators, used only with grants.console.
	console: Console_Config,
}

// Observed on the serving thread, without consuming socket input.
Graphql_Liveness :: enum { Stale, Live, Stop, Peer, Deadline }

// Borrowed for one call. attempt is Dispatched and grants store entries only
// through the decisions of odin/localweb.
Graphql_Request :: struct {
	body:     []u8,
	port:     u16, // the verified bound port
	store:    Store, // the launch grant, root empty without one
	profile:  string,
	attempt:  ^lw.Graphql_Attempt,
	ctx:      rawptr, // the mounted context, nil for the single-root profile
	services: ^Graphql_Services,
	grants:   Graphql_Grants,
	live:     proc(live_ctx: rawptr) -> bool, // this publication is current
	live_ctx: rawptr,
	process_read: bool, // the dedicated quota process mount
	check: proc(ctx: rawptr) -> Graphql_Liveness,
	check_ctx: rawptr,
	remaining_ms: u64, // remaining request budget sampled before dispatch
	catalog_config: string, // as in Graphql_Config
	console:        Console_Config, // as in Graphql_Config
}

// The returned body is JSON owned by allocator. ok is false only when no reply
// could be built.
Graphql_Proc :: #type proc(request: ^Graphql_Request, allocator: mem.Allocator) -> (body: []u8, ok: bool)

// The zero value mounts nothing, so POST /graphql stays not found. open builds
// ctx at a stable address before publication and serve closes it exactly once
// before the publication is removed.
Graphql :: struct {
	handle: Graphql_Proc,
	limit:  proc() -> int, // the engine request body limit
	open:   proc(config: ^Graphql_Config, allocator: mem.Allocator) -> (ctx: rawptr, ok: bool),
	close:  proc(ctx: rawptr, allocator: mem.Allocator),
	ctx:    rawptr, // nil until open succeeds
	config: Graphql_Config,
	process_read: bool, // quota-only, with shutdown armed before grant intake
	close_checked: proc(ctx: rawptr, allocator: mem.Allocator) -> bool,
}

// Release the context once. A second call does nothing.
graphql_close :: proc(adapter: ^Graphql, allocator: mem.Allocator) -> bool {
	ctx := adapter.ctx
	adapter.ctx = nil
	if ctx == nil {return true}
	if adapter.close_checked != nil {return adapter.close_checked(ctx, allocator)}
	if adapter.close != nil {adapter.close(ctx, allocator)}
	return true
}

@(private)
Graphql_Connection :: struct {
	host: ^Host,
	connection: ^Connection,
	state: Graphql_Liveness,
}

@(private)
graphql_connection_check :: proc(ctx: rawptr) -> Graphql_Liveness {
	guard := (^Graphql_Connection)(ctx)
	if guard.state == .Live {guard.state = graphql_connection_state(guard)}
	return guard.state
}

@(private)
graphql_connection_state :: proc(guard: ^Graphql_Connection) -> Graphql_Liveness {
	if serve_stopping() {return .Stop}
	fd := posix.pollfd{fd = posix.FD(guard.connection.socket)}
	// An empty event mask reports transport failures without reading bytes.
	// Framing completion and a peer that only closes its write half are legal.
	n := posix.poll(&fd, 1, 0)
	if n < 0 && posix.errno() != .EINTR {return .Peer}
	if fd.revents & {.HUP, .ERR, .NVAL} != {} {return .Peer}
	socket_error: i32
	size: posix.socklen_t = size_of(socket_error)
	if posix.getsockopt(fd.fd, posix.SOL_SOCKET, .ERROR, &socket_error, &size) != .OK ||
	   size != size_of(socket_error) || socket_error != 0 {return .Peer}
	if connection_expired(guard.connection) {return .Deadline}
	return .Live if graphql_live(guard.host) else .Stale
}

@(private)
graphql_live :: proc(live_ctx: rawptr) -> bool {
	host := cast(^Host)live_ctx
	return publication_live(host.state, host.record)
}

// Refine the reserved POST. True when the connection is finished. Every check
// runs before Continue and before any body allocation.
@(private)
select_graphql :: proc(host: ^Host, c: ^Connection, head: ^Head, scratch: []u8) -> bool {
	claimed, canonical := lw.graphql_target(head.target, scratch)
	if !claimed {return false}
	if !canonical {
		respond(c, gate_reply(400, `{"error":"invalid_path"}`))
		return true
	}
	reject := lw.graphql_admit(head.headers[:head.count], host.profile, string(host.bearer[:]))
	if !lw.graphql_head(&c.graphql_attempt, reject == .None, c.announced, lw.graphql_cap(host.graphql.limit())) {
		refuse(c, reject if reject != .None else .Body_Too_Large)
		return true
	}
	c.graphql = true
	c.cap = c.graphql_attempt.cap
	return !reserve_body(c, c.cap if c.chunked else c.remaining, host.allocator)
}

// Dispatch one completely framed body and stage the engine's reply.
@(private)
graphql_answer :: proc(host: ^Host, c: ^Connection) -> bool {
	complete := c.chunk.state == .Done if c.chunked else c.remaining == 0
	if !lw.graphql_dispatch(&c.graphql_attempt, complete, publication_live(host.state, host.record)) {
		respond(c, gate_reply(503, UNAVAILABLE))
		return true
	}
	request := Graphql_Request {
		body    = c.body[:],
		port    = host.port,
		store   = host.store,
		profile = host.profile,
		attempt  = &c.graphql_attempt,
		ctx      = host.graphql.ctx,
		services = &host.graphql.config.services,
		grants   = host.graphql.config.grants,
		live     = graphql_live,
		live_ctx = host,
		catalog_config = host.graphql.config.catalog_config,
		console        = host.graphql.config.console,
	}
	guard := Graphql_Connection{host = host, connection = c, state = .Live}
	if host.graphql.process_read {
		elapsed := time.tick_diff(c.started, deadline_now())
		// Round down the remaining budget. No native entry for an expired frame.
		limit := time.Duration(lw.READ_LIMIT_MS) * time.Millisecond
		if elapsed < 0 || elapsed > limit - time.Millisecond {return read_timeout(c)}
		left := (limit - elapsed) / time.Millisecond
		request.process_read = true
		request.check, request.check_ctx = graphql_connection_check, &guard
		request.remaining_ms = u64(left)
	}
	body, ok := host.graphql.handle(&request, host.allocator)
	defer {
		mem.zero_explicit(raw_data(body), len(body))
		delete(body, host.allocator)
	}
	if request.process_read {
		switch graphql_connection_check(&guard) {
		case .Live:
		case .Peer: return true
		case .Deadline: return read_timeout(c)
		case .Stop, .Stale: ok = false
		}
	}
	if !ok {
		respond(c, gate_reply(503, UNAVAILABLE))
		return true
	}
	return stage_reply(c, gate_reply(200, string(body)), len(body) + RESPONSE_HEAD_MAX, UNAVAILABLE, host.allocator)
}

// The launch checks of the console reads, shared with the composed context so
// that it reads sources and pins runs exactly as the console routes do.

// One private source file, unchanged across the read. The caller owns the bytes.
console_source_bytes :: proc(path: string, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	return read_source(path, allocator)
}

// Validate every source and run assignment against the instance store.
console_grant_load :: proc(config: Console_Config, store: Store, profile: string, grant: ^wr.Grant, allocator: mem.Allocator) -> bool {
	return console_load(config, store, profile, grant, allocator)
}

// A private run root opened without following links. The caller closes it.
console_run_root_open :: proc(path: string) -> (fd: i32, ok: bool) {
	name: [256]u8
	parent := walk_parent(path, &name) or_return
	defer close_fd(parent)
	root := i32(posix.openat(posix.FD(parent), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if root < 0 {return -1, false}
	if !console_run_root_private(root) {
		close_fd(root)
		return -1, false
	}
	return root, true
}

// Whether an opened run root is still private to the serving user.
console_run_root_private :: proc(fd: i32) -> bool {
	_, ok := private_directory(fd)
	return ok
}
