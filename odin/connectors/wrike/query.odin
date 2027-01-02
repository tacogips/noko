package wrike

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import gql "../../../vendor/odin-graphql/graphql"
import auth "../auth"
import secret "../secret"
import transport "../transport"
import "reader"
import "spec"
import "wire"

Query_Options :: struct {
	document, operation, variables: string,
	grants: [spec.ID]bool,
	sink_grant: string, // must be the exact independently approved path
	single: bool,
}

Read_Result :: enum u8 {Invalid, Ok, Unavailable, Publication_Unknown}
@(private)
Query_Context :: struct {env: ^Env, binding: ^Binding, options: Query_Options, publication: Read_Result}

// Validate syntax, shape, operands and grants before opening the account.
validate_query :: proc(o: Query_Options) -> bool {
	return reader.validate({
		document = o.document, operation = o.operation, variables = o.variables,
		grants = o.grants, single = o.single,
	}, o.sink_grant)
}

query :: proc(env: ^Env, b: ^Binding, options: Query_Options,
              allocator := context.allocator, max_result := 0) -> ([]u8, Read_Result) {
	if b == nil {return nil, .Unavailable}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	current, state, checked := inspect(env, b.policy.account, b.policy.host, mem.dynamic_arena_allocator(&scratch))
	if checked != .Ok || state != .Active || current.auth != b.auth ||
	   current.policy.role != .Reader {return nil, .Unavailable}
	job := Query_Context{env, &current, options, .Unavailable}
	q := reader.Query{
		document = options.document, operation = options.operation, variables = options.variables,
		tenant = current.policy.subject, grants = options.grants, single = options.single, max_result = max_result,
		ctx = &job, authorize = query_authorize, resolve = query_resolve,
	}
	answer, ok := reader.execute(&q, allocator)
	if !ok || !live(env, &current) {
		if len(answer) > 0 {mem.zero_explicit(raw_data(answer), len(answer))}
		delete(answer, allocator)
		return nil, job.publication
	}
	return answer, .Ok
}

@(private)
query_authorize :: proc(ctx: rawptr, r: reader.Request) -> bool {
	job := (^Query_Context)(ctx)
	right, ok := right_for(&job.binding.policy, r.op, r.target)
	if !ok || !live(job.env, job.binding, false) ||
	   r.page_size > min(right.max_items, spec.MAX_PAGE_SIZE) {return false}
	if r.op != .Attachments_Download {return job.options.sink_grant == ""}
	return job.options.sink_grant == right.sink && r.destination == right.sink && sink_live(right)
}

@(private)
Collect :: struct {
	op: spec.ID,
	items: [dynamic]gql.Value,
	allocator: mem.Allocator,
}

@(private)
query_collect :: proc(ctx: rawptr, o: json.Object, token: string) -> bool {
	c := (^Collect)(ctx)
	output, good := reader.row_value(c.op, o, token, c.allocator)
	if !good {return false}
	_, err := append(&c.items, output)
	return err == nil
}

@(private)
query_resolve :: proc(ctx: rawptr, r: reader.Request, arena: mem.Allocator) -> (gql.Value, bool) {
	job := (^Query_Context)(ctx)
	if !query_authorize(job, r) {return {}, false}
	right, _ := right_for(&job.binding.policy, r.op, r.target)
	if r.op == .Attachments_Download {return query_download(job, r, right, arena)}
	collected := Collect{op = r.op, allocator = arena}
	collected.items.allocator = arena
	cursor, ok := read_rows(job.env, job.binding, r, query_collect, &collected, arena)
	if !ok {return {}, false}
	if r.op == .Tasks_List {return reader.connection(collected.items[:], cursor, arena)}
	if spec.listing(r.op) {return gql.v_list(collected.items[:]), true}
	if len(collected.items) == 0 {return gql.v_null(), true}
	return collected.items[0], true
}

@(private)
Row_Proc :: proc(rawptr, json.Object, string) -> bool

