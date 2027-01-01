#+test
package x

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:testing"
import "core:time"
import auth "../auth"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
COLLECTION_TEST_OWNER :: "/2/users/me?user.fields=id%2Cname%2Cusername"

@(private)
COLLECTION_TEST_FLAT :: "/2/users/me?user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2Clocation%2Curl%2Cverified%2Cprofile_image_url%2Cpublic_metrics"

@(private)
COLLECTION_TEST_LOOKUP :: `{"version":"1","options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42"]}}`

@(private)
COLLECTION_TEST_AUTHOR :: `{"version":"1","options":{"expectedHandle":"owner","authorHandles":["a"],"earliest":"2026-01-01T00:00:00Z","start":"2026-01-02T00:00:00Z","end":"2026-01-03T00:00:00Z","maxPages":1}}`

@(private)
COLLECTION_TEST_NOW :: 1_767_441_600 // 2026-01-03T12:00:00Z

@(private)
collection_test_login :: proc(f: ^Execution_Test, a: mem.Allocator) -> bool {
	lookup, l := collection_policy_target({"42"}, nil, a)
	author, h := collection_policy_target(nil, {"a"}, a)
	post, p := target_selector(collection_read_command({}, {kind = .posts, ids = {"42"}}), a)
	search, s := target_selector(collection_read_command({}, {kind = .search_posts, query = "from:a", page_size = 25}), a)
	if !l || !h || !p || !s {return false}
	targets := []string{"", lookup, author, post, search}
	slice.sort(targets)
	token, made := secret.make_secret("synthetic-execution-reader")
	if !made {return false}
	defer secret.destroy(&token)
	policy := sa.Policy{version = 1, profile = .X_Reader, origin = .X, credential = .Bearer,
		account = "xr", owner = "local", issuer = "https://api.x.com", subject = "9",
		client = "execution-fixture", scopes = "tweet.read users.read",
		rights = {right_of(.account_me), right_of(.collect), right_of(.posts), right_of(.search_posts)},
		targets = targets, roots = {""}, limits = {response_bytes = spec.MAX_JSON_BYTES, requests = 2, seconds = 30}}
	prior, observed := sa.observe(&f.accounts, .X_Reader, policy.account)
	defer auth.summary_destroy(&prior)
	if observed != .Ok && observed != .Absent {return false}
	_, status := sa.login(&f.accounts, policy, {subject = policy.subject, client_id = policy.client,
		scopes = policy.scopes, access = token, expires_at = 4000}, {prior.state, prior.generation, prior.login})
	return status == .Ok
}

@(private)
collection_test_admit :: proc(t: ^testing.T, turn: ^Collect_Invocation, f: ^Execution_Test,
                               author: bool, a: mem.Allocator) -> (Collect_Binding, bool) {
	argv := COLLECT_AUTHOR_ARGS if author else COLLECT_LOOKUP_ARGS
	raw := COLLECTION_TEST_AUTHOR if author else COLLECTION_TEST_LOOKUP
	command, parsed := parse_input(argv, transmute([]u8)raw, a)
	if !testing.expect(t, parsed) {return {}, false}
	turn.env, turn.command, turn.raw, turn.allocator = &f.env, command, raw, a
	for &cache in turn.caches {cache.file.root.root, cache.lock = -1, -1}
	operands := command.operands
	rights, checked := spec.rights_for(&operands)
	if !testing.expect(t, checked) {return {}, false}
	needs := Collect_Needs{rights = rights, max_reads = 2, now = {seconds = f.now}}
	if author {needs.author_handles = {"a"}} else {needs.lookup_prefix = {"42"}}
	binding, outcome := collection_admit(turn, &command, needs, nil, a)
	return binding, testing.expect_value(t, outcome.category, soc.Category.Complete)
}

