#+test
package x

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../auth"
import journal "../intentstore"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import "spec"

@(private)
integration_test_live :: proc(_: rawptr) -> bool {return true}

@(private)
integration_test_now :: proc(_: rawptr) -> i64 {return 1_767_355_200}

@(private)
integration_test_env :: proc(dir: posix.FD, key: ^soc.Digest = nil) -> Environment {
	return {effects = {dir = dir, key = key, wall_seconds = integration_test_now, live = integration_test_live,
		deadline = time.tick_add(time.tick_now(), 30*time.Second)}}
}

@(private)
integration_test_login :: proc(env: ^sa.Env, store: ^auth.Store, effects: ^Environment,
                                  right: spec.Right, targets, roots: []string, limits: sa.Limits) -> bool {
	token, made := secret.make_secret("synthetic-x-integration")
	if !made {return false}
	defer secret.destroy(&token)
	env^ = {owner = "local", store = store, catalog = account_catalog, scopes_allow = account_scopes_allow,
		now = integration_test_now, gate = {live = integration_test_live, active = integration_test_live,
			deadline = effects.effects.deadline},
		provider = {verify = proc(_: rawptr, identity: sa.Identity, kind: sa.Credential_Kind,
		                          value: secret.Secret, expires: i64) -> bool {
			return identity.subject == "9" && identity.client == "x-offline-fixture" && kind == .Bearer &&
			       secret.expose(value) == "synthetic-x-integration" && expires > integration_test_now(nil)
		}}}
	scopes :: "tweet.read tweet.write users.read"
	expiry := integration_test_now(nil) + 3600
	policy := sa.Policy{version = 1, profile = .X_Writer, origin = .X, credential = .Bearer,
		account = "writer", owner = "local", issuer = "https://api.x.com", subject = "9",
		client = "x-offline-fixture", scopes = scopes, rights = {{sa.Operation(right.id), right.name}},
		targets = targets, roots = roots, limits = limits}
	_, status := sa.login(env, policy, {subject = "9", scopes = scopes, client_id = "x-offline-fixture",
		access = token, expires_at = expiry}, {})
	if status != .Ok {return false}
	effects.account, effects.origin, effects.credential = env, .X, .Bearer
	return true
}

@(private)
integration_test_approval :: proc(t: ^testing.T, env: ^Environment, cmd: Command, a: mem.Allocator,
                                     preview: soc.Digest = {}) -> (soc.Approval, bool) {
	out: [2048]u8
	code, planned := execute(env, cmd, out[:], a, preview)
	if !testing.expect(t, code == 0 && planned.category == .Complete && planned.confirmed == 0 && planned.durable && planned.written > 0) {
		return {}, false
	}
	line, _, _ := strings.partition(string(out[:planned.written]), "\n")
	doc, valid := decode_input_json(line, a)
	if !testing.expect(t, valid) {return {}, false}
	id, aok := member_kind(doc, "intent", .String)
	confirm, bok := member_kind(doc, "confirm", .String)
	if !testing.expect(t, aok && bok) {return {}, false}
	return workflow_approval(id.text, confirm.text)
}

@(private)
integration_expect_status_line :: proc(t: ^testing.T, out: []u8, result: soc.Outcome,
                                       expected, name: string, a: mem.Allocator) {
	if !testing.expect_value(t, result.written, len(expected)) {return}
	raw := string(out[:result.written])
	if !testing.expect_value(t, raw, expected) {return}
	doc, valid := decode_input_json(raw, a)
	if !testing.expect(t, valid && doc.kind == .Object && len(doc.keys) == 2) {return}
	category, has_category := member_kind(doc, "category", .String)
	durable, has_durable := member_kind(doc, "durable", .Bool)
	testing.expect(t, has_category && category.text == name && has_durable && durable.flag == result.durable)
}

