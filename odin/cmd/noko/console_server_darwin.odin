#+build darwin
package main

// The GraphQL side of `noko workflow serve --generation ... --console PROFILE`:
// consoleInstances, consoleInstance and opsOverview. The designs are
// docs/migration/noko-console-observation.md for the version one grant and
// docs/migration/noko-graphql-console-inventory.md for the version two grant.
// The queries and their projection live in odin/consolegraphql.
//
// Each call passes the generation gates of generation_serve_darwin.odin. The
// one read grant takes the controller sample under the mutex. The store read,
// the inventory pipe and the projection run outside it, and the result is
// released only if the same generation, ticket and publication still hold.

import "core:mem"
import "core:sync"
import ch "../../consolehost"
import cgql "../../consolegraphql"
import cv "../../consoleview"
import runhost "../../runhost"
import rs "../../runtimesession"
import sa "../../servingadmission"
import gql "../../../vendor/odin-graphql/graphql"

CONSOLE_INSTANCES_FIELD :: cgql.INSTANCES_FIELD
CONSOLE_INSTANCE_FIELD :: cgql.INSTANCE_FIELD
CONSOLE_OVERVIEW_FIELD :: cgql.OVERVIEW_FIELD

// Below GEN_CALL_NS so a silent parent ends as a resolver failure.
CONSOLE_INVENTORY_NS :: u64(4) * 1_000_000_000

Console_Receipt :: struct {
	revision: u64,
	chain:    [64]u8,
	cause:    string, // static, empty for a nonterminal head
}

// The confirmed read, injected so tests can count and fail it.
Console_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64) -> (Console_Receipt, bool)

// One sample of a terminal run, from a single confirmed read, for one instance
// row. Injected like the read above.
Console_Terminal_Proc :: #type proc(ctx: rawptr, root: string, id: u64, revision, instance: [32]u8) -> runhost.Pinned_Terminal

// Fixed owned storage. Keep it at one address until the worker is joined.
Console_Host :: struct {
	g:           ^Gen_Serve,
	profile:     string, // borrowed from argv
	frame:       [ch.MAX_FRAME]u8,
	version:     cgql.Version,
	launch:      ch.Launch,
	v2:          ch.Launch_V2,
	definitions: [1]cv.Definition,
	metadata:    [1]cv.Metadata,
	bindings:    [1]cv.Binding,
	publication: cv.Publication,
	controller:  cv.Controller,
	channel:     ch.Channel,
	read:        Console_Read_Proc,
	terminal:    Console_Terminal_Proc, // inventory rows of ended runs
	read_ctx:    rawptr,
	inventory:   ^Console_Inventory, // version two only
	schema:      cgql.Schema,
	api:         cgql.Host,
	current:     Console_Grant,
	granted:     bool,
	requests:    int, // inventory requests announced, read by tests
}

console_read_confirmed :: proc(ctx: rawptr, root: string, id: u64) -> (out: Console_Receipt, ok: bool) {
	receipt, reason := runhost.session_read(root, id)
	if reason != .None { return {}, false }
	return console_receipt(receipt), true
}

console_terminal_confirmed :: proc(ctx: rawptr, root: string, id: u64, revision, instance: [32]u8) -> runhost.Pinned_Terminal {
	return runhost.pinned_terminal(root, id, revision, instance)
}

// The same confirmed projection as `noko session status`. The cause is a static
// name and stays empty for a nonterminal head.
console_receipt :: proc(receipt: runhost.Receipt_Data) -> (out: Console_Receipt) {
	digits := "0123456789abcdef"
	for b, i in receipt.chain {
		out.chain[i * 2] = digits[b >> 4]
		out.chain[i * 2 + 1] = digits[b & 15]
	}
	out.revision = receipt.revision
	out.cause = runhost.session_status(receipt).cause
	return out
}

console_grant :: proc(console: ^Console_Host) -> cv.Grant {
	return console.v2.grant if console.version == .V2 else console.launch.grant
}

// Build the descriptors and check that they mount.
@(private = "file")
console_mount :: proc(host: ^Console_Host) -> bool {
	host.api = {
		version = host.version,
		ctx = rawptr(host),
		principal = console_principal,
		granted = console_granted,
		check = console_check,
		dispatch = console_dispatch,
		read = console_read_view,
		done = console_done,
	}
	cgql.schema_init(&host.schema, host.version, console_resolve)
	_, err := gql.mount(cgql.schema(&host.schema), console_authorize, rawptr(host), runtime_limits())
	return err == .None
}

// Bind the decoded launch metadata once to this controller. host.launch must
// already hold the decoded frame.
console_publish :: proc(host: ^Console_Host) -> bool {
	l := &host.launch
	g := host.g
	if !cv.grant_admits(l.grant, host.profile, g.generation, g.run_id) { return false }
	if !cv.attach(&host.controller, g.generation) { return false }
	host.definitions = {l.definition}
	host.metadata = {l.metadata}
	host.bindings = {{key = l.definition.id, bound_to = l.definition.id, owner = uintptr(rawptr(&host.controller))}}
	candidate := cv.Candidate{
		profile = l.grant.profile,
		revision = l.revision,
		definitions = host.definitions[:],
		metadata = host.metadata[:],
		controllers = host.bindings[:],
	}
	if cv.publish(&host.publication, candidate, host.profile) != .Ok { return false }
	return console_mount(host)
}

