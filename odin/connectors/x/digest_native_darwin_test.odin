#+test
package x

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import clock "../../taskreconcile"
import soc "../soceffects"
import "spec"

@(private)
Digest_Test_Host :: struct {
	ctx: Digest_Context,
	key: soc.Digest,
	generation: soc.Digest,
	allowed: spec.Right,
	wall: i64,
	cancelled, forbid: bool,
	publications, replacements: int,
}

@(private)
digest_test_host :: proc(host: ^Digest_Test_Host, dir: posix.FD = -1, root: string = "") {
	now, _ := clock.parse_rfc3339("2026-01-02T12:00:00Z")
	host.key, host.generation, host.wall = {0 = 19}, {0 = 8}, 1000
	host.ctx = {
		user = host, owner = {0 = 7}, generation = host.generation,
		root = {root, dir}, key = &host.key, now = now, settings = {account_username = "@offline"},
		deadline = time.tick_add(time.tick_now(), 30*time.Second),
		live = proc(user: rawptr) -> bool {return !(cast(^Digest_Test_Host)user).cancelled},
		wall_seconds = proc(user: rawptr) -> i64 {return (cast(^Digest_Test_Host)user).wall},
		authorize = proc(user: rawptr, check: Digest_Check) -> bool {
			f := cast(^Digest_Test_Host)user
			if f.forbid || check.generation != f.generation || check.owner != f.ctx.owner ||
			   check.account != "offline" {return false}
			if check.right == spec.operation_right(.digest) {return true}
			if check.right != f.allowed || check.capability != f.ctx.capability {return false}
			if check.point == .Publish && check.verb != .Plan {f.publications += 1}
			if check.point == .Replace {f.replacements += 1}
			return true
		},
	}
}

@(private)
digest_test_command :: proc(action: spec.Digest_Action, raw: string, path: string,
                            a: mem.Allocator) -> (Command, bool) {
	right := spec.digest_action_right(action)
	arg, err := strings.concatenate({right.name, "@offline"}, a)
	if err != nil {return {}, false}
	argv: [14]string
	n := copy(argv[:], []string{"digest", "--account", "offline", "--grant", "digest",
		"--related-grant", arg, "--select", "payload"})
	if path != "" {n += copy(argv[n:], []string{"--read-grant", path})}
	if action == .Persist_State {n += copy(argv[n:], []string{"--create-grant", path, "--plan"})}
	return parse_input(argv[:n], transmute([]u8)raw, a)
}

@(private)
digest_test_context :: proc(f: ^Digest_Test_Host, action: spec.Digest_Action, target: State_Target) {
	f.allowed = spec.digest_action_right(action)
	f.ctx.capability = {right = f.allowed, account = "offline", root = f.ctx.root.path,
		target = target, generation = f.ctx.generation, max_files = 2,
		limits = {request_bytes = spec.MAX_LOCAL_INPUT, response_bytes = spec.MAX_LOCAL_INPUT,
			file_bytes = DIGEST_DATABASE_BYTES, requests = 1, seconds = 30}}
}