@(test)
x_integration_local_dispatch_requires_owner_policy :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		env := integration_test_env(root.root)
		raw := `{"operation":"no-digest-output","upstream":[{"output":{"payload":{"persisted":true,"maxFetchedPostId":"42"}}}]}`
		invocation, parsed := cli_parse({"digest", "--account", "offline", "--grant", "digest", "--select", "payload",
			"--related-grant", "digest.no-digest-output@offline"}, transmute([]u8)raw, a)
		if !testing.expect(t, parsed) {return}
		out: [4096]u8
		code, result := execute(&env, invocation.command, out[:], a)
		testing.expect(t, code == 2 && result.category == .Denied && result.written == 0)
		policy := `{"version":"1","rights":["digest","digest.no-digest-output","collect"],"inputBytes":4096,"outputBytes":4096,"seconds":30}`
		if !testing.expect(t, journal.create_once(root.root, "x-local-offline.json", transmute([]u8)policy) == .Durable) {return}
		code, result = execute(&env, invocation.command, out[:], a)
		testing.expect(t, code == 0 && result.category == .Complete && result.written > 0)
		text := string(out[:result.written])
		testing.expect(t, strings.contains(text, `"maxFetchedPostId":"42"`) && strings.contains(text, `"status":"no_digest"`))
		forged := invocation.command
		forged.related = []Related_Right{{spec.secondary_right(.Digest_Read_State), "offline"}}
		code, result = execute(&env, forged, out[:], a)
		testing.expect(t, code == 2 && result.written == 0)
		input := `{"options":{"mode":"lookup","expectedAccount":"9","expectedHandle":"owner","ids":[]},"context":{"tag":"offline"}}`
		collection, checked := cli_parse({"collect", "--account", "offline", "--grant", "collect", "--select", "payload"},
			transmute([]u8)input, a)
		if !testing.expect(t, checked) {return}
		code, result = execute(&env, collection.command, out[:], a)
		testing.expect(t, code == 0 && result.category == .Complete && strings.contains(string(out[:result.written]), `"tag":"offline"`))
	})
}

@(test)
x_integration_digest_invalid_clock_cannot_plan_persistence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		path, joined := strings.concatenate({root.path, "/cursor.json"}, a)
		if !testing.expect(t, joined == nil) {return}
		policy, encoded := strings.concatenate({
			`{"version":"1","rights":["digest","digest.persist-state"],"root":"`, root.path,
			`","stateFile":"cursor.json","fileBytes":4096,"inputBytes":4096,"outputBytes":4096,"seconds":30}`}, a)
		if !testing.expect(t, encoded == nil &&
			journal.create_once(root.root, "x-local-offline.json", transmute([]u8)policy) == .Durable) {return}
		key: soc.Digest
		defer mem.zero_explicit(&key, size_of(key))
		if !testing.expect(t, open_key(root.root, true, &key)) {return}
		env := integration_test_env(root.root, &key)
		cmd, parsed := digest_test_command(.Persist_State, `{"operation":"persist-state","nowIso":"bad-date"}`, path, a)
		if !testing.expect(t, parsed) {return}
		out: [2048]u8
		code, result := execute(&env, cmd, out[:], a)
		testing.expect(t, code == 2 && result.category == .Invalid && result.intent == {} &&
			result.written == 0 && !result.durable)

		cmd.origin, cmd.credential = .X, .Bearer
		code, result = execute(&env, cmd, out[:], a)
		testing.expect(t, code == 2 && result.category == .Denied && result.written == 0)
		stat: posix.stat_t
		testing.expect(t, posix.fstatat(root.root, "cursor.json", &stat, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT)
	})
}

