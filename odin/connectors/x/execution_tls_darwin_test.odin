#+test
package x

import "core:crypto/cert_store"
import "core:encoding/hex"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import auth "../auth"
import sa "../socialauth"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
execution_tls :: proc(t: ^testing.T, use: proc(^testing.T, ^Execution_Test, File_Root, mem.Allocator)) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	raw_port, found := os.lookup_env_alloc("NOKO_X_EXECUTION_TLS_PORT", a)
	port, numeric := strconv.parse_u64(raw_port, 10)
	if !testing.expect(t, found && numeric && port > 0 && port <= u64(max(u16))) {return}
	path, pinned := os.lookup_env_alloc("NOKO_X_EXECUTION_TLS_CA", a)
	if !testing.expect(t, pinned && path != "") {return}
	cert, read := os.read_entire_file(path, a)
	if !testing.expect(t, read == nil) {return}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if !testing.expect(t, cert_store.append_pem(&roots, cert) == nil) {return}

	input := Execution_TLS_Input{use, &roots, u16(port)}
	context.user_ptr = &input
	// This callback and its TLS inputs are borrowed only by the foreground test.
	digest_test_dir(t, a, proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		context_data := (^Execution_TLS_Input)(context.user_ptr)
		f: Execution_Test
		defer mem.zero_explicit(&f.key, size_of(f.key))
		if !testing.expect(t, execution_test_setup(&f, root, a)) {return}
		defer auth.close(&f.store)
		grants := [1]transport.Test_Grant{{host = "api.x.com", address = {127, 0, 0, 1}, port = context_data.port}}
		f.dns_guard.grants, f.dns_guard.roots = grants[:], context_data.roots
		context_data.use(t, &f, root, a)
		testing.expect_value(t, f.resolutions, 0)
	})
}

@(private)
Execution_TLS_Input :: struct {
	use: proc(^testing.T, ^Execution_Test, File_Root, mem.Allocator),
	roots: ^cert_store.Store,
	port: u16,
}

