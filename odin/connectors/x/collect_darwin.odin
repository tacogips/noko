package x

import "core:mem"
import "core:slice"
import "core:strings"
import auth "../auth"
import soc "../soceffects"
import "spec"
import tr "../../taskreconcile"

Collect_Read_Request :: struct {
	kind: spec.ID, // account_me, posts, or search_posts
	ids: []string,
	query, start_time, end_time, since_id, next_token: string,
	page_size: int,
	projection: spec.Projection,
}

Collect_Read_Report :: struct {
	account_id, handle: string,
	posts: []soc.JSON_Node,
	next_token: string,
	attempts, retry_attempts: u32,
	backoff_ms: u64,
	http_status: u16,
	author_delta, usage_observation: string, // validated Reader-owned cache records
}

COLLECT_AUTHOR_CACHE_BYTES :: 512*1024
COLLECT_USAGE_CACHE_BYTES :: 10*1024*1024
COLLECT_AUTHOR_CACHE_DAYS :: 30
COLLECT_USAGE_CACHE_DAYS :: 35
COLLECT_CACHE_CLOCK_SKEW_SECONDS :: 5*60

Collect_Cache_Status :: enum u8 {Off, Empty, No_Delta, Persisted, Stale, Failed, Uncertain}

Collect_Cache_Record :: struct {
	ordinal: int,
	kind: spec.ID,
	author, usage: string,
	attempts: u32,
	category: soc.Category,
}

Collect_Cache_Batch :: struct {
	scope: string,
	records: []Collect_Cache_Record,
	now: tr.Instant,
	author, usage: Collect_Cache_Status,
}

Collect_Cache_Result :: struct {
	author, usage: Collect_Cache_Status,
	receipt: soc.Outcome,
}

Collect_Needs :: struct {
	rights: spec.Right_Needs,
	scope: string,
	expected_account, expected_handle: string,
	max_reads: int,
	lookup_prefix: []string,
	author_handles: []string,
	author_cache, usage_cache: bool,
	input_digest: soc.Digest,
	now: tr.Instant,
}

Collect_Binding :: struct {
	subject: string,
	generation: soc.Digest,
}

Collect_Adapter :: struct {
	user: rawptr,
	// Bind all exact rights and the request budget without a provider read.
	// For Apply, durably consume the matching approval before returning Complete.
	// For Plan, issue and render the approval in out and return immediately.
	admit: proc(user: rawptr, command: ^Command, needs: Collect_Needs, out: []u8, a: mem.Allocator) -> (Collect_Binding, soc.Outcome),
	read: proc(user: rawptr, binding: Collect_Binding, request: Collect_Read_Request, a: mem.Allocator) -> (Collect_Read_Report, soc.Category),
	// One foreground commit through Reader's private storage and local journal.
	// Recheck owner/scope/version/generation under lock; never open or call the provider.
	commit: proc(user: rawptr, binding: Collect_Binding, batch: Collect_Cache_Batch, a: mem.Allocator) -> Collect_Cache_Result,
	now: proc(user: rawptr) -> tr.Instant,
	stop: proc(user: rawptr) -> bool,
	// Wait until a wall-clock instant, bounded by the host's monotonic deadline.
	wait: proc(user: rawptr, until: tr.Instant) -> soc.Category,
	// Reopen the local receipt with fresh exact authority and inspect storage.
	// This callback must never repeat collection or perform a provider read.
	status: proc(user: rawptr, command: ^Command, out: []u8, a: mem.Allocator) -> soc.Outcome,
}

@(private)
Collect_Turn :: struct {
	adapter: ^Collect_Adapter,
	input: ^Collect_Input,
	binding: Collect_Binding,
	records: [dynamic]Collect_Cache_Record,
	reads, max_reads, author_bytes, usage_bytes: int,
	author_overflow, usage_overflow: bool,
	a: mem.Allocator,
}

@(private)
collect_stopped :: proc(turn: ^Collect_Turn) -> bool {
	return turn.adapter.stop != nil && turn.adapter.stop(turn.adapter.user)
}

@(private)
collect_read :: proc(turn: ^Collect_Turn, request: Collect_Read_Request, a: mem.Allocator) -> (Collect_Read_Report, soc.Category) {
	if collect_stopped(turn) || turn.reads >= turn.max_reads {return {}, .Unsent}
	turn.reads += 1
	return turn.adapter.read(turn.adapter.user, turn.binding, request, a)
}