@(test)
x_integration_digest_status_reports_unsent_and_durable_receipt :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		path, joined := strings.concatenate({root.path, "/cursor.json"}, a)
		if !testing.expect(t, joined == nil) {return}
		policy, encoded := strings.concatenate({
			`{"version":"1","rights":["digest","digest.persist-state"],"root":"`, root.path,
			`","stateFile":"cursor.json","fileBytes":4096,"inputBytes":4096,"outputBytes":4096,"seconds":30}`}, a)
		if !testing.expect(t, encoded == nil &&
			journal.create_once(root.root, "x-local-offline.json", transmute([]u8)policy) == .Durable) {return}
		key: soc.Digest
		defer mem.zero_explicit(&key, size_of(key))
		if !testing.expect(t, open_key(root.root, true, &key)) {return}
		env := integration_test_env(root.root, &key)
		replacements := 0
		// lifetime: execute borrows the counter through the foreground call.
		env.effects.user = &replacements
		env.digest_fault = proc(user: rawptr, cut: Digest_Cut) -> bool {
			if cut == .After_Replace {(cast(^int)user)^ += 1}
			return false
		}
		cmd, parsed := digest_test_command(.Persist_State, DIGEST_TEST_FIRST, path, a)
		if !testing.expect(t, parsed) {return}
		approval, valid := integration_test_approval(t, &env, cmd, a)
		if !valid {return}
		status := Command{id = .digest, verb = .Status, account = cmd.account, primary = cmd.primary,
			related = cmd.related, read_grants = cmd.read_grants, approval = {id = approval.id},
			origin = .Invalid, credential = .Invalid}
		out: [512]u8
		code, result := execute(&env, status, out[:511], a)
		testing.expect(t, code == 2 && result.category == .Invalid && result.written == 0)
		code, result = execute(&env, status, out[:], a)
		testing.expect(t, code == 1 && result.category == .Unsent && !result.durable &&
			result.intent == approval.id && result.evidence == {})
		integration_expect_status_line(t, out[:], result, "{\"category\":\"Unsent\",\"durable\":false}\n", "Unsent", a)
		testing.expect_value(t, replacements, 0)

		cmd.verb, cmd.approval = .Apply, approval
		applied: [4096]u8
		apply_code, receipt := execute(&env, cmd, applied[:], a)
		if !testing.expect(t, apply_code == 0 && receipt.category == .Complete && receipt.durable &&
			receipt.intent == approval.id && receipt.evidence != {} && receipt.written > 0) {return}
		testing.expect_value(t, replacements, 1)
		wrong := status
		wrong.read_grants = nil
		code, result = execute(&env, wrong, out[:], a)
		testing.expect(t, code == 2 && result.category == .Denied && result.written == 0)
		for _ in 0..<2 {
			code, result = execute(&env, status, out[:], a)
			testing.expect(t, code == 0 && result.category == .Complete && result.durable &&
				result.phase == 1 && result.confirmed == 1 &&
				result.intent == approval.id && result.evidence == receipt.evidence)
			integration_expect_status_line(t, out[:], result, "{\"category\":\"Complete\",\"durable\":true}\n", "Complete", a)
		}
		testing.expect_value(t, replacements, 1)
	})
}

@(test)
x_integration_rules_authorizes_only_validation_wire :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		doc, err := strings.concatenate({root.path, "/credentials"}, a)
		if !testing.expect(t, err == nil) {return}
		store, opened := auth.open(doc, true)
		if !testing.expect(t, opened == .Ok) {return}
		defer auth.close(&store)
		env := integration_test_env(root.root)
		accounts: sa.Env
		if !testing.expect(t, integration_test_login(&accounts, &store, &env, spec.secondary_right(.Rules_Validate),
			{""}, {""}, {request_bytes = spec.MAX_DOCUMENT, response_bytes = WRITER_REPLY_BYTES, requests = 1, seconds = 30})) {
			return
		}
		expected := struct {attempts: int, exact: bool}{}
		env.effects.user = &expected
		env.effects.authorize = proc(user: rawptr, request: soc.Authorization) -> bool {
			if request.http_authority == "" {return true}
			state := cast(^struct {attempts: int, exact: bool})user
			state.attempts += 1
			state.exact = request.access.operation == 76 && request.point == .Read && request.intent == {} &&
				request.http_authority == "api.x.com" && request.method == .POST &&
				request.http_target == "/2/tweets/search/stream/rules?dry_run=true&delete_all=true"
			// The fixture observes the production wire admission before any dial.
			return false
		}
		args := []string{"update_stream_rules", "--account", "writer", "--grant", "rules.validate", "--arguments",
			`{"addJSON":"[{\"value\":\"fixture\"}]","dryRun":true,"deleteAll":true}`, "--select", "summary"}
		cmd, parsed := parse(args, a)
		if !testing.expect(t, parsed) {return}
		out: [2048]u8
		_, denied := execute(&env, cmd, out[:], a)
		testing.expect(t, denied.written == 0 && expected.attempts == 1 && expected.exact)
		cmd.primary = spec.operation_right(.update_stream_rules)
		code, wrong := execute(&env, cmd, out[:], a)
		testing.expect(t, code == 2 && wrong.category == .Invalid && expected.attempts == 1)
	})
}