@(private)
digest_test_dir :: proc(t: ^testing.T, a: mem.Allocator, use: proc(^testing.T, mem.Allocator, File_Root)) {
	tmp, found := os.lookup_env_alloc("TMPDIR", a)
	if !testing.expect(t, found && strings.starts_with(tmp, "/")) {return}
	path, made := os.make_directory_temp(tmp, "x-digest-*", a)
	if !testing.expect(t, made == nil) {return}
	defer testing.expect(t, os.remove_all(path) == nil)
	name, alloc := strings.clone_to_cstring(path, a)
	if !testing.expect(t, alloc == nil) {return}
	dir := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	if !testing.expect(t, posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	use(t, a, {path, dir})
}

@(private)
digest_test_approval :: proc(t: ^testing.T, f: ^Digest_Test_Host, cmd: Command,
                             raw: string, out: []u8, a: mem.Allocator) -> (soc.Approval, bool) {
	n, result := digest_run(&f.ctx, cmd, raw, {}, out, a)
	if !testing.expect(t, result.category == .Complete && result.durable && n > 0) {return {}, false}
	node, ok := digest_tree(string(out[:n]), a)
	if !testing.expect(t, ok) {return {}, false}
	return workflow_approval(digest_text(node, "intent"), digest_text(node, "confirm"))
}

@(private)
digest_test_status :: proc(f: ^Digest_Test_Host, cmd: Command, a: mem.Allocator) -> soc.Outcome {
	status := cmd
	status.verb, status.operands, status.create_grants = .Status, {}, nil
	status.approval = {id = cmd.approval.id}
	return digest_status(&f.ctx, status, a)
}

@(test)
digest_native_transforms_and_exact_ranks :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	f: Digest_Test_Host
	digest_test_host(&f)
	raw := `{"operation":"normalize-fetched-posts","stepId":"normalize","upstream":[
	 {"output":{"payload":{"sinceId":"8","windowStartIso":"2026-01-02T11:00:00Z",
	 "requestedAt":"2026-01-02T12:00:00Z","maxPosts":5}}},
	 {"output":{"payload":{"xGateway":{"data":{"data":{"followingTimeline":{"posts":[
	  {"id":"9","createdAt":"2026-01-02T12:00:00+01:00"},
	  {"id":"42","createdAt":"2026-01-02T12:00:00Z","author":{"username":"@alice"},"metrics":{"impressionCount":50}},
	  {"id":"00042"},{"id":"43","createdAt":"2026-01-02T12:00:01Z"},{"id":"8"},
	  {"id":"9223372036854775808"}, {"id":"unsorted"},null],"pageInfo":{"endCursor":"next"}}}}}}}}
	]}`
	cmd, parsed := digest_test_command(.Normalize_Fetched_Posts, raw, "", a)
	if !testing.expect(t, parsed) {return}
	f.allowed = spec.digest_action_right(.Normalize_Fetched_Posts)
	out: [8192]u8
	n, result := digest_run(&f.ctx, cmd, raw, {}, out[:], a)
	if !testing.expect(t, result.category == .Complete && n > 0) {return}
	node, decoded := digest_tree(string(out[:n]), a)
	if !testing.expect(t, decoded) {return}
	testing.expect_value(t, digest_text(node, "maxFetchedPostId"), "43")
	testing.expect_value(t, digest_field(node, "fetchedPostCount").text, "7")
	posts := digest_array(node, "selectedPosts")
	if !testing.expect_value(t, len(posts), 5) {return}
	for id, i in ([?]string{"42", "00042", "9", "9223372036854775808", "unsorted"}) {
		testing.expect_value(t, digest_text(posts[i], "id"), id)
	}
	testing.expect_value(t, digest_text(posts[0], "postUrl"), "https://x.com/alice/status/42")
	testing.expect(t, digest_field(digest_field(posts[0], "metrics"), "likeCount").kind == .Null)

	summary := `{"operation":"validate-summary-output","upstream":[
	 {"output":{"payload":{"fetchWindow":{},"maxFetchedPostId":"43","selectedPosts":[
	  {"id":"42","text":"fallback","author":{"username":"alice"},"metrics":{"impressionCount":50}}]}}},
	 {"output":{"payload":{"shouldSendTelegram":false,"discardedCount":2,"topicDigests":[
	  {"topic":"  A    topic ","totalViewCount":50000,"sourcePostIds":["42","42","404"]},
	  {"id":"404"}]}}}]}`
	cmd, parsed = digest_test_command(.Validate_Summary_Output, summary, "", a)
	if !testing.expect(t, parsed) {return}
	f.allowed = spec.digest_action_right(.Validate_Summary_Output)
	n, result = digest_run(&f.ctx, cmd, summary, {}, out[:], a)
	if !testing.expect(t, result.category == .Complete && n > 0) {return}
	node, decoded = digest_tree(string(out[:n]), a)
	testing.expect(t, decoded && digest_flag(node, "shouldSendTelegram"))
	topics := digest_array(node, "topicDigests")
	if !testing.expect_value(t, len(topics), 1) {return}
	testing.expect_value(t, digest_field(topics[0], "totalViewCount").text, "50")
	testing.expect_value(t, digest_text(node, "replyText"),
		"1. A topic (50 views, 1 users)\nfallback\nUsers: @alice https://x.com/alice\nPosts: https://x.com/alice/status/42")
	testing.expect_value(t, digest_field(node, "droppedInvalidTopicDigestCount").text, "1")
	testing.expect_value(t, digest_field(node, "droppedInvalidSourcePostIdCount").text, "1")

	duplicate := `{"operation":"validate-summary-output","upstream":[
	 {"output":{"payload":{"fetchWindow":{},"maxFetchedPostId":"43",
	  "selectedPosts":[{"id":"42"},{"id":"42"}]}}}]}`
	cmd, parsed = digest_test_command(.Validate_Summary_Output, duplicate, "", a)
	if !testing.expect(t, parsed) {return}
	n, result = digest_run(&f.ctx, cmd, duplicate, {}, out[:], a)
	testing.expect(t, n == 0 && result.category == .Invalid)

	fallback := `{"operation":"no-digest-output","upstream":[{"output":{"payload":{"maxFetchedPostId":"9"}}},
	 {"output":{"payload":{"maxFetchedPostId":"43","stateFile":"cursor.json","persisted":true}}}]}`
	cmd, parsed = digest_test_command(.No_Digest_Output, fallback, "", a)
	if !testing.expect(t, parsed) {return}
	_, denied := digest_run(&f.ctx, cmd, fallback, {}, out[:], a)
	testing.expect_value(t, denied.category, soc.Category.Denied)
	f.allowed = spec.digest_action_right(.No_Digest_Output)
	n, result = digest_run(&f.ctx, cmd, fallback, {}, out[:], a)
	if !testing.expect(t, result.category == .Complete && n > 0) {return}
	node, decoded = digest_tree(string(out[:n]), a)
	testing.expect(t, decoded && digest_flag(node, "persisted") && !digest_flag(node, "shouldSendTelegram"))
	testing.expect_value(t, digest_text(node, "status"), "no_digest")

	direct := `{"xGateway":{"data":{"data":{"followingTimeline":{"posts":[
	 {"id":"340282366920938463463374607431768211455"},{"id":"340282366920938463463374607431768211456"}]}}}}}`
	n, decoded = digest_normalize_direct(direct, "2026-01-02T11:00:00Z", "2026-01-02T12:00:00Z", "", 5, out[:], a)
	if !testing.expect(t, decoded) {return}
	node, decoded = digest_tree(string(out[:n]), a)
	testing.expect(t, decoded)
	testing.expect_value(t, digest_text(node, "maxFetchedPostId"), "340282366920938463463374607431768211455")
}