// The visitor borrows a single decoded page only. The result is complete
// unless the caller explicitly requested a single tasks page with a cursor.
@(private)
read_rows :: proc(env: ^Env, b: ^Binding, r: reader.Request, visit: Row_Proc, ctx: rawptr,
                  allocator: mem.Allocator, tracker := false) -> (string, bool) {
	if tracker && (r.op != .Tasks_List || r.target.kind != .Folder || r.page_size != 0 || r.cursor != "") {return "", false}
	if !reader.valid(r) || r.op == .Attachments_Download || visit == nil {return "", false}
	right, allowed := right_for(&b.policy, r.op, r.target)
	if !allowed || r.page_size > right.max_items {return "", false}
	if tracker {right.max_bytes = min(right.max_bytes, TRACKER_MAX_RESULT)}
	s: Session
	if !session_open(&s, env, b) {return "", false}
	defer session_close(&s)
	pager: transport.Pager
	transport.pager_open(&pager, right.max_pages, u64(right.max_bytes))
	defer transport.pager_close(&pager)
	if !transport.pager_seed(&pager, r.cursor) {return "", false}
	cursors: [spec.MAX_PAGES + 1][spec.MAX_CURSOR]u8
	identities: mem.Dynamic_Arena
	mem.dynamic_arena_init(&identities)
	defer mem.dynamic_arena_destroy(&identities)
	identity_allocator := mem.dynamic_arena_allocator(&identities)
	seen := make(map[string]bool, identity_allocator)
	defer delete(seen)
	cursor := r.cursor
	total := 0
	for index in 0..<right.max_pages {
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch)
		defer mem.dynamic_arena_destroy(&scratch)
		a := mem.dynamic_arena_allocator(&scratch)
		context.temp_allocator = a
		size := 0
		if r.op == .Tasks_List {
			size = 100 if tracker else r.page_size if r.page_size > 0 else min(100, right.max_items - total)
			if size == 0 {return "", false}
		}
		path, params, body, formed := reader.build(r, cursor, size, a)
		if tracker && formed {
			fields :: "&fields=%5B%22description%22%2C%22parentIds%22%2C%22customStatusId%22%5D"
			query, joined := strings.concatenate({params, fields}, a)
			if joined != nil {return "", false}
			params = query
		}
		request, ready := request(&s, .Get, path, params, body, right.max_bytes - int(pager.bytes))
		if !formed || !ready || !session_live(&s) || request.limits.body == 0 {return "", false}
		reply, fault := transport.perform(&s.client, request)
		defer transport.response_destroy(&reply)
		if fault.code != .None || !session_live(&s) {return "", false}
		if reply.status == 401 {
			// Refresh the stored credential for a subsequent invocation. This
			// query remains bound to its original generation and publishes none.
			new_lease, _ := acquire(env, b, false, s.lease.generation)
			auth.lease_destroy(&new_lease)
			return "", false
		}
		if reply.status != 200 {return "", false}
		token := secret.expose(s.lease.access)
		items, next, decoded := wire.envelope(reply.body, a)
		if !decoded || strings.contains(next, token) || len(items) > right.max_items - total ||
		   !spec.listing(r.op) && (len(items) > 1 || next != "") ||
		   size > 0 && len(items) > size {return "", false}
		for raw in items {
			item, object := raw.(json.Object)
			id := wire.member(item, "id")
			if !object || !reader.matches(r, item, b.policy.subject) || seen[id] {return "", false}
			owned, cloned := strings.clone(id, identity_allocator)
			if cloned != nil {return "", false}
			_, inserted := map_insert(&seen, owned, true)
			if inserted != nil || !visit(ctx, item, token) {return "", false}
		}
		total += len(items)
		step := transport.pager_advance(&pager, next, u64(len(reply.body)))
		if !session_live(&s) {return "", false}
		if step == .Done {return "", true}
		if step == .Cycle || step == .Memory {return "", false}
		if r.op == .Tasks_List && (r.page_size > 0 || r.cursor != "") {
			return clone_cursor(next, allocator)
		}
		if step != .More || pager.bytes == pager.max_bytes {return "", false}
		cursor = string(cursors[index][:copy(cursors[index][:], next)])
	}
	return "", false
}

@(private)
clone_cursor :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	copy, err := strings.clone(s, allocator)
	return copy, err == nil
}

@(private)
sink_live :: proc(r: Right) -> bool {
	leaf: [256]u8
	dir := open_parent(-1, r.sink, &leaf)
	if dir < 0 {return false}
	root, ok := owner_of(dir)
	closed := posix.close(dir)
	return closed == .OK && ok && root.device == r.sink_device && root.inode == r.sink_inode
}

@(private)
Sink_Context :: struct {session: ^Session, right: Right, parent: posix.FD}

@(private)
sink_admit :: proc(ctx: rawptr) -> bool {
	s := (^Sink_Context)(ctx)
	actual, ok := owner_of(s.parent)
	return ok && actual.device == s.right.sink_device && actual.inode == s.right.sink_inode &&
	       sink_live(s.right) && session_live(s.session)
}

@(private)
query_download :: proc(job: ^Query_Context, r: reader.Request, right: Right, a: mem.Allocator) -> (gql.Value, bool) {
	leaf: [256]u8
	parent := open_parent(-1, right.sink, &leaf)
	if parent < 0 {return {}, false}
	defer posix.close(parent)
	s: Session
	if !session_open(&s, job.env, job.binding) {return {}, false}
	defer session_close(&s)
	sink := Sink_Context{&s, right, parent}
	path, _, _, encoded := reader.build(r, "", 0, a)
	req, built := request(&s, .Get, path, "", "", right.max_bytes, {&sink, sink_admit})
	if !encoded || !built || !sink_admit(&sink) {return {}, false}
	req.whole = true
	count, media, status, fault := transport.download_at(&s.client, req, parent, string(cstring(&leaf[0])))
	if fault.published {job.publication = .Publication_Unknown}
	if fault.code != .None || status != 200 {return {}, false}
	job.publication = .Publication_Unknown
	if !sink_admit(&sink) || strings.contains(media, secret.expose(s.lease.access)) {return {}, false}
	return reader.download_value(right.sink, count, media, a)
}