@(private)
execution_repost :: proc(t: ^testing.T, f: ^Execution_Test, _: File_Root, a: mem.Allocator) {
	rights := []sa.Right{
		right_of(.bookmark_post), right_of(.create_post), right_of(.follow_list), right_of(.follow_user),
		right_of(.like_post), right_of(.mute_user), right_of(.pin_list), right_of(.remove_bookmark),
		right_of(.repost_post), right_of(.unfollow_list), right_of(.unfollow_user), right_of(.unlike_post),
		right_of(.unmute_user), right_of(.unpin_list), right_of(.unrepost_post),
	}
	if !testing.expect(t, execution_test_login(f, "writer", "9", .X_Writer, rights, {"", "42"}) &&
	   execution_test_login(f, "other", "9", .X_Writer, rights, {"", "42"}) &&
	   execution_test_login(f, "reader", "9", .X_Reader, {right_of(.account_me)}, {""}, 2000) &&
	   execution_test_login(f, "wrongreader", "19", .X_Reader, {right_of(.account_me)}, {""})) {return}

	argv := []string{"repost_post", "--account", "writer", "--grant", "repost_post", "--reader-account",
		"reader", "--reader-grant", "account_me", "--arguments", `{"postId":"42"}`, "--select", "reposted", "--plan"}
	plan, parsed := parse(argv, a)
	if !testing.expect(t, parsed) {return}
	out: [4096]u8
	wrong_reader := plan
	wrong_reader.reader_account = "wrongreader"
	code, denied := execute(&f.env, wrong_reader, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied && f.writes == 0)
	approval, issued := integration_test_approval(t, &f.env, plan, a)
	if !testing.expect(t, issued && f.writes == 1) {return}
	apply := plan
	apply.verb, apply.approval = .Apply, approval
	wrong := apply
	wrong.approval.confirm[0] ~= 1
	code, denied = execute(&f.env, wrong, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied && f.writes == 1)

	f.auth_now = 2000
	code, denied = execute(&f.env, apply, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied && f.writes == 1)
	f.auth_now = 1000

	applied: soc.Outcome
	code, applied = execute(&f.env, apply, out[:], a)
	if !testing.expect(t, code == 0 && applied.category == .Complete && applied.confirmed == 1 &&
	   applied.phase == 1 && applied.durable && applied.written > 0 && f.writes == 3) {return}
	line, delimiter, selected := strings.partition(string(out[:applied.written]), "\n")
	if !testing.expect(t, delimiter == "\n" && selected == "{\"reposted\":true}\n") {return}
	receipt, err := strings.clone(string(out[:len(line)+1]), a)
	if !testing.expect(t, err == nil) {return}
	encoded, encoded_ok := hex.encode(approval.id[:], a)
	if !testing.expect(t, encoded_ok == nil) {return}
	status, valid := parse({"repost_post", "--account", "writer", "--grant", "repost_post",
		"--status", string(encoded[:])}, a)
	if !testing.expect(t, valid) {return}
	// Expire the reader and the approval. The writer has its own active grant.
	f.auth_now, f.now = 2000, 1301
	reopened: soc.Outcome
	code, reopened = execute(&f.env, status, out[:], a)
	testing.expect(t, code == 0 && reopened.category == .Complete && reopened.durable &&
		reopened.confirmed == applied.confirmed && reopened.evidence == applied.evidence &&
		reopened.correlation == applied.correlation && reopened.phase == applied.phase &&
		string(out[:reopened.written]) == receipt && f.writes == 3)

	f.env.effects.authorize = proc(user: rawptr, request: soc.Authorization) -> bool {
		if request.point != .Status {return true}
		f := (^Execution_Test)(user)
		f.status_checks += 1
		return f.status_checks == 1
	}
	code, denied = execute(&f.env, status, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied && f.status_checks == 2 && f.writes == 3)
	f.env.effects.authorize = nil

	f.auth_now = 1000
	code, reopened = execute(&f.env, apply, out[:], a)
	testing.expect(t, code == 0 && reopened.category == .Complete && reopened.durable &&
		reopened.confirmed == 1 && string(out[:reopened.written]) == receipt && f.writes == 3)
	wrong_status := status
	wrong_status.account = "other"
	code, denied = execute(&f.env, wrong_status, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied)
	wrong_status = status
	wrong_status.id, wrong_status.primary = .create_post, spec.operation_right(.create_post)
	code, denied = execute(&f.env, wrong_status, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied && f.writes == 3)
	_, supplied_confirmation := parse({"repost_post", "--account", "writer", "--grant", "repost_post",
		"--status", string(encoded[:]), "--confirm", "anything"}, a)
	testing.expect(t, !supplied_confirmation)

	execution_other_actor_rows(t, f, a)
}

@(private)
execution_other_actor_rows :: proc(t: ^testing.T, f: ^Execution_Test, a: mem.Allocator) {
	out: [4096]u8
	for row in ([?]struct {op: spec.ID, args, field: string, enabled: bool}{
		{.unrepost_post, `{"postId":"42"}`, "reposted", false},
		{.bookmark_post, `{"postId":"42"}`, "bookmarked", true},
		{.remove_bookmark, `{"postId":"42"}`, "bookmarked", false},
		{.like_post, `{"postId":"42"}`, "liked", true},
		{.unlike_post, `{"postId":"42"}`, "liked", false},
		{.follow_user, `{"targetUserId":"42"}`, "following", true},
		{.unfollow_user, `{"targetUserId":"42"}`, "following", false},
		{.mute_user, `{"targetUserId":"42"}`, "muting", true},
		{.unmute_user, `{"targetUserId":"42"}`, "muting", false},
		{.follow_list, `{"listId":"42"}`, "following", true},
		{.unfollow_list, `{"listId":"42"}`, "following", false},
		{.pin_list, `{"listId":"42"}`, "pinned", true},
		{.unpin_list, `{"listId":"42"}`, "pinned", false},
	}) {
		name := spec.get(row.op).name
		planned, parsed := parse({name, "--account", "writer", "--grant", name, "--reader-account",
			"reader", "--reader-grant", "account_me", "--arguments", row.args, "--select", row.field, "--plan"}, a)
		if !testing.expect(t, parsed) {return}
		before := f.writes
		approval, issued := integration_test_approval(t, &f.env, planned, a)
		if !testing.expect(t, issued && f.writes == before + 1) {return}
		apply := planned
		apply.verb, apply.approval = .Apply, approval
		code, applied := execute(&f.env, apply, out[:], a)
		if !testing.expect(t, code == 0 && applied.category == .Complete && applied.confirmed == 1 &&
		   applied.durable && f.writes == before + 3) {return}
		line, delimiter, selected := strings.partition(string(out[:applied.written]), "\n")
		projection, decoded := decode_input_json(selected, a)
		flag, present := member_kind(projection, row.field, .Bool)
		testing.expect(t, delimiter == "\n" && decoded && present && flag.flag == row.enabled && len(projection.keys) == 1)
		receipt, err := strings.clone(string(out[:len(line)+1]), a)
		if !testing.expect(t, err == nil) {return}
		reopened: soc.Outcome
		code, reopened = execute(&f.env, execution_status(planned, approval.id), out[:], a)
		testing.expect(t, code == 0 && reopened.category == .Complete && reopened.durable &&
			reopened.confirmed == 1 && string(out[:reopened.written]) == receipt)
		code, reopened = execute(&f.env, apply, out[:], a)
		testing.expect(t, code == 0 && reopened.category == .Complete && reopened.durable &&
			reopened.confirmed == 1 && string(out[:reopened.written]) == receipt && f.writes == before + 3)
	}
}