@(private)
INTEGRATION_IMAGE :: [97]u8{0 = 137, 1 = 80, 2 = 78, 3 = 71}

@(private)
integration_test_multipart_plan :: proc(t: ^testing.T, a: mem.Allocator, root: File_Root,
                                       check: proc(^testing.T, mem.Allocator, File_Root, ^Environment, Command)) {
	doc, joined := strings.concatenate({root.path, "/credentials"}, a)
	if !testing.expect(t, joined == nil) {return}
	store, opened := auth.open(doc, true)
	if !testing.expect(t, opened == .Ok) {return}
	defer auth.close(&store)
	path, err := strings.concatenate({root.path, "/synthetic.png"}, a)
	if !testing.expect(t, err == nil) {return}
	fixture := INTEGRATION_IMAGE
	if !testing.expect(t, journal.create_once(root.root, "synthetic.png", fixture[:]) == .Durable) {return}
	key: soc.Digest
	defer mem.zero_explicit(&key, size_of(key))
	if !testing.expect(t, open_key(root.root, true, &key)) {return}
	env := integration_test_env(root.root, &key)
	accounts: sa.Env
	if !testing.expect(t, integration_test_login(&accounts, &store, &env, spec.operation_right(.upload_media),
		{""}, {"", root.path}, {request_bytes = 8192, file_bytes = 4096, response_bytes = WRITER_REPLY_BYTES,
			requests = 1, seconds = 30})) {return}
	args, assembled := strings.concatenate({`{"filePath":"`, path, `","mediaCategory":"tweet_image","additionalOwners":[]}`}, a)
	if !testing.expect(t, assembled == nil) {return}
	cmd, parsed := parse({"upload_media", "--account", "writer", "--grant", "upload_media", "--arguments", args,
		"--select", "ok,id", "--read-grant", path, "--plan"}, a)
	if !testing.expect(t, parsed) {return}
	approval, valid := integration_test_approval(t, &env, cmd, a)
	if !valid {return}
	cmd.verb, cmd.approval = .Apply, approval
	check(t, a, root, &env, cmd)
}

@(test)
x_integration_multipart_snapshot_and_claim_fence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		integration_test_multipart_plan(t, a, root, proc(t: ^testing.T, a: mem.Allocator, _: File_Root, env: ^Environment, cmd: Command) {
			probe: Writer_Offline_Probe
			env.effects.user = &probe
			defer env.effects.user = nil
			env.effects.authorize = proc(user: rawptr, req: soc.Authorization) -> bool {
				if req.http_authority == "" {return true}
				p := cast(^Writer_Offline_Probe)user
				p.wire_checks += 1
				p.exact = req.method == .POST && req.http_authority == "api.x.com" &&
					req.http_target == "/2/media/upload" && req.file_path == "synthetic.png" && req.wire != {}
				return p.exact
			}
			env.effects.fault = proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
				if point != .Before_Wire {return true}
				if ordinal == 1 {(cast(^Writer_Offline_Probe)user).stopped += 1}
				return false
			}
			out: [2048]u8
			code, outcome := execute(env, cmd, out[:], a)
			testing.expect(t, code == 1 && outcome.category == .Unknown && probe.exact && probe.stopped == 1)
			code, outcome = execute(env, cmd, out[:], a)
			testing.expect(t, code == 1 && outcome.category == .Unknown && probe.wire_checks == 1 && probe.stopped == 1)
		})
	})
}