// The version two grant publishes nothing until its first successful load.
console_attach_inventory :: proc(host: ^Console_Host) -> bool {
	g := host.g
	if host.version != .V2 || host.inventory == nil { return false }
	if !cv.grant_admits(host.v2.grant, host.profile, g.generation, g.run_id) { return false }
	if !cv.attach(&host.controller, g.generation) { return false }
	return console_mount(host)
}

// ---------------------------------------------------------------- resolution

Console_Grant :: struct {
	ticket:  cv.Ticket,
	sample:  cv.Sample,
	started: u64,
}

// The read grant is the linearization point of one observation.
console_take :: proc(console: ^Console_Host) -> (grant: Console_Grant, ok: bool) {
	g := console.g
	sync.mutex_lock(&g.mu)
	defer sync.mutex_unlock(&g.mu)
	gen_pump_locked(g)
	if g.failed || !sa.read(&g.st, g.generation, g.ordinal) { return {}, false }
	g.reads += 1
	grant.ticket = {generation = g.generation, ordinal = g.ordinal, revision = console.publication.value.revision}
	grant.sample = ch.sample(&g.st, console.controller, gen_clock(g))
	grant.started = g.call_started
	return grant, true
}

// Recheck after all slow work. A superseded result is discarded.
console_release :: proc(console: ^Console_Host, ticket: cv.Ticket) -> bool {
	g := console.g
	sync.mutex_lock(&g.mu)
	defer sync.mutex_unlock(&g.mu)
	gen_pump_locked(g)
	current := cv.Ticket{generation = g.st.generation, ordinal = g.st.ticket, revision = console.publication.value.revision}
	return !g.failed && cv.release_ok(ticket, current, console.controller.attached, g.st.retired)
}

Console_Wait :: struct {
	g:        ^Gen_Serve,
	deadline: u64, // absolute tick
}

console_alive :: proc(ctx: rawptr) -> bool {
	wait := cast(^Console_Wait)ctx
	g := wait.g
	sync.mutex_lock(&g.mu)
	defer sync.mutex_unlock(&g.mu)
	gen_pump_locked(g)
	return !g.failed && !g.st.retired && gen_clock(g) < wait.deadline
}

@(private = "file")
console_digits :: proc(dst: []u8, v: u64) -> int {
	digits: [20]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	return copy(dst, digits[i:])
}

// Announce one request. The version two line also names the operation.
console_request :: proc(console: ^Console_Host, operation: string = "") -> bool {
	g := console.g
	sync.mutex_lock(&g.mu)
	defer sync.mutex_unlock(&g.mu)
	gen_pump_locked(g)
	if g.failed || g.st.retired { return false }
	line: [sa.MAX_LINE]u8
	n := copy(line[:], "INVENTORY ")
	n += console_digits(line[n:], g.generation)
	n += copy(line[n:], " ")
	n += console_digits(line[n:], g.ordinal)
	if operation != "" {
		n += copy(line[n:], " ")
		n += copy(line[n:], operation)
	}
	n += copy(line[n:], "\n")
	if !gen_emit_locked(g, line[:n]) {
		gen_fail_locked(g, "output", 1)
		return false
	}
	console.requests += 1
	return true
}

// One confirmed read, then one correlated version one reply. Everything the
// projection borrows lives in the request arena.
@(private = "file")
console_inventory :: proc(console: ^Console_Host, grant: Console_Grant, arena: mem.Allocator) -> (^ch.Projection, cv.Reply) {
	g := console.g
	if !console.launch.inventory { return nil, .Absent }
	if console.channel.fenced { return nil, .Failed }
	receipt, read_ok := console.read(console.read_ctx, g.root, g.run_id)
	if !read_ok { return nil, .Failed }
	chain, chain_err := make([]u8, len(receipt.chain), arena)
	buffer, buffer_err := make([]u8, ch.MAX_FRAME, arena)
	projection, projection_err := new(ch.Projection, arena)
	if chain_err != nil || buffer_err != nil || projection_err != nil { return nil, .Failed }
	copy(chain, receipt.chain[:])
	d := console.publication.value.definitions[0]
	want := cv.Correlation{
		profile = console.publication.value.profile,
		revision = grant.ticket.revision,
		generation = grant.ticket.generation,
		ordinal = grant.ticket.ordinal,
		run_id = g.run_id,
		instance = d.id,
		workflow = d.workflow_id,
		source = d.source_id,
	}
	if !ch.channel_ready(&console.channel) || !console_request(console) { return nil, .Failed }
	wait := Console_Wait{g = g, deadline = sa.sat_add(grant.started, CONSOLE_INVENTORY_NS)}
	expected := cv.Receipt{revision = receipt.revision, chain = string(chain), cause = receipt.cause}
	reply := ch.channel_reply(&console.channel, buffer, projection, want, expected, console_alive, &wait)
	return projection, reply
}