@(test)
x_collection_owner_prepares_exact_seal_and_fails_closed :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		f: Execution_Test
		if !testing.expect(t, execution_test_setup(&f, root, a)) {return}
		defer auth.close(&f.store)
		f.now = COLLECTION_TEST_NOW
		if !testing.expect(t, collection_test_login(&f, a)) {return}
		for author in ([?]bool{false, true}) {
			turn: Collect_Invocation
			defer sa.binding_destroy(&turn.owner)
			defer sa.binding_destroy(&turn.primary)
			binding, admitted := collection_test_admit(t, &turn, &f, author, a)
			if !admitted {return}
			request := Collect_Read_Request{kind = .account_me}
			command := collection_read_command(turn.command, request)
			op: Operation
			defer operation_close(&op)
			if !testing.expect_value(t, reader_init(&op, &f.env, command, a), soc.Category.Complete) {return}
			if !testing.expect(t, reader_take_lease(&op)) {return}
			budget := Reader_Budget{1, 2048}
			if !testing.expect_value(t, reader_prepare_wire(&op, &budget, "", .Ordinary), soc.Category.Complete) {return}
			flat, flat_seal := op.wire, op.seal
			testing.expect_value(t, flat.target, COLLECTION_TEST_FLAT)
			if !testing.expect_value(t, reader_prepare_wire(&op, &budget, "", .Collection_Owner), soc.Category.Complete) {return}
			state := Reader_Exchange{op = &op}
			wire, built := reader_exchange_build(&state, "", a)
			testing.expect(t, built && wire.method == .GET && wire.authority == "api.x.com" &&
				wire.target == COLLECTION_TEST_OWNER && len(wire.body) == 0 && wire.file == nil && wire.limits == flat.limits &&
				wire.limits.body == 2048 && wire.limits.error_body == 2048)
			credential, attached := wire.credential.?
			testing.expect(t, attached && credential.host == wire.authority)
			seal, sealed := soc.wire_digest(&wire)
			testing.expect(t, sealed && seal == op.seal && seal != flat_seal)
			_, follow := reader_exchange_build(&state, "unexpected", a)
			testing.expect(t, !follow)

			for stray in ([?]Collect_Read_Request{
				{kind = .account_me, ids = {"42"}}, {kind = .account_me, query = "from:a"},
				{kind = .account_me, start_time = "start"}, {kind = .account_me, end_time = "end"},
				{kind = .account_me, since_id = "42"}, {kind = .account_me, next_token = "token"},
				{kind = .account_me, page_size = 25}, {kind = .account_me, projection = {root_alias = "self"}},
				{kind = .account_me, projection = {fields = {{field = "id"}}}}, {kind = .following_timeline},
			}) {
				report, category := collection_read(&turn, binding, stray, a)
				testing.expect(t, category == .Invalid && report.attempts == 0)
			}

			for invalid in ([?]enum {Operation, Operand, Right, Binding, Selection, Extended, History}{
				.Operation, .Operand, .Right, .Binding, .Selection, .Extended, .History,
			}) {
				history := ""
				op.command = command
				switch invalid {
				case .Operation: op.command.id = .posts
				case .Operand: op.command.operands.id = .posts
				case .Right: op.command.primary = spec.operation_right(.posts)
				case .Binding: op.main.need.grant = right_of(.posts)
				case .Selection: op.command.operands.select_fields.fields[0] = "name"
				case .Extended:
					op.command.operands.select_fields = {}
					op.command.operands.projection = {fields = {{field = "id"}}}
				case .History: history = "unexpected"
				}
				testing.expect_value(t, reader_prepare_wire(&op, &budget, history, .Collection_Owner), soc.Category.Invalid)
				testing.expect_value(t, op.seal, seal)
				op.main.need.grant = right_of(.account_me)
			}
			op.command = command
			op.allocator = mem.nil_allocator()
			allocation, allocation_status := read_one_for(&op, &budget, a, "", spec.MAX_CURSOR_BYTES, .Collection_Owner)
			testing.expect(t, allocation_status == .Invalid && allocation.usage.requests == 0 && budget.requests == 1)
			op.allocator = a

			// Fail lease custody after authorizing the bound Read. One revalidation
			// has two live checks, before and after acquiring its temporary lease.
			lease_checks := 0
			f.accounts.gate.ctx = &lease_checks
			f.accounts.gate.live = proc(user: rawptr) -> bool {
				checks := (^int)(user)
				checks^ += 1
				return checks^ <= 2
			}
			sa.lease_destroy(&op.main_lease)
			report, category := read_one_for(&op, &budget, a, "", spec.MAX_CURSOR_BYTES, .Collection_Owner)
			testing.expect(t, category == .Denied && report.usage.requests == 0 && lease_checks == 3)
			f.accounts.gate.ctx, f.accounts.gate.live = nil, integration_test_live

			stale := binding
			stale.generation[0] ~= 1
			report_stale, stale_status := collection_read(&turn, stale, request, a)
			testing.expect(t, stale_status == .Denied && report_stale.attempts == 0)

			turn.budget = {0, spec.MAX_JSON_BYTES}
			empty, exhaustion := collection_read(&turn, binding, request, a)
			testing.expect(t, exhaustion == .Partial && empty.attempts == 0)
			turn.budget = {1, 0}
			empty, exhaustion = collection_read(&turn, binding, request, a)
			testing.expect(t, exhaustion == .Partial && empty.attempts == 0)
			turn.budget = {1, spec.MAX_JSON_BYTES}

			deadline := f.env.effects.deadline
			f.env.effects.deadline = time.tick_now()
			expired, expired_status := collection_read(&turn, binding, request, a)
			testing.expect(t, expired_status == .Denied && expired.attempts == 0)
			f.env.effects.deadline = deadline
			cancel: transport.Cancel
			transport.cancel(&cancel)
			f.env.effects.cancel = &cancel
			cancelled, cancelled_status := collection_read(&turn, binding, request, a)
			testing.expect(t, cancelled_status == .Denied && cancelled.attempts == 0)
			f.env.effects.cancel = nil

			missing := turn.command
			missing.related = nil
			out: [4096]u8
			code, denied := execute(&f.env, missing, out[:], a)
			testing.expect(t, code == 2 && denied.category == .Denied && denied.written == 0)
			testing.expect(t, f.resolutions == 0 && f.writes == 0)
		}
	})
}