@(test)
x_integration_multipart_rejects_same_bytes_at_replaced_file :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		integration_test_multipart_plan(t, a, root, proc(t: ^testing.T, a: mem.Allocator, root: File_Root, env: ^Environment, cmd: Command) {
			fixture := INTEGRATION_IMAGE
			if !testing.expect(t, journal.create_once(root.root, "replacement.png", fixture[:]) == .Durable) {return}
			if !testing.expect(t, posix.renameat(root.root, "replacement.png", root.root, "synthetic.png") == .OK) {return}
			// Reach the approved file read, then fail the authenticated plan
			// comparison before consuming approval or approaching the wire.
			probe: struct {inspected, attempted: bool}
			env.effects.user = &probe
			defer env.effects.user = nil
			env.effects.authorize = proc(user: rawptr, req: soc.Authorization) -> bool {
				p := cast(^struct {inspected, attempted: bool})user
				if req.point == .Read && req.file_path != "" && req.file_path[0] == '/' {
					p.inspected = true
				}
				return req.http_authority == ""
			}
			env.effects.fault = proc(user: rawptr, point: soc.Fault, _: u32) -> bool {
				if point == .Before_Consume {(cast(^struct {inspected, attempted: bool})user).attempted = true}
				return false
			}
			out: [2048]u8
			code, outcome := execute(env, cmd, out[:], a)
			testing.expect(t, code == 2 && outcome.category == .Denied && !outcome.durable)
			testing.expect(t, probe.inspected && !probe.attempted)
		})
	})
}

@(test)
x_integration_compatibility_entry_points_reject_surplus_authority :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	args := []string{"graphql", "query", `mutation { decision: hideReply(postId:"42", hidden:false) { accepted: ok } }`,
		"--account", "writer", "--grant", "hide_reply", "--plan", "--retry", "4", "--pretty"}
	lowered, valid := cli_parse(args, nil, a)
	if !testing.expect(t, valid && lowered.command.id == .hide_reply && lowered.pretty) {return}
	testing.expect_value(t, lowered.command.operands.projection.root_alias, "decision")
	testing.expect_value(t, lowered.command.operands.projection.fields[0].alias, "accepted")
	args[6] = "delete_post"
	_, wrong := cli_parse(args, nil, a)
	_, no_grant := cli_input_limit({"sdk-query", "--account", "reader"})
	_, old_token := cli_parse({"stream", "sample", "--account", "reader", "--grant", "stream.sample",
		"--token=synthetic"}, nil, a)
	_, raw_chat := parse({"send_encrypted_chat_message", "--account", "writer", "--grant", "send_encrypted_chat_message",
		"--arguments", `{"id":"c1","messageId":"m1","encodedMessageCreateEvent":"YQ=="}`, "--select", "ok", "--plan"}, a)
	testing.expect(t, !wrong && !no_grant && !old_token && !raw_chat)
}