@(private)
execution_durability :: proc(t: ^testing.T, f: ^Execution_Test, _: File_Root, a: mem.Allocator) {
	if !testing.expect(t, execution_test_login(f, "writer", "9", .X_Writer, {right_of(.create_post)}, {""})) {return}
	for row in ([?]struct {correlation: string, cut: Maybe(soc.Fault), initial, reopened: soc.Category, initial_durable, reopened_durable: bool}{
		{"expiry", nil, .Complete, .Complete, true, true},
		{"lost-reply", nil, .Unknown, .Unknown, true, true},
		{"receipt-cut", soc.Fault.Before_Receipt, .Unknown, .Unknown, false, false},
		{"synced-receipt", soc.Fault.After_Receipt, .Unknown, .Complete, false, true},
	}) {
		plan, parsed := execution_create_plan(t, row.correlation, a)
		if !parsed {return}
		f.now, f.fault = 1000, row.cut
		approval, issued := integration_test_approval(t, &f.env, plan, a)
		if !testing.expect(t, issued) {return}
		apply := plan
		apply.verb, apply.approval = .Apply, approval
		if row.correlation == "expiry" {f.contender = apply}
		f.now = 1299
		out: [4096]u8
		before := f.writes
		code, result := execute(&f.env, apply, out[:], a)
		testing.expect(t, code == exit_code(row.initial) && result.category == row.initial &&
			result.confirmed == u32(row.initial == .Complete) && result.durable == row.initial_durable && f.writes == before + 1)
		if row.initial == .Complete {
			_, _, selected := strings.partition(string(out[:result.written]), "\n")
			testing.expect(t, result.durable && selected == "{\"id\":\"81\"}\n")
		}
		if row.correlation == "expiry" {
			testing.expect(t, f.contender.verb == .Invalid && f.contender_code == 1 && f.contender_category == .Unknown)
		}
		f.now, f.fault = 1301, nil
		code, result = execute(&f.env, execution_status(plan, approval.id), out[:], a)
		testing.expect(t, code == exit_code(row.reopened) && result.category == row.reopened &&
			result.confirmed == u32(row.reopened == .Complete) &&
			result.durable == row.reopened_durable)
		status_out := result
		code, result = execute(&f.env, apply, out[:], a)
		testing.expect(t, code == exit_code(row.reopened) && result == status_out && f.writes == before + 1)
	}
	plan, parsed := execution_create_plan(t, "saved-receipt", a)
	if !parsed {return}
	f.now = 1000
	preview := soc.Digest{0 = 23}
	launch := soc.Digest{0 = 31}
	approval, issued := integration_test_approval(t, &f.env, plan, a, preview)
	if !testing.expect(t, issued) {return}
	apply := plan
	apply.verb, apply.approval = .Apply, approval
	out: [4096]u8
	before := f.writes
	code, result := execute(&f.env, apply, out[:], a, preview, launch)
	if !testing.expect(t, code == 0 && result.category == .Complete && result.durable && result.confirmed == 1 &&
	   f.writes == before + 1) {return}
	f.now = 1301
	code, result = execute(&f.env, apply, out[:], a, preview, launch)
	testing.expect(t, code == 1 && result.category == .Unknown && result.written == 0 && f.writes == before + 1)
	code, result = execute(&f.env, execution_status(plan, approval.id), out[:], a)
	testing.expect(t, code == 0 && result.category == .Complete && result.durable && result.confirmed == 1 &&
		f.writes == before + 1)
}

