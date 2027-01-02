package x

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:time"
import sa "../socialauth"
import soc "../soceffects"
import tr "../../taskreconcile"
import "spec"

@(private)
Collect_Invocation :: struct {
	env: ^Environment,
	command: Command,
	raw: string,
	primary: sa.Binding,
	owner: sa.Binding,
	local: Local_Policy,
	pin_policy: Local_Policy,
	pin: Local_Pin,
	budget: Reader_Budget,
	allocator: mem.Allocator,
	caches: [2]Collection_Cache,
	claim: Collect_Record,
	preview, launch: soc.Digest,
	binding_only, fresh: bool,
}

@(private)
collection_current :: proc(turn: ^Collect_Invocation) -> bool {
	if !local_dispatch_live(turn.env) {return false}
	if turn.pin.identity != {} && (!local_policy_current(turn.env, &turn.pin_policy) ||
	   !local_pin_current(&turn.pin)) {return false}
	if !turn.primary.valid {return local_policy_current(turn.env, &turn.local)}
	return sa.revalidate(turn.env.account, &turn.primary) == .Ok &&
	       sa.revalidate(turn.env.account, &turn.owner) == .Ok && collection_cache_current(turn)
}

@(private)
collection_stop :: proc(user: rawptr) -> bool {
	turn := cast(^Collect_Invocation)user
	if !turn.primary.valid && turn.local.owner == {} {return !local_dispatch_live(turn.env)}
	return !collection_current(turn)
}

@(private)
collection_now :: proc(user: rawptr) -> tr.Instant {
	e := (cast(^Collect_Invocation)user).env.effects
	return {seconds = e.wall_seconds(e.user)}
}

@(private)
collection_wait :: proc(user: rawptr, until: tr.Instant) -> soc.Category {
	for !collection_stop(user) {
		now := collection_now(user)
		if !tr.before(now, until) {return .Complete}
		time.sleep(50*time.Millisecond)
	}
	return .Unsent
}

// Collection is bounded as a turn. Exact page targets are also checked
// against the reader policy before custody reaches the transport.
collection_policy_target :: proc(prefix, authors: []string, a: mem.Allocator) -> (string, bool) {
	h: hash.Context
	digest_init(&h, "noko.x.collection-target.v1")
	frame_number(&h, u64(len(prefix)))
	for id in prefix {frame(&h, id)}
	frame_number(&h, u64(len(authors)))
	for author in authors {frame(&h, author)}
	hex: [64]u8
	digest_hex(finish(&h), &hex)
	path, err := strings.concatenate({"sha256:", string(hex[:])}, a)
	return path, err == nil
}

@(private)
collection_read_command :: proc(cmd: Command, request: Collect_Read_Request) -> Command {
	params: [spec.MAX_ARGS]spec.Value
	#partial switch request.kind {
	case .posts: params[0] = request.ids
	case .search_posts:
		params[0] = request.query
		params[1] = u64(request.page_size)
		if request.since_id != "" {params[2] = request.since_id}
		if request.start_time != "" {params[4] = request.start_time}
		if request.end_time != "" {params[5] = request.end_time}
	}
	return {verb = .Read, id = request.kind, account = cmd.account, target = cmd.target, origin = cmd.origin,
		credential = cmd.credential, primary = spec.operation_right(request.kind),
		operands = {request.kind, spec.arguments(request.kind, params), {fields = {0 = "id"}, count = 1},
			min(cmd.operands.timeout_ms, 30_000), "", {}, {}, nil}}
}

@(private)
collection_bind_reader :: proc(turn: ^Collect_Invocation, request: Collect_Read_Request,
                                 a: mem.Allocator) -> (sa.Binding, bool) {
	cmd := collection_read_command(turn.command, request)
	target, valid := target_selector(cmd, a)
	if !valid {return {}, false}
	right := right_of(cmd.id)
	primary := &turn.primary
	need := primary.need
	need.right, need.grant, need.target = right, right, target
	need.limits.requests = 1
	if cmd.id == .search_posts {need.limits.response_bytes = 8*1024*1024}
	binding, status := sa.bind(turn.env.account, need, a)
	if status != .Ok {return {}, false}
	if generation_digest(primary, nil) != generation_digest(&binding, nil) {
		sa.binding_destroy(&binding)
		return {}, false
	}
	return binding, true
}