@(private)
collection_owner_tls :: proc(t: ^testing.T, f: ^Execution_Test, _: File_Root, a: mem.Allocator) {
	f.now = COLLECTION_TEST_NOW
	if !testing.expect(t, collection_test_login(f, a)) {return}
	out: [8192]u8
	for author in ([?]bool{false, true}) {
		argv := COLLECT_AUTHOR_ARGS if author else COLLECT_LOOKUP_ARGS
		raw := COLLECTION_TEST_AUTHOR if author else COLLECTION_TEST_LOOKUP
		command, parsed := parse_input(argv, transmute([]u8)raw, a)
		if !testing.expect(t, parsed) {return}
		before := f.writes
		code, result := execute(&f.env, command, out[:], a)
		if !testing.expect(t, code == 0 && result.category == .Complete && !result.durable &&
			result.written > 0 && f.writes == before + 2) {return}
		doc, valid := decode_input_json(string(out[:result.written]), a)
		payload, has_payload := member_kind(doc, "data", .Object)
		failures, has_failures := member_kind(payload, "failures", .Array)
		testing.expect(t, valid && has_payload && has_failures && len(failures.items) == 0)
		collect_fixture_id(t, payload, "posts", 0, "42")
		if author {
			checkpoint, _ := member_kind(payload, "checkpoint", .Object)
			testing.expect_value(t, collect_str(checkpoint, "account_id"), "9")
			testing.expect_value(t, collect_str(checkpoint, "expected_handle"), "owner")
		} else {
			testing.expect_value(t, collect_str(payload, "accountId"), "9")
		}
	}

	// Match the exact received byte count even when decoding or publication fails.
	// Real collection admission and reader effects are used throughout.
	for fixture in ([?]struct {body: string, category: soc.Category, revoke: bool}{
		{`{"data":{"id":"9","username":"other"}}`, .Denied, false},
		{`{"data":`, .Partial, false},
		{`{"errors":[{"title":"partial"}]}`, .Partial, false},
		{`{"data":{"id":"8","username":"Owner"}}`, .Denied, false},
		{`{"data":{"id":"9","username":"Owner"}}`, .Denied, true},
	}) {
		turn: Collect_Invocation
		defer sa.binding_destroy(&turn.owner)
		defer sa.binding_destroy(&turn.primary)
		command, parsed := parse_input(COLLECT_LOOKUP_ARGS, transmute([]u8)string(COLLECTION_TEST_LOOKUP), a)
		if !testing.expect(t, parsed) {return}
		turn.env, turn.command, turn.raw, turn.allocator = &f.env, command, COLLECTION_TEST_LOOKUP, a
		for &cache in turn.caches {cache.file.root.root, cache.lock = -1, -1}
		if fixture.revoke {
			f.env.effects.authorize = proc(_: rawptr, requirement: soc.Authorization) -> bool {
				return requirement.point != .Publish
			}
		}
		adapter := Collect_Adapter{user = &turn, admit = collection_admit, read = collection_read,
			now = collection_now, wait = collection_wait, stop = collection_stop}
		before := f.writes
		code, result := collect_run(command, turn.raw, &adapter, out[:], a)
		f.env.effects.authorize = nil
		testing.expect(t, code != 0 && result.category != .Complete && !result.durable && f.writes == before + 1)
		testing.expect(t, code == exit_code(fixture.category) && result.category == fixture.category)
		testing.expect(t, turn.budget.requests == 1 &&
			turn.budget.bytes == u64(spec.MAX_JSON_BYTES - len(fixture.body)))
		if !testing.expect(t, result.written > 0) {return}
		doc, valid := decode_input_json(string(out[:result.written]), a)
		flag, has_flag := member_kind(doc, "ok", .Bool)
		body, has_body := member_kind(doc, "data", .Object)
		testing.expect(t, valid && has_flag && !flag.flag && has_body &&
			len(body.keys) == 1 && body.keys[0] == "cacheStatus")
	}

	parent, parsed := parse_input(COLLECT_LOOKUP_ARGS, transmute([]u8)string(COLLECTION_TEST_LOOKUP), a)
	if !testing.expect(t, parsed) {return}
	const_body :: `{"data":{"id":"9","username":"Owner"},"includes":{"users":[{"id":"7","username":"a"}]}}`
	command := collection_read_command(parent, {kind = .account_me})
	budget := Reader_Budget{2, spec.MAX_JSON_BYTES}
	before := f.writes
	report, status := reader_collection_owner(&f.env, command, &budget, a)
	testing.expect(t, status == .Complete && report.usage.requests == 1 &&
		report.usage.response_bytes == len(const_body) && f.writes == before + 1 &&
		budget.requests == 1 && budget.bytes == spec.MAX_JSON_BYTES - len(const_body))
	observed, adapted := collection_read_report(.account_me, &report, status, a, {true, true})
	testing.expect(t, adapted == .Complete && observed.account_id == "9" && observed.handle == "Owner" &&
		observed.attempts == 1 && observed.usage_observation != "" && observed.author_delta == "")
}