@(private)
DIGEST_TEST_READ :: `{"operation":"read-state","workflowInput":{"accountUsername":"@input"},"nowIso":"2026-01-02T12:00:00Z"}`
@(private)
DIGEST_TEST_FIRST :: `{"operation":"persist-state","upstream":[{"output":{"payload":{"maxFetchedPostId":"42","shouldSendTelegram":true,"replyText":"  ","topicDigests":[{}]}}}]}`
@(private)
DIGEST_TEST_SECOND :: `{"operation":"persist-state","upstream":[{"output":{"payload":{"maxFetchedPostId":"43","shouldSendTelegram":true,"replyText":"digest"}}}]}`

@(test)
digest_native_file_race_and_reopen :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		f: Digest_Test_Host
		digest_test_host(&f, root.root, root.path)
		target := State_File{"x-digest/state.json"}
		backing, _ := strings.concatenate({root.path, "/", target.path}, a)
		out: [8192]u8
		read, parsed := digest_test_command(.Read_State, DIGEST_TEST_READ, backing, a)
		if !testing.expect(t, parsed) {return}
		digest_test_context(&f, .Read_State, target)
		f.ctx.settings.lookback_minutes, f.ctx.settings.max_posts = 60, 1
		n, result := digest_run(&f.ctx, read, DIGEST_TEST_READ, {}, out[:], a)
		if !testing.expect(t, result.category == .Complete && n > 0) {return}
		payload, _ := digest_tree(string(out[:n]), a)
		testing.expect_value(t, digest_text(payload, "sinceId"), "")
		testing.expect_value(t, digest_text(payload, "accountUsernameBare"), "input")
		testing.expect_value(t, digest_text(payload, "windowStartIso"), "2026-01-02T11:00:00Z")
		testing.expect_value(t, digest_field(payload, "maxPosts").text, "5")

		digest_test_context(&f, .Persist_State, target)
		first, first_ok := digest_test_command(.Persist_State, DIGEST_TEST_FIRST, backing, a)
		second, second_ok := digest_test_command(.Persist_State, DIGEST_TEST_SECOND, backing, a)
		if !testing.expect(t, first_ok && second_ok) {return}
		_, short := digest_run(&f.ctx, first, DIGEST_TEST_FIRST, {}, out[:4], a)
		testing.expect_value(t, short.category, soc.Category.Invalid)
		first_approval, approved_a := digest_test_approval(t, &f, first, DIGEST_TEST_FIRST, out[:], a)
		second_approval, approved_b := digest_test_approval(t, &f, second, DIGEST_TEST_SECOND, out[:], a)
		if !testing.expect(t, approved_a && approved_b) {return}
		first.verb, first.approval = .Apply, first_approval
		second.verb, second.approval = .Apply, second_approval
		wrong := first
		wrong.approval.confirm[0] ~= 1
		_, rejected := digest_run(&f.ctx, wrong, DIGEST_TEST_FIRST, {}, out[:], a)
		testing.expect_value(t, rejected.category, soc.Category.Denied)
		n, result = digest_run(&f.ctx, first, DIGEST_TEST_FIRST, {}, out[:], a)
		if !testing.expect(t, result.category == .Complete && result.durable && n > 0) {return}
		payload, _ = digest_tree(string(out[:n]), a)
		testing.expect(t, digest_flag(payload, "persisted") && !digest_flag(digest_field(payload, "when"), "should_send_telegram"))
		_, stale := digest_run(&f.ctx, second, DIGEST_TEST_SECOND, {}, out[:], a)
		testing.expect_value(t, stale.category, soc.Category.Denied)
		_, spent := digest_run(&f.ctx, first, DIGEST_TEST_FIRST, {}, out[:], a)
		testing.expect_value(t, spent.category, soc.Category.Denied)
		receipt := digest_test_status(&f, first, a)
		testing.expect(t, receipt.category == .Complete && receipt.durable && receipt.evidence == result.evidence)
		testing.expect_value(t, f.replacements, 1)
		digest_test_context(&f, .Read_State, target)
		n, result = digest_run(&f.ctx, read, DIGEST_TEST_READ, {}, out[:], a)
		if !testing.expect(t, result.category == .Complete && n > 0) {return}
		payload, _ = digest_tree(string(out[:n]), a)
		testing.expect_value(t, digest_text(payload, "sinceId"), "42")
	})
}