@(private)
collection_admit :: proc(user: rawptr, cmd: ^Command, needs: Collect_Needs, out: []u8,
                           a: mem.Allocator) -> (Collect_Binding, soc.Outcome) {
	turn := cast(^Collect_Invocation)user
	cache := needs.author_cache || needs.usage_cache
	if !cache && (cmd.verb != .Read || len(cmd.read_grants) != int(turn.pin.identity != {}) || len(cmd.create_grants) != 0) ||
	   cache && cmd.verb != .Plan && cmd.verb != .Apply {return {}, {category = .Denied}}
	e := turn.env
	if needs.max_reads == 0 {
		policy, allowed := local_policy_read(e.effects.dir, cmd.account, turn.allocator)
		if !allowed || !local_policy_allows(&policy, needs.rights.primary) ||
		   u64(len(turn.raw)) > policy.limits.request_bytes {return {}, {category = .Denied}}
		turn.local = policy
		if cache {
			if !collection_empty_cache_allowed(turn, needs) {return {}, {category = .Denied}}
			return {}, collection_cache_plan(turn, cmd, needs, out)
		}
		return {}, {category = .Complete}
	}
	if e.account == nil || e.origin != cmd.origin || e.credential != cmd.credential {return {}, {category = .Denied}}
	target, valid := collection_policy_target(needs.lookup_prefix, needs.author_handles, a)
	if !valid {return {}, {category = .Invalid}}
	right := right_of(.collect)
	limits := sa.Limits{requests = u32(needs.max_reads), response_bytes = spec.MAX_JSON_BYTES,
		seconds = (min(cmd.operands.timeout_ms, 30_000)+999)/1000}
	binding, status := sa.bind(e.account, {profile = .X_Reader, origin = cmd.origin, credential = cmd.credential,
		account = cmd.account, right = right, grant = right, target = target, limits = limits}, turn.allocator)
	if status != .Ok {return {}, {category = .Denied}}
	turn.primary = binding
	actor := sa.binding_identity(&turn.primary)
	owner, owner_allowed := collection_bind_reader(turn, {kind = .account_me}, turn.allocator)
	if !owner_allowed {return {}, {category = .Denied}}
	turn.owner = owner
	if len(needs.lookup_prefix) > 0 {
		page, checked := collection_bind_reader(turn, {kind = .posts, ids = needs.lookup_prefix}, a)
		sa.binding_destroy(&page)
		if !checked {return {}, {category = .Denied}}
	} else {
		decoded, ok := collect_input(turn.raw, a)
		if !ok {return {}, {category = .Invalid}}
		input := decoded
		plan, planned := collect_plan_authors(&input, needs.now, a)
		if !planned {return {}, {category = .Invalid}}
		for groups in ([2][]Collect_Group{plan.regular, plan.sampled}) {
			for group in groups {
				page, allowed := collection_bind_reader(turn, {kind = .search_posts, query = group.query,
					page_size = input.page_size}, a)
				sa.binding_destroy(&page)
				if !allowed {return {}, {category = .Denied}}
			}
		}
	}
	turn.budget = {limits.requests, limits.response_bytes}
	admitted := Collect_Binding{actor.subject, generation_digest(&turn.primary, nil)}
	if !cache {return admitted, {category = .Complete}}
	cache_status := collection_cache_prepare(turn, needs, !turn.binding_only || turn.fresh)
	if cache_status != .Complete {return {}, {category = cache_status}}
	return admitted, collection_cache_plan(turn, cmd, needs, out)
}

@(private)
collection_gate :: proc(user: rawptr, request: soc.Authorization) -> bool {
	turn := cast(^Collect_Invocation)user
	effects := turn.env.effects
	return collection_current(turn) &&
	       (effects.authorize == nil || effects.authorize(effects.user, request))
}

@(private)
collection_fault :: proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
	effects := (cast(^Collect_Invocation)user).env.effects
	return effects.fault == nil || effects.fault(effects.user, point, ordinal)
}

@(private)
collection_wall :: proc(user: rawptr) -> i64 {return collection_now(user).seconds}

@(private)
collection_owner_request :: proc(request: Collect_Read_Request) -> bool {
	return request.kind == .account_me && request.ids == nil && request.query == "" &&
	       request.start_time == "" && request.end_time == "" && request.since_id == "" &&
	       request.next_token == "" && request.page_size == 0 &&
	       request.projection.fields == nil && request.projection.root_alias == ""
}

