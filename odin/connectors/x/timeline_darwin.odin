package x

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import dates "../../cachepolicy"
import sa "../socialauth"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
Timeline_Step :: enum {Identity, Following, Posts}

@(private)
Timeline_Item :: struct {
	row, includes: soc.JSON_Node,
	id: string,
	when_ms: i64,
	ordinal: int,
}

@(private)
Timeline :: struct {
	step: Timeline_Step,
	bytes, count, n_users, maximum, users_limit, per_user: int,
	users: [100]string,
	items: []Timeline_Item,
	reached_limit: bool,
}

@(private)
has_activity :: proc(node: soc.JSON_Node) -> bool {
	if node.kind != .Object {return false}
	for metric in node.items {
		if metric.kind == .Number && !strings.has_prefix(metric.text, "-") {return true}
	}
	return false
}

@(private)
promotion :: proc(post: soc.JSON_Node) -> string {
	promoted, _ := soc.json_member(post, "promoted_metrics")
	if has_activity(promoted) {return "PROMOTED"}
	organic, _ := soc.json_member(post, "organic_metrics")
	return "NOT_PROMOTED" if has_activity(organic) else "UNKNOWN"
}

@(private)
timeline_decode :: proc(user: rawptr, response: ^soc.Response, allocator: mem.Allocator) -> (soc.Page, bool) {
	_ = allocator
	op := cast(^Operation)user
	t := op.timeline
	if len(response.body) > spec.MAX_JSON_BYTES - t.bytes {return {}, false}
	t.bytes += len(response.body)
	response_copy, err := make([]u8, len(response.body), op.allocator)
	if err != nil {return {}, false}
	copy(response_copy, response.body)
	root, parsed := soc.decode_json(string(response_copy), soc.json_bounds(spec.MAX_JSON_BYTES), op.allocator)
	if parsed != .Valid || root.kind != .Object || provider_errors(root) {return {}, false}
	data, _ := soc.json_member(root, "data")
	if t.step == .Identity {
		id, id_ok := member_kind(data, "id", .String)
		return {items = 1}, id_ok && id.text == op.expected_actor
	}
	meta, has_meta := member_kind(root, "meta", .Object)
	if data.kind == .Null && has_meta {data.kind = .Array}
	if data.kind != .Array || len(data.items) > 100 {return {}, false}
	if count, has_count := soc.json_member(meta, "result_count"); has_count {
		number, ok := strconv.parse_u64(count.text, 10)
		if count.kind != .Number || !ok || number != u64(len(data.items)) {return {}, false}
	}
	if cursor, found := soc.json_member(meta, "next_token"); found {
		if cursor.kind != .String || !spec.clean(cursor.text, spec.MAX_CURSOR_BYTES) {return {}, false}
		t.reached_limit = true
	}
	if t.step == .Following {
		for row in data.items {
			id, ok := member_kind(row, "id", .String)
			if !ok || !spec.digits(id.text, 19) {return {}, false}
			if !slice.contains(t.users[:t.n_users], id.text) && t.n_users < t.users_limit {
				t.users[t.n_users] = id.text
				t.n_users += 1
			}
		}
		return {items = u64(t.n_users)}, true
	}
	if len(data.items) > t.per_user || len(data.items) > len(t.items) - t.count {return {}, false}
	includes, _ := soc.json_member(root, "includes")
	if includes.kind != .Null && includes.kind != .Object {return {}, false}
	for row in data.items {
		id, ok := member_kind(row, "id", .String)
		_, text := member_kind(row, "text", .String)
		if !ok || !spec.digits(id.text, 19) || !text {return {}, false}
		created, _ := soc.json_member(row, "created_at")
		when_ms := min(i64)
		if created.kind != .Null {
			value, checked := dates.parse_rfc3339(created.text)
			if created.kind != .String || len(created.text) > 64 || !checked {return {}, false}
			when_ms = value
		}
		t.items[t.count] = {row, includes, id.text, when_ms, t.count}
		t.count += 1
	}
	return {items = u64(len(data.items))}, true
}