when #config(NOKO_X_EXECUTION_TLS_TEST, false) {
	@(test)
	x_collection_owner_tls_real_turns :: proc(t: ^testing.T) {execution_tls(t, collection_owner_tls)}
}

@(private)
collection_owner_usage_only :: proc(t: ^testing.T, report: Read_Report, body_bytes: u64) {
	testing.expect_value(t, report.usage, Reader_Usage{1, body_bytes})
	testing.expect(t, report.data.kind == .Null && report.meta.kind == .Null && report.includes.kind == .Null &&
		len(report.rows) == 0 && len(report.errors) == 0 && len(report.author_delta) == 0 &&
		report.next == "" && !report.partial && !report.provider_failure && report.retry_after_seconds == nil)
}

@(private)
collection_owner_failure_output :: proc(t: ^testing.T, result: soc.Outcome, out: []u8, a: mem.Allocator) {
	if !testing.expect(t, result.written > 0 && result.written <= len(out)) {return}
	doc, valid := decode_input_json(string(out[:result.written]), a)
	flag, has_flag := member_kind(doc, "ok", .Bool)
	body, has_body := member_kind(doc, "data", .Object)
	testing.expect(t, valid && has_flag && !flag.flag && has_body &&
		len(body.keys) == 1 && body.keys[0] == "cacheStatus")
}

@(private)
collection_owner_revoke :: proc(f: ^Execution_Test) -> bool {
	current, status := sa.observe(&f.accounts, .X_Reader, "xr")
	defer auth.summary_destroy(&current)
	binding := auth.Policy_Binding{current.subject, current.policy, current.login, current.generation}
	return status == .Ok && current.state == .Active &&
		sa.logout(&f.accounts, .X_Reader, "xr", binding) == .Ok
}

@(test)
x_collection_owner_decode_distinguishes_missing_copy_from_empty_body :: proc(t: ^testing.T) {
	operands := spec.Operands{id = .account_me}
	report, status := reader_decode_report(&operands, "9", `{"data":{"id":"9","username":"Owner"}}`,
		mem.nil_allocator(), purpose = .Collection_Owner)
	testing.expect_value(t, status, soc.Category.Unsent)
	testing.expect(t, report.data.kind == .Null && report.usage == {} && !report.partial && !report.provider_failure)

	report, status = reader_decode_report(&operands, "9", "", mem.nil_allocator(), purpose = .Collection_Owner)
	testing.expect_value(t, status, soc.Category.Partial)
	testing.expect(t, report.data.kind == .Null && report.usage == {} && !report.partial && !report.provider_failure)
}