@(test)
x_integration_empty_collection_cache_approval_stays_local :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		path, joined := strings.concatenate({root.path, "/author.json"}, a)
		if !testing.expect(t, joined == nil) {return}
		policy, encoded := strings.concatenate({
			`{"version":"1","rights":["collect","cache.author.read","cache.author.write"],"authorCache":"`, path,
			`","inputBytes":4096,"outputBytes":4096,"seconds":30}`}, a)
		if !testing.expect(t, encoded == nil) {return}
		if !testing.expect(t, journal.create_once(root.root, "x-local-offline.json", transmute([]u8)policy) == .Durable) {return}
		key: soc.Digest
		defer mem.zero_explicit(&key, size_of(key))
		if !testing.expect(t, open_key(root.root, true, &key)) {return}
		env := integration_test_env(root.root, &key)
		env.origin, env.credential = .X, .Bearer
		source := `{"options":{"mode":"lookup","expectedAccount":"9","expectedHandle":"owner","ids":[]},"userCache":true}`
		cmd, parsed := parse_input({"collect", "--account", "offline", "--grant", "collect", "--select", "payload",
			"--related-grant", "cache.author.read@offline", "--related-grant", "cache.author.write@offline",
			"--read-grant", path, "--create-grant", path, "--plan"}, transmute([]u8)source, a)
		if !testing.expect(t, parsed) {return}
		approval, valid := integration_test_approval(t, &env, cmd, a)
		if !valid {return}
		status := Command{id = .collect, verb = .Status, account = cmd.account, primary = cmd.primary,
			related = cmd.related, read_grants = cmd.read_grants, approval = {id = approval.id},
			origin = .X, credential = .Bearer}
		out: [4096]u8
		code, result := execute(&env, status, out[:511], a)
		testing.expect(t, code == 2 && result.category == .Invalid && result.written == 0)
		code, result = execute(&env, status, out[:512], a)
		testing.expect(t, code == 1 && result.category == .Unsent && !result.durable &&
			result.intent == approval.id && result.evidence == {})
		integration_expect_status_line(t, out[:512], result, "{\"category\":\"Unsent\",\"durable\":false}\n", "Unsent", a)

		cmd.verb, cmd.approval = .Apply, approval
		code, result = execute(&env, cmd, out[:], a)
		testing.expect(t, code == 0 && result.durable && result.intent == approval.id)
		testing.expect(t, strings.contains(string(out[:result.written]), `"author":"empty"`))
		evidence := result.evidence
		testing.expect(t, evidence != {})
		stat: posix.stat_t
		testing.expect(t, posix.fstatat(root.root, "author.json", &stat, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT)
		code, result = execute(&env, cmd, out[:], a)
		testing.expect(t, code == 1 && result.category == .Unknown && result.written == 0)
		wrong := status
		wrong.read_grants = nil
		code, result = execute(&env, wrong, out[:512], a)
		testing.expect(t, code == 2 && result.category == .Denied && result.written == 0)
		code, result = execute(&env, status, out[:512], a)
		testing.expect(t, code == 0 && result.category == .Complete && result.durable &&
			result.intent == approval.id && result.evidence == evidence)
		integration_expect_status_line(t, out[:512], result, "{\"category\":\"Complete\",\"durable\":true}\n", "Complete", a)
	})
}

@(test)
x_collection_cache_summary_preserves_outcome_at_minimum_buffer :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	out: [128]u8
	for row in ([?]struct{category: soc.Category, durable: bool, expected, name: string}{
		{.Partial, true, "{\"category\":\"Partial\",\"durable\":true}\n", "Partial"},
		{.Unknown, false, "{\"category\":\"Unknown\",\"durable\":false}\n", "Unknown"},
	}) {
		prior := soc.Outcome{category = row.category, durable = row.durable,
			intent = {0 = 1}, evidence = {0 = 2}, phase = 2, confirmed = 1, written = 17}
		short := collection_cache_summary(out[:127], prior)
		testing.expect(t, short == (soc.Outcome{category = .Invalid}))
		result := collection_cache_summary(out[:], prior)
		integration_expect_status_line(t, out[:], result, row.expected, row.name, a)
		prior.written = len(row.expected)
		testing.expect(t, result == prior)
	}
}