@(private)
execution_validate_rules :: proc(t: ^testing.T, f: ^Execution_Test, root: File_Root, a: mem.Allocator) {
	right := spec.secondary_right(.Rules_Validate)
	rights := []sa.Right{{sa.Operation(right.id), right.name}, right_of(.update_stream_rules)}
	if !testing.expect(t, execution_test_login(f, "writer", "9", .X_Writer, rights, {""})) {return}
	argv := []string{"update_stream_rules", "--account", "writer", "--grant", "rules.validate",
		"--arguments", "", "--select", "summary"}
	out: [4096]u8
	entries := execution_journal_entries(t, root, a)
	if !testing.expect(t, entries == 0) {return}
	for row, i in ([?]struct {raw, selected: string, category: soc.Category}{
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true,"deleteAll":true}`,
		 `{"summary":{"created":1,"deleted":3,"invalid":5,"notCreated":2,"notDeleted":4,"valid":6}}`, .Complete},
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true,"deleteAll":false}`, `{"summary":{"created":0,"valid":0}}`, .Complete},
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}`, `{"summary":{}}`, .Complete},
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}`, "", .Partial},
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}`, "", .Partial},
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}`, "", .Partial},
	}) {
		argv[6] = row.raw
		invocation, ok := cli_parse(argv, nil, a)
		if !testing.expect(t, ok && invocation.command.primary == right && invocation.command.verb == .Read) {return}
		cmd := invocation.command
		if i == 0 {
			for extras in ([?][]string{{"--plan"}, {"--apply", "bad", "--confirm", "bad"},
				{"--confirm", "bad"}, {"--status", "bad"}, {"--correlation", "bad"},
				{"--related-grant", "update_stream_rules@writer"}}) {
				args: [16]string
				n := copy(args[:], argv)
				n += copy(args[n:], extras)
				_, valid := cli_parse(args[:n], nil, a)
				testing.expect(t, !valid)
			}
			for swapped in ([?]spec.Right{{}, spec.operation_right(.update_stream_rules)}) {
				bad := cmd
				bad.primary = swapped
				code, result := execute(&f.env, bad, out[:], a)
				testing.expect(t, code == 2 && result.category == .Invalid && f.writes == 0)
			}
		}
		preview: soc.Digest
		if i == 1 {
			// Match the saved host's connector binding and execution inputs.
			preview = {0 = 23}
			binding, bound := bind_workflow(&f.env, cmd, preview, {}, true, a)
			if !testing.expect(t, bound && binding != {} && f.writes == i) {return}
		}
		code, result := execute(&f.env, cmd, out[:], a, preview)
		testing.expect(t, code == exit_code(row.category) && result.category == row.category &&
			result.confirmed == 0 && result.phase == 0 && !result.durable && result.intent == {} &&
			string(out[:result.written]) == row.selected && f.writes == i + 1)
	}
	testing.expect_value(t, execution_journal_entries(t, root, a), entries)
	for row in ([?][2]string{
		{`{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":false}`, "dry-false"},
		{`{"addJSON":"[{\"value\":\"synthetic\"}]"}`, "dry-absent"},
	}) {
		argv[6] = row[0]
		_, wrong := cli_parse(argv, nil, a)
		testing.expect(t, !wrong)
		argv[4] = "update_stream_rules"
		args: [12]string
		n := copy(args[:], argv)
		n += copy(args[n:], {"--plan", "--correlation", row[1]})
		live, parsed := cli_parse(args[:n], nil, a)
		if !testing.expect(t, parsed && live.command.verb == .Plan) {return}
		writes := f.writes
		approval, issued := integration_test_approval(t, &f.env, live.command, a)
		if !testing.expect(t, issued && f.writes == writes) {return}
		apply := live.command
		apply.verb, apply.approval = .Apply, approval
		code, current := execute(&f.env, apply, out[:], a)
		testing.expect(t, code == 0 && current.category == .Complete && current.durable &&
			current.confirmed == 1 && f.writes == writes + 1)
		line, _, _ := strings.partition(string(out[:current.written]), "\n")
		receipt, err := strings.clone(string(out[:len(line)+1]), a)
		if !testing.expect(t, err == nil) {return}
		code, current = execute(&f.env, execution_status(live.command, approval.id), out[:], a)
		testing.expect(t, code == 0 && current.category == .Complete && current.confirmed == 1 && current.durable &&
			string(out[:current.written]) == receipt && f.writes == writes + 1)
		argv[4] = "rules.validate"
	}
}