@(private)
collection_read :: proc(user: rawptr, binding: Collect_Binding, request: Collect_Read_Request,
                          a: mem.Allocator) -> (Collect_Read_Report, soc.Category) {
	turn := cast(^Collect_Invocation)user
	if !collection_current(turn) || binding.generation != generation_digest(&turn.primary, nil) {
		return {}, .Denied
	}
	env := turn.env^
	env.invocation = nil
	env.effects.user, env.effects.live, env.effects.authorize = turn, proc(user: rawptr) -> bool {
		return !collection_stop(user)
	}, collection_gate
	env.effects.wall_seconds, env.effects.fault = collection_wall, collection_fault
	report: Read_Report
	status: soc.Category
	#partial switch request.kind {
	case .account_me:
		if !collection_owner_request(request) {return {}, .Invalid}
		report, status = reader_collection_owner(&env, collection_read_command(turn.command, request), &turn.budget, a)
	case .posts:
		report, status = reader_read(&env, collection_read_command(turn.command, request), &turn.budget, a)
	case .search_posts:
		report, status = reader_collection_page(&env, collection_read_command(turn.command, request), request.next_token, &turn.budget, a)
	case:
		return {}, .Invalid
	}
	return collection_read_report(request.kind, &report, status, a,
		{turn.caches[0].file.root.root >= 0, turn.caches[1].file.root.root >= 0})
}

@(private)
collection_read_report :: proc(kind: spec.ID, report: ^Read_Report, status: soc.Category,
                               a: mem.Allocator, caches: [2]bool) -> (Collect_Read_Report, soc.Category) {
	out := Collect_Read_Report{attempts = report.usage.requests}
	if !collection_cache_observe(report, &out, a, caches) {return out, .Partial}
	if status != .Complete && !(kind == .posts && report.partial) {return out, status}
	if kind == .account_me {
		out.account_id, out.handle = collect_str(report.data, "id"), collect_str(report.data, "username")
	} else {
		posts, staged := collection_stage_rows(report.rows, report.author_delta, a)
		if staged != .Complete {
			out.author_delta = ""
			return out, staged
		}
		out.posts, out.next_token = posts, report.next
	}
	return out, .Complete
}

// Reader has already rejected duplicate JSON keys. The copies and their
// borrowed values live in the page arena. Admission still checks dates.
@(private)
collection_stage_rows :: proc(rows, authors: []soc.JSON_Node,
                              a: mem.Allocator) -> ([]soc.JSON_Node, soc.Category) {
	if len(rows) == 0 {return nil, .Complete}
	if len(rows) > max(int)/size_of(soc.JSON_Node) {return nil, .Unsent}
	posts, allocation := make([]soc.JSON_Node, len(rows), a)
	if allocation != nil {return nil, .Unsent}
	for row, i in rows {
		if row.kind != .Object || len(row.keys) != len(row.items) {return nil, .Partial}
		created_at, author_at := -1, -1
		for key, j in row.keys {
			switch key {
			case "createdAt": return nil, .Partial
			case "created_at": created_at = j
			case "author": author_at = j
			}
		}
		joined: soc.JSON_Node
		if author_id := collect_str(row, "author_id"); author_id != "" {
			for author in authors {
				if collect_str(author, "id") != author_id {continue}
				if author_at >= 0 || joined.kind == .Object {return nil, .Partial}
				joined = author
			}
		}
		count := len(row.keys)
		if count >= max(int)/max(size_of(string), size_of(soc.JSON_Node)) {return nil, .Unsent}
		end := count + int(joined.kind == .Object)
		keys, keys_err := make([]string, end, a)
		if keys_err != nil {return nil, .Unsent}
		items, items_err := make([]soc.JSON_Node, end, a)
		if items_err != nil {return nil, .Unsent}
		copy(keys, row.keys)
		copy(items, row.items)
		if created_at >= 0 {keys[created_at] = "createdAt"}
		if end != count {keys[count], items[count] = "author", joined}
		posts[i] = row
		posts[i].keys, posts[i].items = keys, items
	}
	return posts, .Complete
}