@(private)
collect_record :: proc(turn: ^Collect_Turn, request: spec.ID, report: ^Collect_Read_Report, category: soc.Category, accepted: bool) {
	if report.attempts == 0 || !(turn.input.mode.user_cache || turn.input.mode.usage_cache) {return}
	author := report.author_delta if accepted && turn.input.mode.user_cache else ""
	usage := report.usage_observation if turn.input.mode.usage_cache else ""
	if len(author) > COLLECT_AUTHOR_CACHE_BYTES - turn.author_bytes {turn.author_overflow = true}
	if len(usage) > COLLECT_OUTPUT_LIMIT - turn.usage_bytes {turn.usage_overflow = true}
	if turn.author_overflow {author = ""}
	if turn.usage_overflow {usage = ""}
	if author == "" && !turn.input.mode.usage_cache {return}
	author_copy, author_err := strings.clone(author, turn.a)
	usage_copy, usage_err := strings.clone(usage, turn.a)
	if author_err != nil {turn.author_overflow = true}
	if usage_err != nil {turn.usage_overflow = true}
	if _, err := append(&turn.records, Collect_Cache_Record{turn.reads, request, author_copy, usage_copy,
		report.attempts, category}); err != nil {
		turn.author_overflow = turn.input.mode.user_cache
		turn.usage_overflow = turn.input.mode.usage_cache
		return
	}
	turn.author_bytes += len(author_copy)
	turn.usage_bytes += len(usage_copy)
}

@(private)
collect_cache_text :: proc(status: Collect_Cache_Status) -> string {
	switch status {
	case .Off: return "off"
	case .Empty: return "empty"
	case .No_Delta: return "no-delta"
	case .Persisted: return "persisted"
	case .Stale: return "stale"
	case .Failed: return "failed"
	case .Uncertain: return "uncertain"
	}
	return "failed"
}

@(private)
collect_cache_status :: proc(turn: ^Collect_Turn, now: tr.Instant, accepted: bool) -> Collect_Cache_Result {
	mode := turn.input.mode
	author := Collect_Cache_Status.No_Delta if mode.user_cache else .Off
	usage := Collect_Cache_Status.No_Delta if mode.usage_cache else .Off
	if mode.empty_lookup {return {.Empty if mode.user_cache else .Off, .Empty if mode.usage_cache else .Off, {}}}
	if !(mode.user_cache || mode.usage_cache) {return {}}
	if collect_stopped(turn) {return {.Failed if mode.user_cache else .Off, .Failed if mode.usage_cache else .Off, {}}}
	if turn.author_overflow {author = .Failed}
	if turn.usage_overflow {usage = .Failed}
	for &record in turn.records {
		if !accepted || turn.author_overflow {record.author = ""}
		if turn.usage_overflow {record.usage = ""}
	}
	return turn.adapter.commit(turn.adapter.user, turn.binding,
		{turn.input.scope, turn.records[:], now, author, usage}, turn.a)
}

// Public foreground collection dispatcher. Parser/registration owners call
// this before the legacy single-wire path. Adapter hooks are trusted host
// callbacks, with authority and lifetimes defined in collect_HANDOFF.md.
collect_run :: proc(command: Command, raw: string, adapter: ^Collect_Adapter, out: []u8, backing: mem.Allocator) -> (int, soc.Outcome) {
	if command.verb == .Status {
		result := collect_reopen(command, raw, adapter, out, backing)
		return exit_code(result.category), result
	}
	_, outcome := collect_execute(command, raw, adapter, out, backing)
	return exit_code(outcome.category), outcome
}