// The single parent supplied instance of the version one grant.
@(private = "file")
console_read_single :: proc(console: ^Console_Host, grant: Console_Grant, request: cgql.Request, arena: mem.Allocator) -> (view: cgql.View, ok: bool) {
	pub := &console.publication
	if !pub.published { return }
	seen := cv.observe(grant.sample) or_return
	projection: ^ch.Projection
	source := cv.Overview.Unavailable
	if request.query == .Overview {
		reply: cv.Reply
		projection, reply = console_inventory(console, grant, arena)
		source = cv.overview_source(reply)
		if source == .Unavailable { return }
	}
	items, items_err := make([]cgql.Instance_View, len(pub.value.definitions), arena)
	if items_err != nil { return }
	for d, i in pub.value.definitions {
		metadata := cv.metadata_of(pub, d.id) or_return
		items[i] = {definition = d, metadata = metadata, observed = seen}
	}
	view = {profile = pub.value.profile, revision = pub.value.revision, items = items}
	switch request.query {
	case .Instances:
	case .Instance:
		view.items = nil
		if index, found := cv.find(pub, request.identity); found { view.items = items[index:index + 1] }
	case .Overview:
		inv := projection.inventory
		workflows, workflows_err := make([]cv.Workflow, 1, arena)
		runs, runs_err := make([]cgql.Run_View, 1 if source == .One_Run else 0, arena)
		if workflows_err != nil || runs_err != nil { return view, false }
		workflows[0] = inv.workflow
		if source == .One_Run { runs[0] = {run = inv.run, session = console.g.run_id} }
		view.workflows, view.runs = workflows, runs
		view.workflows_truncated, view.runs_truncated = inv.workflows_truncated, inv.runs_truncated
	}
	return view, true
}

// ---------------------------------------------------------------- host of the queries

@(private = "file")
console_principal :: proc(ctx: rawptr) -> rawptr {
	console := cast(^Console_Host)ctx
	return runtime_principal(&console.g.conn)
}

@(private = "file")
console_granted :: proc(ctx: rawptr) -> bool {
	console := cast(^Console_Host)ctx
	g := console.g
	return cv.grant_admits(console_grant(console), console.profile, g.generation, g.run_id)
}

@(private = "file")
console_check :: proc(ctx: rawptr, allowed: bool) -> gql.Decision {
	console := cast(^Console_Host)ctx
	g := console.g
	if !allowed {
		_ = rs.rs_check(&g.conn.session, false)
		return .Deny
	}
	if g.conn.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&g.conn.session, true) else .Deny
}

@(private = "file")
console_dispatch :: proc(ctx: rawptr) -> bool {
	console := cast(^Console_Host)ctx
	return rs.rs_dispatch(&console.g.conn.session)
}

@(private = "file")
console_read_view :: proc(ctx: rawptr, request: cgql.Request, arena: mem.Allocator) -> (cgql.View, bool) {
	console := cast(^Console_Host)ctx
	console.granted = false
	grant, granted := console_take(console)
	if !granted { return {}, false }
	console.current, console.granted = grant, true
	if console.version == .V2 { return console_inventory_read(console, grant, request, arena) }
	return console_read_single(console, grant, request, arena)
}

@(private = "file")
console_done :: proc(ctx: rawptr, ok: bool) -> bool {
	console := cast(^Console_Host)ctx
	released := ok && console.granted && console_release(console, console.current.ticket)
	console.granted = false
	if console.version == .V2 { released = console_inventory_settle(console, released) }
	return rs.rs_settle(&console.g.conn.session, released) && released
}

console_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	console := cast(^Console_Host)host
	if console == nil { return .Deny }
	return cgql.authorize(rawptr(&console.api), principal, kind, field, args)
}

// Any missing evidence is RESOLVER with null data. No input or store byte
// enters a diagnostic.
console_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	console := cast(^Console_Host)host
	if console == nil { return {}, .Failed }
	return cgql.resolve(rawptr(&console.api), principal, kind, field, args, arena)
}

// The executor of the console variant. It runs the same start gate as
// gen_execute and then the console mount.
console_execute :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	g := cast(^Gen_Serve)ctx
	if g == nil || g.console == nil || principal == nil || principal != runtime_principal(&g.conn) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	sync.mutex_lock(&g.mu)
	gen_pump_locked(g)
	started := !g.failed && sa.start(&g.st, g.generation, g.ordinal, gen_clock(g))
	if started { g.executes += 1 }
	sync.mutex_unlock(&g.mu)
	if !started { return gql.error_response(.Unauthenticated, allocator = allocator), .None }
	console := cast(^Console_Host)g.console
	mounted, err := gql.mount(cgql.schema(&console.schema), console_authorize, rawptr(console), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_single_json(&mounted, principal, body, limits, allocator)
}