@(test)
x_integration_attachment_recovery_reopens_after_file_disappears :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		credentials, joined := strings.concatenate({root.path, "/credentials"}, a)
		if !testing.expect(t, joined == nil) {return}
		store, opened := auth.open(credentials, true)
		if !testing.expect(t, opened == .Ok) {return}
		defer auth.close(&store)
		key: soc.Digest
		defer mem.zero_explicit(&key, size_of(key))
		if !testing.expect(t, open_key(root.root, true, &key)) {return}
		env := integration_test_env(root.root, &key)
		accounts := sa.Env{owner = "local", store = &store, catalog = account_catalog, scopes_allow = account_scopes_allow,
			now = integration_test_now, gate = {live = integration_test_live, active = integration_test_live,
				deadline = env.effects.deadline},
			provider = {verify = proc(_: rawptr, identity: sa.Identity, kind: sa.Credential_Kind,
			                          value: secret.Secret, expires: i64) -> bool {
				return identity.subject == "9" && identity.client == "x-attachment-fixture" && kind == .Bearer &&
				       secret.expose(value) == "synthetic-attachment-account" && expires > integration_test_now(nil)
			}}}
		token, made := secret.make_secret("synthetic-attachment-account")
		if !testing.expect(t, made) {return}
		defer secret.destroy(&token)
		expiry := integration_test_now(nil) + 3600
		writer_scopes :: "tweet.read tweet.write users.read"
		reader_scopes :: "tweet.read users.read"
		writer := sa.Policy{version = 1, profile = .X_Writer, origin = .X, credential = .Bearer,
			account = "writer", owner = "local", issuer = "https://api.x.com", subject = "9", client = "x-attachment-fixture",
			scopes = writer_scopes, rights = {{73, "append_media_upload"}, {18, "create_post"},
				{54, "finalize_media_upload"}, {77, "media.initialize"}, {72, "upload_media"}},
			targets = {""}, roots = {"", root.path},
			limits = {request_bytes = 16384, response_bytes = 8*WRITER_REPLY_BYTES, file_bytes = 4096,
				requests = 8, seconds = 30}}
		reader := sa.Policy{version = 1, profile = .X_Reader, origin = .X, credential = .Bearer,
			account = "reader", owner = "local", issuer = "https://api.x.com", subject = "9", client = "x-attachment-fixture",
			scopes = reader_scopes, rights = {{78, "media.status"}}, targets = {""}, roots = {""},
			limits = {response_bytes = 10*WRITER_REPLY_BYTES, requests = 10, seconds = 30}}
		for policy in ([2]sa.Policy{writer, reader}) {
			_, status := sa.login(&accounts, policy, {subject = "9", scopes = policy.scopes,
				client_id = policy.client, access = token, expires_at = expiry}, {})
			if !testing.expect(t, status == .Ok) {return}
		}
		env.account, env.origin, env.credential = &accounts, .X, .Bearer
		image: [97]u8
		if !testing.expect(t, journal.create_once(root.root, "snapshot.png", image[:]) == .Durable) {return}
		path, err := strings.concatenate({root.path, "/snapshot.png"}, a)
		if !testing.expect(t, err == nil) {return}
		raw, assembled := strings.concatenate({`{"text":"Fixture","attachments":[{"kind":"image","filePath":"`, path, `"}]}`}, a)
		if !testing.expect(t, assembled == nil) {return}
		cmd, parsed := parse({
			"create_post", "--account", "writer", "--grant", "create_post", "--arguments", raw, "--select", "id",
			"--read-grant", path, "--reader-account", "reader", "--reader-grant", "media.status",
			"--related-grant", "media.initialize@writer", "--related-grant", "upload_media@writer",
			"--related-grant", "append_media_upload@writer", "--related-grant", "finalize_media_upload@writer", "--plan",
		}, a)
		if !testing.expect(t, parsed) {return}
		approval, valid := integration_test_approval(t, &env, cmd, a)
		if !valid {return}
		cuts := 0
		env.effects.user = &cuts
		env.effects.fault = proc(user: rawptr, at: soc.Fault, _: u32) -> bool {
			if at != .Before_Wire {return true}
			(cast(^int)user)^ += 1
			return false
		}
		cmd.verb, cmd.approval = .Apply, approval
		out: [2048]u8
		code, claimed := execute(&env, cmd, out[:], a)
		if !testing.expect(t, code == 1 && claimed.category == .Unknown && cuts == 1) {return}
		if !testing.expect(t, posix.unlinkat(root.root, "snapshot.png", {}) == .OK) {return}
		cmd.reconcile, cmd.approval.confirm = true, {}
		reopen_code, recovered := execute(&env, cmd, out[:], a)
		testing.expect(t, reopen_code == 1 && recovered.category == .Unknown && recovered.intent == approval.id && cuts == 1)
	})
}