@(test)
digest_native_replay_real_crash_images :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	digest_test_dir(t, a, digest_test_crash)
}

@(private)
Digest_Test_Trace :: struct {
	cut: Digest_Cut,
	actual: [6]bool,
}

@(private)
digest_test_crash :: proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
	for cut in ([?]Digest_Cut{.After_Claim, .After_Stage, .After_Replace, .Before_Directory_Sync, .After_Receipt, .Before_Publish}) {
		f: Digest_Test_Host
		digest_test_host(&f, root.root, root.path)
		file := [1]u8{'a' + u8(cut)}
		path, _ := strings.concatenate({"case-", string(file[:]), ".json"}, a)
		f.ctx.settings.file = path
		target := State_File{path}
		backing, _ := strings.concatenate({root.path, "/", path}, a)
		out: [4096]u8
		digest_test_context(&f, .Persist_State, target)
		cmd, parsed := digest_test_command(.Persist_State, DIGEST_TEST_SECOND, backing, a)
		if !testing.expect(t, parsed) {return}
		approval, approved := digest_test_approval(t, &f, cmd, DIGEST_TEST_SECOND, out[:], a)
		if !testing.expect(t, approved) {return}
		cmd.verb, cmd.approval = .Apply, approval
		trace := Digest_Test_Trace{cut = cut}
		n, interrupted := digest_replay_apply(&f.ctx, cmd, DIGEST_TEST_SECOND, {}, out[:], &trace,
			proc(user: rawptr, at: Digest_Cut) -> bool {
				r := cast(^Digest_Test_Trace)user
				r.actual[at] = true
				return r.cut == at
			}, a)
		if !testing.expect(t, n == 0 && interrupted.category == .Unknown && trace.actual[cut]) {return}
		testing.expect_value(t, f.publications, 0)
		receipt := digest_test_status(&f, cmd, a)
		visible := cut >= .After_Replace
		testing.expect(t, receipt.durable && receipt.category == (.Complete if visible else .Unsent))
		_, spent := digest_run(&f.ctx, cmd, DIGEST_TEST_SECOND, {}, out[:], a)
		testing.expect_value(t, spent.category, soc.Category.Denied)
		testing.expect_value(t, f.replacements, 1 if visible else 0)

		read, read_parsed := digest_test_command(.Read_State, DIGEST_TEST_READ, backing, a)
		if !testing.expect(t, read_parsed) {return}
		digest_test_context(&f, .Read_State, target)
		read_count, reopened := digest_run(&f.ctx, read, DIGEST_TEST_READ, {}, out[:], a)
		if !testing.expect(t, reopened.category == .Complete && read_count > 0) {return}
		payload, _ := digest_tree(string(out[:read_count]), a)
		testing.expect_value(t, digest_text(payload, "sinceId"), "43" if visible else "")
	}
}