@(private)
execution_posts_controls :: proc(t: ^testing.T, f: ^Execution_Test, root: File_Root, a: mem.Allocator) {
	cmd, ok := parse({"posts", "--account", "reader", "--grant", "posts", "--arguments",
		`{"ids":["42","43"]}`, "--select", "id"}, a)
	if !testing.expect(t, ok) {return}
	target :: "sha256:5b0a9e9ab6b109b945b33062ff14859156b257b381dba952c0a27fea51581d53"
	if !testing.expect(t, execution_test_login(f, "reader", "9", .X_Reader, {right_of(.posts)}, {target})) {return}
	out: [4096]u8
	for row, i in ([?]struct {category: soc.Category, pages: u32, rows: string, count: string, complete: bool}{
		{.Complete, 1, `[{"id":"42"},{"id":"43"}]`, "2", true},
		{.Partial, 1, `[{"id":"42"}]`, "1", false},
		{.Partial, 0, "", "", false},
		{.Partial, 0, "", "", false},
	}) {
		code, result := execute(&f.env, cmd, out[:], a)
		testing.expect(t, code == exit_code(row.category) && result.category == row.category &&
			result.confirmed == row.pages && !result.durable && f.writes == i + 1)
		if row.pages == 0 {
			testing.expect_value(t, result.written, 0)
			continue
		}
		doc, decoded := decode_input_json(string(out[:result.written]), a)
		if !testing.expect(t, decoded) {return}
		items, listed := member_kind(doc, "posts", .Array)
		page, paged := member_kind(doc, "pageInfo", .Object)
		count, counted := member_kind(page, "resultCount", .Number)
		complete, flagged := member_kind(doc, "complete", .Bool)
		testing.expect(t, listed && paged && counted && flagged && count.text == row.count && complete.flag == row.complete)
		n := 2 if row.complete else 1
		if !testing.expect_value(t, len(items.items), n) {return}
		for post, j in items.items {
			id, present := member_kind(post, "id", .String)
			testing.expect(t, present && len(post.keys) == 1 && id.text == ("42" if j == 0 else "43"))
		}
		testing.expect(t, strings.contains(string(out[:result.written]), row.rows))
	}
	testing.expect_value(t, execution_journal_entries(t, root, a), 0)
}

when #config(NOKO_X_EXECUTION_TLS_TEST, false) {
	@(test)
	x_execution_tls_repost_reopens_without_actor :: proc(t: ^testing.T) {execution_tls(t, execution_repost)}

	@(test)
	x_execution_tls_contender_and_durable_reopen :: proc(t: ^testing.T) {execution_tls(t, execution_durability)}

	@(test)
	x_execution_tls_validation_reports_zero_phases :: proc(t: ^testing.T) {execution_tls(t, execution_validate_rules)}

	@(test)
	x_execution_tls_flat_posts_coverage_controls :: proc(t: ^testing.T) {execution_tls(t, execution_posts_controls)}
}