@(private)
Owner_Copy_Fault :: struct {
	backing: mem.Allocator,
	body_bytes, refusals: int,
}

@(private)
owner_copy_fault_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                  old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	fault := (^Owner_Copy_Fault)(data)
	// Match the byte-aligned response copy. Arena backing allocations use a higher alignment.
	if mode == .Alloc && size == fault.body_bytes && alignment == align_of(u8) {
		fault.refusals += 1
		return nil, .Out_Of_Memory
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
collection_owner_copy_refusal_tls :: proc(t: ^testing.T, f: ^Execution_Test, command: Command,
                                         body_bytes: int, a: mem.Allocator) {
	fault := Owner_Copy_Fault{backing = a, body_bytes = body_bytes}
	f.env.effects.authorize = proc(user: rawptr, requirement: soc.Authorization) -> bool {
		if requirement.point == .Publish {(^Execution_Test)(user).status_checks += 1}
		return true
	}
	f.status_checks = 0
	before := f.writes
	budget := Reader_Budget{2, spec.MAX_JSON_BYTES}
	report, status := reader_read(&f.env, command, &budget, {owner_copy_fault_allocate, &fault})
	testing.expect_value(t, fault.refusals, 1)
	testing.expect_value(t, status, soc.Category.Unsent)
	testing.expect_value(t, f.writes, before + 1)
	testing.expect_value(t, f.status_checks, 0)
	collection_owner_usage_only(t, report, u64(body_bytes))
	testing.expect_value(t, budget, Reader_Budget{1, u64(spec.MAX_JSON_BYTES - body_bytes)})
}

@(private)
collection_owner_subject_tls :: proc(t: ^testing.T, f: ^Execution_Test, _: File_Root, a: mem.Allocator) {
	f.now = COLLECTION_TEST_NOW
	if !testing.expect(t, collection_test_login(f, a)) {return}
	sdk, sdk_ok := reader_parse({"sdk-query", "--account", "xr", "--grant", "account_me"},
		transmute([]u8)string(`{"version":"1","operation":"accountMe","selection":["id"],"providerFailure":"output"}`), a)
	lookup, lookup_ok := parse_input(COLLECT_LOOKUP_ARGS, transmute([]u8)string(COLLECTION_TEST_LOOKUP), a)
	author, author_ok := parse_input(COLLECT_AUTHOR_ARGS, transmute([]u8)string(COLLECTION_TEST_AUTHOR), a)
	if !testing.expect(t, sdk_ok && lookup_ok && author_ok) {return}

	live_owner :: `{"data":{"id":"9","username":"Owner"}}`
	out: [8192]u8
	for fixture in ([?]struct {
		body: string,
		reader, owner, collection: soc.Category,
		publish, refuse_publish, provider_error: bool,
	}{
		{live_owner, .Complete, .Complete, .Complete, true, false, false},
		{`{"data":{"id":"8","username":"Owner"}}`, .Partial, .Denied, .Denied, false, false, false},
		{`{"data":{"id":"9","username":"other"}}`, .Complete, .Complete, .Denied, true, false, false},
		{`{"data":`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8","id":"9","username":"Owner"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"username":"Owner"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":8,"username":"Owner"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8","username":""}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8","username":8}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"12345678901234567890","username":"Owner"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8x","username":"Owner"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8","username":"Ow.ner"}}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"data":{"id":"8","username":"Owner"},"errors":[{"title":"partial"}]}`, .Partial, .Partial, .Partial, false, false, false},
		{`{"errors":[{"title":"private-provider-detail"}]}`, .Partial, .Partial, .Partial, true, false, true},
		{live_owner, .Denied, .Denied, .Denied, true, true, false},
		{"", .Partial, .Partial, .Partial, false, false, false}, // non-2xx
		{"", .Partial, .Partial, .Partial, false, false, false}, // sent, then disconnected
	}) {
		f.env.effects.authorize = proc(user: rawptr, requirement: soc.Authorization) -> bool {
			if requirement.point == .Publish { (^Execution_Test)(user).status_checks += 1 }
			return true
		}
		if fixture.refuse_publish {
			f.env.effects.authorize = proc(user: rawptr, requirement: soc.Authorization) -> bool {
				if requirement.point != .Publish {return true}
				(^Execution_Test)(user).status_checks += 1
				return false
			}
		}

		before := f.writes
		f.status_checks = 0
		code, result := reader_execute_invocation(&f.env, sdk, out[:], a)
		expected := soc.Category.Complete if fixture.provider_error else fixture.reader
		expected_code := 0 if expected == .Complete else (2 if expected == .Denied else 1)
		testing.expectf(t, result.category == expected && code == expected_code &&
			f.writes == before + 1 && result.phase == 0 && result.confirmed == 0 && !result.durable,
			"SDK response %q: %v/%v", fixture.body, result.category, code)
		expected_publications := 2 if expected == .Complete else int(fixture.publish)
		testing.expect_value(t, f.status_checks, expected_publications)
		if fixture.provider_error {
			doc, valid := decode_input_json(string(out[:result.written]), a)
			failure, _ := member_kind(doc, "providerFailure", .Object)
			usage, _ := member_kind(doc, "usage", .Object)
			attempts, _ := member_kind(usage, "requests", .Number)
			bytes, _ := member_kind(usage, "responseBytes", .Number)
			count, numeric := strconv.parse_u64(bytes.text, 10)
			testing.expect(t, valid && collect_str(failure, "kind") == "provider_error" &&
				attempts.text == "1" && numeric && count == u64(len(fixture.body)))
		} else if expected == .Complete {
			testing.expect_value(t, string(out[:result.written]), `{"data":{"accountMe":{"id":"9"}}}`)
		} else {
			testing.expect_value(t, result.written, 0)
		}

		body_bytes := u64(len(fixture.body))
		remaining := u64(spec.MAX_JSON_BYTES) - body_bytes if body_bytes > 0 else 0
		if fixture.reader != .Complete && !fixture.provider_error {
			before = f.writes
			f.status_checks = 0
			budget := Reader_Budget{2, spec.MAX_JSON_BYTES}
			report, status := reader_read(&f.env, sdk.command, &budget, a)
			testing.expect(t, status == fixture.reader && f.writes == before + 1 &&
				f.status_checks == int(fixture.publish))
			collection_owner_usage_only(t, report, body_bytes)
			testing.expect_value(t, budget, Reader_Budget{1, remaining})
		}

		before = f.writes
		f.status_checks = 0
		budget := Reader_Budget{2, spec.MAX_JSON_BYTES}
		report, status := reader_collection_owner(&f.env, collection_read_command(lookup, {kind = .account_me}), &budget, a)
		testing.expectf(t, status == fixture.owner && f.writes == before + 1 &&
			f.status_checks == int(fixture.publish), "owner exchange response %q: %v", fixture.body, status)
		testing.expect_value(t, report.usage, Reader_Usage{1, body_bytes})
		testing.expect_value(t, budget, Reader_Budget{1, remaining})
		if fixture.owner != .Complete && !fixture.provider_error {
			collection_owner_usage_only(t, report, body_bytes)
			observed, adapted := collection_read_report(.account_me, &report, status, a, {true, true})
			observed_bytes, numeric := strconv.parse_u64(observed.usage_observation, 10)
			testing.expect(t, adapted == fixture.owner && observed.attempts == 1 && observed.author_delta == "" &&
				observed.account_id == "" && observed.handle == "" && len(observed.posts) == 0 &&
				numeric && observed_bytes == body_bytes)
		}

		for command in ([2]Command{lookup, author}) {
			before = f.writes
			f.status_checks = 0
			code, result = execute(&f.env, command, out[:], a)
			page := fixture.collection == .Complete
			expected_collection_code := 0 if page else (2 if fixture.collection == .Denied else 1)
			testing.expectf(t, result.category == fixture.collection && code == expected_collection_code &&
				f.writes == before + 1 + int(page) && result.phase == 0 && result.confirmed == 0 && !result.durable,
				"collection response %q: %v/%v", fixture.body, result.category, code)
			testing.expect_value(t, f.status_checks, int(fixture.publish) + int(page))
			if page {
				doc, valid := decode_input_json(string(out[:result.written]), a)
				payload, found := member_kind(doc, "data", .Object)
				testing.expect(t, valid && found)
				collect_fixture_id(t, payload, "posts", 0, "42")
			} else {
				collection_owner_failure_output(t, result, out[:], a)
			}
		}
	}

	{
		// Refuse the response copy after the real exchange. Local Unsent
		// remains distinct from a malformed body or a foreign subject.
		op: Operation
		defer operation_close(&op)
		command := collection_read_command(lookup, {kind = .account_me})
		if !testing.expect_value(t, reader_init(&op, &f.env, command, a), soc.Category.Complete) {return}
		before := f.writes
		f.status_checks = 0
		budget := Reader_Budget{2, spec.MAX_JSON_BYTES}
		report, status := read_one_for(&op, &budget, mem.nil_allocator(), "", spec.MAX_CURSOR_BYTES, .Collection_Owner)
		testing.expect_value(t, status, soc.Category.Unsent)
		testing.expect_value(t, f.writes, before + 1)
		testing.expect_value(t, f.status_checks, 0)
		collection_owner_usage_only(t, report, len(live_owner))
		testing.expect_value(t, budget, Reader_Budget{1, spec.MAX_JSON_BYTES - len(live_owner)})
	}
	collection_owner_copy_refusal_tls(t, f, sdk.command, len(live_owner), a)

	// Revoke the fixture principal during Publish, after the transport and valid
	// decode. Allow the callback itself so production revalidation decides.
	f.env.effects.authorize = proc(user: rawptr, requirement: soc.Authorization) -> bool {
		if requirement.point == .Publish {
			state := (^Execution_Test)(user)
			if collection_owner_revoke(state) {state.status_checks += 1}
		}
		return true
	}
	f.status_checks = 0
	before := f.writes
	budget := Reader_Budget{2, spec.MAX_JSON_BYTES}
	report, status := reader_read(&f.env, sdk.command, &budget, a)
	testing.expect(t, status == .Denied && f.status_checks == 1 && f.writes == before + 1)
	collection_owner_usage_only(t, report, len(live_owner))
	testing.expect_value(t, budget, Reader_Budget{1, spec.MAX_JSON_BYTES - len(live_owner)})

	for is_author in ([?]bool{false, true}) {
		command := author if is_author else lookup
		if !testing.expect(t, collection_test_login(f, a)) {return}
		turn: Collect_Invocation
		defer sa.binding_destroy(&turn.owner)
		defer sa.binding_destroy(&turn.primary)
		binding, admitted := collection_test_admit(t, &turn, f, is_author, a)
		if !admitted {return}
		f.status_checks = 0
		before = f.writes
		self := Collect_Read_Request{kind = .account_me}
		observed, denied := collection_read(&turn, binding, self, a)
		testing.expect(t, denied == .Denied && observed.attempts == 1 &&
			observed.account_id == "" && observed.handle == "" && observed.author_delta == "" &&
			f.status_checks == 1 && f.writes == before + 1 && collection_stop(&turn))
		testing.expect_value(t, turn.budget, Reader_Budget{1, spec.MAX_JSON_BYTES - len(live_owner)})
		stale, stale_status := collection_read(&turn, binding, self, a)
		testing.expect(t, stale_status == .Denied && stale.attempts == 0 && f.writes == before + 1)

		if !testing.expect(t, collection_test_login(f, a)) {return}
		f.status_checks = 0
		before = f.writes
		code, stopped := execute(&f.env, command, out[:], a)
		testing.expect(t, code == 1 && stopped.category == .Unsent && stopped.phase == 0 &&
			stopped.written == 0 && !stopped.durable && f.status_checks == 1 && f.writes == before + 1)

		// The same revoked principal now fails initial binding in both entry points.
		before = f.writes
		blocked: soc.Outcome
		code, blocked = reader_execute_invocation(&f.env, sdk, out[:], a)
		testing.expect(t, code == 2 && blocked.category == .Denied && blocked.written == 0)
		code, blocked = execute(&f.env, command, out[:], a)
		testing.expect(t, code == 2 && blocked.category == .Denied && blocked.written == 0 && f.writes == before)
	}
}

when #config(NOKO_X_EXECUTION_TLS_TEST, false) {
	@(test)
	x_collection_owner_tls_subject_refusal :: proc(t: ^testing.T) {execution_tls(t, collection_owner_subject_tls)}
}