@(test)
digest_native_kv_preserves_rows_and_rejects_sidecars :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		f: Digest_Test_Host
		digest_test_host(&f, root.root, root.path)
		f.ctx.settings.backend, f.ctx.settings.scope = "kv", "sentinel"
		target := KV_State{"kv", "x-digest", "sentinel", "digest-state"}
		backing, _ := strings.concatenate({root.path, "/kv/x-digest.sqlite"}, a)
		out: [4096]u8
		digest_test_context(&f, .Persist_State, target)
		first, parsed := digest_test_command(.Persist_State, DIGEST_TEST_FIRST, backing, a)
		if !testing.expect(t, parsed) {return}
		approval, approved := digest_test_approval(t, &f, first, DIGEST_TEST_FIRST, out[:], a)
		if !testing.expect(t, approved) {return}
		first.verb, first.approval = .Apply, approval
		_, seeded := digest_run(&f.ctx, first, DIGEST_TEST_FIRST, {}, out[:], a)
		if !testing.expect(t, seeded.durable && seeded.category == .Complete) {return}

		target.scope, f.ctx.settings.scope = "main", "main"
		digest_test_context(&f, .Persist_State, target)
		second, second_parsed := digest_test_command(.Persist_State, DIGEST_TEST_SECOND, backing, a)
		if !testing.expect(t, second_parsed) {return}
		second_approval, approved_second := digest_test_approval(t, &f, second, DIGEST_TEST_SECOND, out[:], a)
		stale_approval, approved_stale := digest_test_approval(t, &f, second, DIGEST_TEST_SECOND, out[:], a)
		if !testing.expect(t, approved_second && approved_stale) {return}
		second.verb, second.approval = .Apply, second_approval
		trace := Digest_Test_Trace{cut = .Before_Directory_Sync}
		n, uncertain := digest_replay_apply(&f.ctx, second, DIGEST_TEST_SECOND, {}, out[:], &trace,
			proc(user: rawptr, at: Digest_Cut) -> bool {return (cast(^Digest_Test_Trace)user).cut == at}, a)
		testing.expect(t, n == 0 && uncertain.category == .Unknown)

		// A foreign sidecar blocks reading the image and reconciling the
		// committed rename. The fixture removes only its own sidecar.
		path := cstring("kv/x-digest.sqlite-wal")
		sidecar := posix.openat(root.root, path, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, sidecar >= 0) {return}
		testing.expect(t, posix.close(sidecar) == .OK)
		testing.expect_value(t, digest_test_status(&f, second, a).category, soc.Category.Unknown)
		refusal := second
		refusal.verb, refusal.approval = .Plan, {}
		_, unsafe := digest_run(&f.ctx, refusal, DIGEST_TEST_SECOND, {}, out[:], a)
		testing.expect_value(t, unsafe.category, soc.Category.Unsent)
		if !testing.expect(t, posix.unlinkat(root.root, path, {}) == .OK) {return}
		status := digest_test_status(&f, second, a)
		if !testing.expect(t, status.durable && status.category == .Complete) {return}
		stale := second
		stale.approval = stale_approval
		_, stale_result := digest_run(&f.ctx, stale, DIGEST_TEST_SECOND, {}, out[:], a)
		testing.expect_value(t, stale_result.category, soc.Category.Denied)
		testing.expect_value(t, f.replacements, 2)

		read, read_parsed := digest_test_command(.Read_State, DIGEST_TEST_READ, backing, a)
		if !testing.expect(t, read_parsed) {return}
		for scope in ([?]string{"sentinel", "main"}) {
			target.scope, f.ctx.settings.scope = scope, scope
			digest_test_context(&f, .Read_State, target)
			read_count, reopened := digest_run(&f.ctx, read, DIGEST_TEST_READ, {}, out[:], a)
			if !testing.expect(t, reopened.category == .Complete && read_count > 0) {return}
			payload, _ := digest_tree(string(out[:read_count]), a)
			testing.expect_value(t, digest_text(payload, "sinceId"), "42" if scope == "sentinel" else "43")
		}

		// Update the existing row at a different timestamp. Inspect SQLite
		// metadata directly after dispatch to check the stored representation.
		target.scope, f.ctx.settings.scope = "main", "main"
		f.ctx.now.seconds += 60
		digest_test_context(&f, .Persist_State, target)
		revision, parsed_revision := digest_test_command(.Persist_State, DIGEST_TEST_FIRST, backing, a)
		if !testing.expect(t, parsed_revision) {return}
		revision_approval, approved_revision := digest_test_approval(t, &f, revision, DIGEST_TEST_FIRST, out[:], a)
		if !testing.expect(t, approved_revision) {return}
		revision.verb, revision.approval = .Apply, revision_approval
		_, revised := digest_run(&f.ctx, revision, DIGEST_TEST_FIRST, {}, out[:], a)
		if !testing.expect(t, revised.durable && revised.category == .Complete) {return}
		parent, found := digest_parent(root.root, "kv/x-digest.sqlite", false)
		if !testing.expect(t, found == .Found) {return}
		_, image, inspected := digest_read_image(&parent, true, DIGEST_DATABASE_BYTES, a)
		closed := posix.close(parent.fd) == .OK
		if !testing.expect(t, closed && inspected == .Found) {return}
		db := digest_kv_open(image)
		if !testing.expect(t, db != nil) {return}
		defer testing.expect(t, digest_sql_close(db) == 0)
		query: cstring = `SELECT 1 FROM kv_entries WHERE scope='main' AND key='digest-state'
		                  AND typeof(value_json)='blob' AND json_extract(value_json,'$.lastPostId')='42'
		                  AND created_at='2026-01-02T12:00:00Z' AND updated_at='2026-01-02T12:01:00Z'`
		stmt: rawptr
		if !testing.expect(t, digest_sql_prepare(db, query, -1, &stmt, nil) == 0) {return}
		selected := digest_sql_step(stmt)
		finalized := digest_sql_finalize(stmt)
		testing.expect(t, selected == DIGEST_SQL_ROW && finalized == 0)
	})
}