@(private)
invocation_collect_execute :: proc(env: ^Environment, cmd: Command, out: []u8,
                                    preview, launch: soc.Digest, a: mem.Allocator) -> (int, soc.Outcome) {
	if !local_dispatch_live(env) || env.effects.wall_seconds == nil {return 2, {category = .Denied}}
	turn := Collect_Invocation{env = env, command = cmd, preview = preview, launch = launch}
	for &cache in turn.caches {cache.file.root.root, cache.lock = -1, -1}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	turn.allocator = mem.dynamic_arena_allocator(&arena)
	defer sa.binding_destroy(&turn.primary)
	defer sa.binding_destroy(&turn.owner)
	if !collection_input(&turn) {
		_ = local_pin_close(&turn.pin)
		return 2, {category = .Denied}
	}
	adapter := Collect_Adapter{user = &turn, admit = collection_admit, read = collection_read,
		now = collection_now, wait = collection_wait, stop = collection_stop, commit = collection_cache_commit,
		status = collection_cache_status_dispatch}
	limited := out
	mode, _ := cmd.operands.local.mode.(spec.Collect_Input_Mode)
	if mode.empty_lookup {
		policy, allowed := local_policy_read(env.effects.dir, cmd.account, turn.allocator)
		if !allowed { _ = local_pin_close(&turn.pin); return 2, {category = .Denied} }
		limited = out[:min(len(out), int(policy.limits.response_bytes))]
	}
	code, outcome := collect_run(cmd, turn.raw, &adapter, limited, a)
	if mode.empty_lookup && cmd.verb == .Apply && outcome.category == .Complete {
		record := turn.claim
		record.category, record.parent = .Complete, turn.claim.tag
		if collection_record_save(&turn, &record, .Receipt) == .Durable {
			outcome.durable, outcome.evidence = true, record.tag
		} else {code, outcome = 1, {intent = turn.claim.intent, category = .Unknown}}
	}
	if outcome.written > 0 && !collection_current(&turn) {
		outcome.category, outcome.written, code = .Denied, 0, 2
	}
	pin_closed := local_pin_close(&turn.pin)
	cache_closed := collection_cache_close(&turn)
	if !pin_closed || !cache_closed {return 1, outcome}
	if turn.local.owner != {} && u64(outcome.written) > turn.local.limits.response_bytes {
		return 1, {category = .Partial}
	}
	return code, outcome
}


@(private)
collection_workflow_binding :: proc(env: ^Environment, command: Command, preview: soc.Digest,
                                    fresh: bool, a: mem.Allocator) -> (soc.Digest, bool) {
	if (command.verb != .Read && command.verb != .Apply) || env == nil || env.effects.wall_seconds == nil || !local_dispatch_live(env) {
		return {}, false
	}
	turn := Collect_Invocation{env = env, command = command, allocator = a,
		preview = preview, binding_only = true, fresh = fresh}
	for &cache in turn.caches {cache.file.root.root, cache.lock = -1, -1}
	defer local_pin_close(&turn.pin)
	if !collection_input(&turn) || !local_input_matches(.collect, command.operands.local, turn.raw, a) {return {}, false}
	input, parsed := collect_input(turn.raw, a)
	if !parsed {return {}, false}
	operands := command.operands
	needs, checked := spec.rights_for(&operands)
	if !checked || len(command.related) != int(needs.count) {return {}, false}
	for right in needs.related[:needs.count] {
		found := false
		for entry in command.related {if entry == (Related_Right{right, command.account}) {found = true; break}}
		if !found {return {}, false}
	}

	defer sa.binding_destroy(&turn.primary)
	defer sa.binding_destroy(&turn.owner)
	now := collection_now(&turn)
	max_reads := 0
	if !input.mode.empty_lookup {
		max_reads = 2
		if input.mode.mode == .Author {
			plan, planned := collect_plan_authors(&input, now, a)
			full, grouped := collect_groups(input.handles, a)
			if !planned || !grouped {return {}, false}
			max_reads = 1 + max(len(full), len(plan.regular))*(input.max_pages+int(input.fresh)) + len(plan.sampled)
		}
	}
	cmd := command
	binding, admitted := collection_admit(&turn, &cmd, {rights = needs, max_reads = max_reads,
		lookup_prefix = input.ids[:min(len(input.ids), input.maximum)], author_handles = input.handles, now = now,
		scope = input.scope, author_cache = input.mode.user_cache, usage_cache = input.mode.usage_cache}, nil, a)
	closed := collection_cache_close(&turn)
	if admitted.category != .Complete || !closed {return {}, false}
	h: hash.Context
	digest_init(&h, "noko.x.collection.saved.v1")
	p := preview
	frame_bytes(&h, p[:])
	frame(&h, turn.raw)
	frame_bytes(&h, turn.pin.identity[:])
	generation := binding.generation if turn.primary.valid else turn.local.generation
	frame_bytes(&h, generation[:])
	if command.verb == .Apply {
		id, confirm := command.approval.id, command.approval.confirm
		frame_bytes(&h, id[:])
		frame_bytes(&h, confirm[:])
	}
	return finish(&h), true
}

@(private)
collection_input :: proc(turn: ^Collect_Invocation) -> bool {
	turn.pin.root.root = -1
	if _, pinned := turn.command.operands.local.source.(spec.File_Ref); pinned {
		policy, allowed := local_policy_read(turn.env.effects.dir, turn.command.account, turn.allocator)
		if !allowed || !local_pin_prepare(&turn.pin, turn.env, &policy, turn.command, turn.allocator) {return false}
		turn.pin_policy = policy
		turn.raw = turn.pin.raw
		return true
	}
	if inline, ok := turn.command.operands.local.source.(spec.Inline_Local_Input); ok {
		turn.raw = string(inline)
		return true
	}
	return turn.command.verb == .Status
}