@(private)
collect_reopen :: proc(command: Command, raw: string, adapter: ^Collect_Adapter, out: []u8, backing: mem.Allocator) -> soc.Outcome {
	if adapter == nil || adapter.status == nil || command.id != .collect ||
	   !auth.valid_name(command.account) || command.reader_account != "" || command.target != "" ||
	   command.primary != spec.operation_right(.collect) || raw != "" ||
	   command.approval.id == {} || command.approval.confirm != {} {return {category = .Denied}}
	o := command.operands
	if o.id != .Invalid || o.args != nil || o.select_fields != {} ||
	   o.timeout_ms != 0 || o.correlation != "" || o.local != {} ||
	   o.projection.fields != nil || o.projection.root_alias != "" || o.attachments != nil {return {category = .Invalid}}
	for grant, i in command.related {
		if grant.account != command.account || !spec.right_valid(grant.right) || slice.contains(command.related[:i], grant) {
			return {category = .Denied}
		}
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer mem.dynamic_arena_destroy(&arena)
	cmd := command
	result := adapter.status(adapter.user, &cmd, out, mem.dynamic_arena_allocator(&arena))
	if result.category == .Denied {return {category = .Denied}}
	if result.written < 0 || result.written > len(out) || result.intent != command.approval.id {
		return {category = .Unknown, intent = command.approval.id}
	}
	return result
}

@(private)
collect_execute :: proc(command: Command, raw: string, adapter: ^Collect_Adapter, out: []u8, backing: mem.Allocator) -> (int, soc.Outcome) {
	cmd := command
	if len(out) < 128 || adapter == nil || adapter.admit == nil || cmd.id != .collect || cmd.reader_account != "" ||
	   !auth.valid_name(cmd.account) || cmd.primary != spec.operation_right(.collect) ||
	   spec.validate(.collect, cmd.operands) != .Extended {return 0, {category = .Invalid}}
	mode := cmd.operands.local.mode.(spec.Collect_Input_Mode)
	effect := spec.needs_approval(&cmd.operands)
	#partial switch cmd.verb {
	case .Read: if effect || cmd.approval != {} {return 0, {category = .Denied}}
	case .Plan: if !effect || cmd.approval != {} {return 0, {category = .Denied}}
	case .Apply: if !effect || cmd.approval.id == {} || cmd.approval.confirm == {} {return 0, {category = .Denied}}
	case: return 0, {category = .Invalid}
	}
	rights, valid := spec.rights_for(&cmd.operands)
	if !valid || int(rights.count) != len(cmd.related) {return 0, {category = .Denied}}
	for right in rights.related[:rights.count] {
		if !slice.contains(cmd.related, Related_Right{right, cmd.account}) {return 0, {category = .Denied}}
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	switch source in cmd.operands.local.source {
	case spec.Inline_Local_Input:
		if string(source) != raw {return 0, {category = .Invalid}}
	case spec.File_Ref:
		// The host verifies descriptor identity and exact file grant in admit.
		if source.length != u64(len(raw)) || collect_hash(raw) != source.sha256 {return 0, {category = .Denied}}
	case nil: return 0, {category = .Invalid}
	}
	input, ok := collect_input(raw, a)
	if !ok || input.mode != mode {return 0, {category = .Invalid}}
	now: tr.Instant
	if !mode.empty_lookup {
		if adapter.now == nil || adapter.read == nil || effect && adapter.commit == nil {return 0, {category = .Denied}}
		now = adapter.now(adapter.user)
		if now.nanos >= 1_000_000_000 || now.seconds < -62167219200 || now.seconds >= 253402300800 {
			return 0, {category = .Invalid}
		}
	}
	author_plan: Collect_Author_Plan
	max_reads := 0
	if mode.mode == .Author {
		if tr.before(now, input.end.instant) {return 0, {category = .Invalid}}
		author_plan, ok = collect_plan_authors(&input, now, a)
		if !ok {return 0, {category = .Invalid}}
		full, grouped := collect_groups(input.handles, a)
		if !grouped {return 0, {category = .Invalid}}
		max_reads = 1 + max(len(full), len(author_plan.regular))*(input.max_pages+int(input.fresh)) + len(author_plan.sampled)
	} else if !mode.empty_lookup {max_reads = 2}
	needs := Collect_Needs{
		rights = rights, scope = input.scope, expected_account = input.account, expected_handle = input.expected,
		max_reads = max_reads, lookup_prefix = input.ids[:min(len(input.ids), input.maximum)],
		author_handles = input.handles, author_cache = mode.user_cache, usage_cache = mode.usage_cache,
		input_digest = collect_hash(raw), now = now,
	}
	if adapter.stop != nil && adapter.stop(adapter.user) {return 0, {category = .Unsent}}
	binding, admitted := adapter.admit(adapter.user, &cmd, needs, out, a)
	if admitted.written < 0 || admitted.written > len(out) {return 0, {category = .Invalid}}
	if admitted.category != .Complete || cmd.verb == .Plan {return admitted.written, admitted}
	if cmd.verb == .Apply && admitted.intent != cmd.approval.id {return 0, {category = .Denied}}
	if !mode.empty_lookup && (!spec.digits(binding.subject, 19) || binding.generation == {} ||
	   (input.account != "" && input.account != binding.subject) ||
	   (cmd.target != "" && cmd.target != binding.subject)) {return 0, {category = .Denied}}
	turn := Collect_Turn{adapter = adapter, input = &input, a = a, binding = binding, max_reads = max_reads}
	turn.records.allocator = a
	// The payload is staged before an author delta can be made durable.
	payload := buffer_start(min(len(out), COLLECT_OUTPUT_LIMIT), a)
	put(&payload, `{"ok":true,"data":`)
	category := soc.Category.Invalid if payload.failed else .Complete
	if category == .Complete && mode.mode == .Author && !collect_prepare_windows(&turn, &author_plan) {category = .Invalid}
	if category == .Complete && !mode.empty_lookup {category = collect_owner(&turn, backing)}
	if category == .Complete {
		if mode.mode == .Lookup {category = collect_lookup(&turn, &payload, backing)}
		else {category = collect_authors(&turn, &author_plan, &payload, backing)}
	}
	// Reserve both possible suffixes before calling the durable cache adapter.
	cache_reserve :: 128
	failure := buffer_start(min(len(out), COLLECT_OUTPUT_LIMIT), a)
	put(&failure, `{"ok":false,"data":{`)
	failure_size := len(buffer_text(&failure))+cache_reserve
	failure_ready := !failure.failed && failure_size <= failure.limit &&
	                 strings.builder_grow(&failure.builder, failure_size) == nil
	if category == .Complete {
		put(&payload, `,"context":`)
		put(&payload, input.context_json)
		put(&payload, ",")
		size := len(buffer_text(&payload))+cache_reserve
		if payload.failed || size > payload.limit || strings.builder_grow(&payload.builder, size) != nil {
			category = .Invalid
		}
	}
	cache := collect_cache_status(&turn, now, category == .Complete)
	if (cache.author == .Persisted || cache.usage == .Persisted) &&
	   (!cache.receipt.durable || cache.receipt.intent != admitted.intent) {
		if cache.author == .Persisted {cache.author = .Uncertain}
		if cache.usage == .Persisted {cache.usage = .Uncertain}
		cache.receipt = {intent = admitted.intent, category = .Unknown}
	}
	cache_uncertain := cache.author == .Uncertain || cache.usage == .Uncertain || cache.receipt.category == .Unknown
	if category == .Complete {
		if cache_uncertain {
			category = .Unknown
		} else if cache.author == .Stale || cache.usage == .Stale || cache.author == .Failed || cache.usage == .Failed {
			category = .Partial
		}
	} else {
		payload = failure
		if cache_uncertain {category = .Unknown}
		if !failure_ready {
			outcome := cache.receipt
			if outcome.intent == {} {outcome.intent = admitted.intent}
			outcome.category, outcome.written = category, 0
			return 0, outcome
		}
	}
	if collect_stopped(&turn) && !cache.receipt.durable && category != .Unknown {
		return 0, {category = .Unsent, intent = admitted.intent}
	}
	put(&payload, `"cacheStatus":{"author":`)
	quoted(&payload, collect_cache_text(cache.author))
	put(&payload, `,"usage":`)
	quoted(&payload, collect_cache_text(cache.usage))
	put(&payload, "}}}")
	if payload.failed {return 0, {category = .Invalid, intent = admitted.intent}}
	length := copy(out, buffer_text(&payload))
	outcome := cache.receipt
	if outcome.intent == {} {outcome.intent = admitted.intent}
	outcome.category, outcome.written = category, length
	return length, outcome
}

@(private)
collect_owner :: proc(turn: ^Collect_Turn, backing: mem.Allocator) -> soc.Category {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, backing, backing)
	defer mem.dynamic_arena_destroy(&scratch)
	report, category := collect_read(turn, {kind = .account_me}, mem.dynamic_arena_allocator(&scratch))
	collect_record(turn, .account_me, &report, category, false)
	if category != .Complete {return category}
	if report.account_id != turn.binding.subject ||
	   !collect_handle(report.handle) || !collect_equal_handle(report.handle, turn.input.expected) {return .Denied}
	return .Complete
}