@(private)
Digest_Change :: enum {Cancel, Owner, Old_Image}

@(private)
Digest_Test_Change :: struct {
	change: Digest_Change,
	host: ^Digest_Test_Host,
}

@(test)
digest_native_replay_cancellation_owner_and_old_image :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		for change in ([?]Digest_Change{.Cancel, .Owner, .Old_Image}) {
			f: Digest_Test_Host
			digest_test_host(&f, root.root, root.path)
			name := "cancel.json" if change == .Cancel else "owner.json" if change == .Owner else "old.json"
			f.ctx.settings.file = name
			target := State_File{name}
			backing, _ := strings.concatenate({root.path, "/", name}, a)
			out: [4096]u8
			digest_test_context(&f, .Persist_State, target)
			cmd, parsed := digest_test_command(.Persist_State, DIGEST_TEST_SECOND, backing, a)
			if !testing.expect(t, parsed) {return}
			approval, approved := digest_test_approval(t, &f, cmd, DIGEST_TEST_SECOND, out[:], a)
			if !testing.expect(t, approved) {return}
			cmd.verb, cmd.approval = .Apply, approval
			trace := Digest_Test_Change{change, &f}
			n, reply := digest_replay_apply(&f.ctx, cmd, DIGEST_TEST_SECOND, {}, out[:], &trace,
				proc(user: rawptr, at: Digest_Cut) -> bool {
					r := cast(^Digest_Test_Change)user
					if r.change == .Old_Image {return at == .After_Replace}
					if at != .After_Stage {return false}
					if r.change == .Cancel {r.host.cancelled = true}
					if r.change == .Owner {r.host.generation[0] += 1}
					return false
				}, a)
			testing.expect_value(t, n, 0)
			testing.expect_value(t, f.publications, 0)
			switch change {
			case .Cancel:
				testing.expect(t, reply.durable && reply.category == .Unsent)
				f.cancelled = false
			case .Owner:
				testing.expect(t, reply.durable && reply.category == .Denied)
				testing.expect_value(t, digest_test_status(&f, cmd, a).category, soc.Category.Denied)
				f.generation = f.ctx.generation
			case .Old_Image:
				testing.expect_value(t, reply.category, soc.Category.Unknown)
				// Emulate a lost rename on crash when the prior image
				// did not exist. Reopen still uses the real directory.
				if !testing.expect(t, posix.unlinkat(root.root, "old.json", {}) == .OK) {return}
			}
			receipt := digest_test_status(&f, cmd, a)
			testing.expect(t, receipt.durable && receipt.category == .Unsent)
			_, repeated := digest_run(&f.ctx, cmd, DIGEST_TEST_SECOND, {}, out[:], a)
			testing.expect_value(t, repeated.category, soc.Category.Denied)
		}
	})
}