@(private)
timeline_fetch :: proc(op: ^Operation, ctx: ^soc.Context, subject: string, step: Timeline_Step) -> soc.Category {
	t := op.timeline
	t.step = step
	remaining := spec.MAX_JSON_BYTES - t.bytes
	if remaining <= 0 {return .Partial}
	path := buffer_start(soc.MAX_TARGET, op.allocator)
	sep := "?"
	switch step {
	case .Identity: put(&path, "/2/users/me?user.fields=id")
	case .Following, .Posts:
		put(&path, "/2/users/")
		put(&path, subject)
		if step == .Following {
			put(&path, "/following")
			query_int(&path, &sep, "max_results", u64(t.users_limit))
			query_pair(&path, &sep, "user.fields", USER_FIELDS)
		} else {
			put(&path, "/tweets")
			query_int(&path, &sep, "max_results", u64(t.per_user))
			query_pair(&path, &sep, "tweet.fields", POST_FIELDS + ",promoted_metrics,organic_metrics")
			query_pair(&path, &sep, "expansions", "author_id,attachments.media_keys,referenced_tweets.id,referenced_tweets.id.author_id")
			query_pair(&path, &sep, "media.fields", "media_key,type,url,preview_image_url,alt_text,width,height,duration_ms")
			query_pair(&path, &sep, "user.fields", USER_FIELDS)
		}
	}
	if path.failed {return .Unsent}
	op.wire = {authority = authority(op.env.origin), target = buffer_text(&path), method = .GET, limits = transport.default_limits()}
	op.wire.limits.body = u64(remaining)
	if !attach_credential(op, &op.wire) {return .Denied}
	seal, sealed := soc.wire_digest(&op.wire)
	if !sealed {return .Invalid}
	op.seal = seal
	outcome, _ := soc.read_pages(ctx, op.main_access, "", {1, u64(remaining), 100, spec.MAX_CURSOR_BYTES},
		read_build, timeline_decode, op.allocator)
	return outcome.category
}

@(private)
timeline_run :: proc(op: ^Operation, ctx: ^soc.Context, out: []u8) -> (int, soc.Outcome) {
	o := &op.command.operands
	t := Timeline{
		maximum = int(param_number(o, "maxResults", 10)),
		users_limit = int(param_number(o, "maxUsers", 25)),
		per_user = int(param_number(o, "maxResultsPerUser", 10)),
	}
	items, err := make([]Timeline_Item, t.users_limit * t.per_user, op.allocator)
	if err != nil {return 1, {category = .Unsent}}
	t.items = items
	op.timeline = &t
	defer op.timeline = nil
	if !live(op) {return 2, {category = .Denied}}
	lease, st := sa.lease(op.env.account, &op.main)
	if st != .Ok {return 2, {category = .Denied}}
	op.main_lease = lease
	timestamp_target := op.expected_actor
	if result := timeline_fetch(op, ctx, timestamp_target, .Identity); result != .Complete {
		return exit_code(result), {category = result}
	}
	if result := timeline_fetch(op, ctx, timestamp_target, .Following); result != .Complete {
		return exit_code(result), {category = result}
	}
	for user in t.users[:t.n_users] {
		if result := timeline_fetch(op, ctx, user, .Posts); result != .Complete {
			return exit_code(result), {category = result}
		}
	}
	slice.sort_by(t.items[:t.count], proc(a, b: Timeline_Item) -> bool {
		if a.when_ms == b.when_ms {return a.ordinal < b.ordinal}
		return a.when_ms > b.when_ms
	})
	includes_promoted, _ := spec.value(o, "includePromoted").(bool)
	buf := buffer_start(len(out), op.allocator)
	put(&buf, "{\"posts\":[")
	seen: [100]string
	accepted, emitted := 0, 0
	for row in t.items[:t.count] {
		if accepted == t.maximum {break}
		if slice.contains(seen[:accepted], row.id) {continue}
		seen[accepted] = row.id
		accepted += 1
		if !includes_promoted && promotion(row.row) == "PROMOTED" {continue}
		if emitted != 0 {put(&buf, ",")}
		if !project_item(&buf, row.row, row.includes, o.select_fields.fields[:o.select_fields.count], false) {
			return 1, {category = .Partial}
		}
		emitted += 1
	}
	put(&buf, "],\"pageInfo\":")
	page_info(&buf, {}, accepted)
	put(&buf, ",\"complete\":")
	write_value(&buf, !t.reached_limit)
	put(&buf, "}")
	if buf.failed {return 1, {category = .Partial}}
	if !authorize(op, {point = .Publish, purpose = .Read, access = op.main_access}) {return 2, {category = .Denied}}
	category: soc.Category = .Partial if t.reached_limit else .Complete
	return exit_code(category), {category = category, written = copy(out, buffer_text(&buf))}
}