@(test)
digest_native_empty_corrupt_and_saved_admission :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		f: Digest_Test_Host
		digest_test_host(&f, root.root, root.path)
		f.ctx.settings.file = "cursor.json"
		target := State_File{"cursor.json"}
		backing, _ := strings.concatenate({root.path, "/", target.path}, a)
		digest_test_context(&f, .Persist_State, target)
		out: [4096]u8
		raw := `{"operation":"persist-state"}`
		cmd, parsed := digest_test_command(.Persist_State, raw, backing, a)
		if !testing.expect(t, parsed) {return}
		n, empty := digest_run(&f.ctx, cmd, raw, {}, out[:], a)
		if !testing.expect(t, n > 0 && empty.category == .Complete && !empty.durable && empty.intent == {}) {return}
		data, _ := digest_tree(string(out[:n]), a)
		testing.expect(t, !digest_flag(data, "persisted"))
		info: posix.stat_t
		testing.expect(t, posix.fstatat(root.root, "cursor.json", &info, {.SYMLINK_NOFOLLOW}) != .OK)

		// A corrupt present file cannot be treated as initial state.
		fd := posix.openat(root.root, "cursor.json", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, fd >= 0) {return}
		testing.expect(t, posix.close(fd) == .OK)
		plan, parsed_plan := digest_test_command(.Persist_State, DIGEST_TEST_FIRST, backing, a)
		if !testing.expect(t, parsed_plan) {return}
		_, corrupt := digest_run(&f.ctx, plan, DIGEST_TEST_FIRST, {}, out[:], a)
		testing.expect_value(t, corrupt.category, soc.Category.Unsent)
		if !testing.expect(t, posix.unlinkat(root.root, "cursor.json", {}) == .OK) {return}

		f.ctx.preview = {0 = 80}
		approval, approved := digest_test_approval(t, &f, plan, DIGEST_TEST_FIRST, out[:], a)
		if !testing.expect(t, approved) {return}
		plan.verb, plan.approval = .Apply, approval
		f.ctx.launch = {0 = 81}
		testing.expect(t, digest_workflow_approval(&f.ctx, plan, DIGEST_TEST_FIRST, {}, a))
		_, applied := digest_run(&f.ctx, plan, DIGEST_TEST_FIRST, {}, out[:], a)
		testing.expect(t, applied.category == .Complete && applied.durable)
		testing.expect(t, !digest_workflow_approval(&f.ctx, plan, DIGEST_TEST_FIRST, {}, a))
		f.ctx.launch = {0 = 82}
		testing.expect_value(t, digest_test_status(&f, plan, a).category, soc.Category.Unknown)
		f.ctx.launch = {0 = 81}
		testing.expect_value(t, digest_test_status(&f, plan, a).category, soc.Category.Complete)
	})
}

@(test)
digest_native_pinned_input_rechecks_identity :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		f: Digest_Test_Host
		digest_test_host(&f, root.root, root.path)
		f.allowed = spec.digest_action_right(.No_Digest_Output)
		raw := `{"operation":"no-digest-output"}`
		path, err := strings.concatenate({root.path, "/pinned.json"}, a)
		if !testing.expect(t, err == nil) {return}
		parent := Digest_Parent{fd = root.root}
		stage, created := digest_stage(&parent, raw)
		if !testing.expect(t, created) {return}
		if !testing.expect(t, posix.renameat(root.root, cstring(&stage.name[0]), root.root, "pinned.json") == .OK) {return}
		id, measured := soc.file_identity(root.root, "pinned.json")
		if !testing.expect(t, measured) {return}
		cmd, parsed := digest_test_command(.No_Digest_Output, raw, "", a)
		if !testing.expect(t, parsed) {return}
		cmd.operands.local.source = spec.File_Ref{path, u64(len(raw)), digest_sha(raw)}
		rights := [1]string{path}
		pin := Digest_Pin{root, id}
		out: [4096]u8
		_, no_grant := digest_run(&f.ctx, cmd, raw, pin, out[:], a)
		testing.expect_value(t, no_grant.category, soc.Category.Denied)
		cmd.read_grants = rights[:]
		_, complete := digest_run(&f.ctx, cmd, raw, pin, out[:], a)
		testing.expect_value(t, complete.category, soc.Category.Complete)
		// Replace with identical bytes and a different file identity.
		replacement, built := digest_stage(&parent, raw)
		if !testing.expect(t, built) {return}
		if !testing.expect(t, posix.renameat(root.root, cstring(&replacement.name[0]), root.root, "pinned.json") == .OK) {return}
		_, stale := digest_run(&f.ctx, cmd, raw, pin, out[:], a)
		testing.expect_value(t, stale.category, soc.Category.Denied)
	})
}
