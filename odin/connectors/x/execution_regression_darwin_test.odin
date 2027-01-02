#+test
package x

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import auth "../auth"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
Execution_Test :: struct {
	env: Environment,
	accounts: sa.Env,
	store: auth.Store,
	key: soc.Digest,
	now, auth_now: i64,
	fault: Maybe(soc.Fault),
	cuts, resolutions, writes, status_checks: int,
	contender: Command,
	contender_code: int,
	contender_category: soc.Category,
	allocator: mem.Allocator,
	dns_guard: transport.Test_Setup,
}

@(private)
execution_test_setup :: proc(f: ^Execution_Test, root: File_Root, a: mem.Allocator) -> bool {
	path, err := strings.concatenate({root.path, "/credentials"}, a)
	if err != nil {return false}
	if !open_key(root.root, true, &f.key) {return false}
	status: auth.Status
	f.store, status = auth.open(path, true)
	if status != .Ok {return false}
	f.now, f.auth_now, f.allocator = 1000, 1000, a
	f.env = integration_test_env(root.root, &f.key)
	f.env.effects.deadline = time.tick_add(time.tick_now(), 90*time.Second)
	f.env.account, f.env.origin, f.env.credential = &f.accounts, .X, .Bearer
	f.accounts = {store = &f.store, owner = "local", catalog = account_catalog, scopes_allow = account_scopes_allow,
		clock_ctx = f, now = proc(user: rawptr) -> i64 {return (^Execution_Test)(user).auth_now},
		gate = {live = integration_test_live, active = integration_test_live, deadline = f.env.effects.deadline},
		provider = {verify = proc(_: rawptr, id: sa.Identity, kind: sa.Credential_Kind,
		                          token: secret.Secret, expiry: i64) -> bool {
			return id.issuer == "https://api.x.com" && (id.subject == "9" || id.subject == "19") &&
			       id.client == "execution-fixture" && kind == .Bearer && expiry > 1000 &&
			       (secret.expose(token) == "synthetic-execution-writer" || secret.expose(token) == "synthetic-execution-reader")
		}},
	}
	f.dns_guard = {ctx = f, resolve = proc(user: rawptr, _: string, _: []transport.Address) -> int {
		(^Execution_Test)(user).resolutions += 1
		return 0
	}, first_write_admitted = proc(user: rawptr) {(^Execution_Test)(user).writes += 1}}
	f.env.effects.test_transport = &f.dns_guard
	f.env.effects.user = f
	f.env.effects.wall_seconds = proc(user: rawptr) -> i64 {return (^Execution_Test)(user).now}
	f.env.effects.fault = proc(user: rawptr, point: soc.Fault, _: u32) -> bool {
		f := (^Execution_Test)(user)
		if point == .Before_Consume && f.contender.verb == .Apply {
			// Synchronous contention at the real submission lock, while
			// the first invocation owns it and before any consumption.
			cmd := f.contender
			f.contender = {}
			out: [1024]u8
			code, result := execute(&f.env, cmd, out[:], f.allocator)
			f.contender_code, f.contender_category = code, result.category
		}
		at, armed := f.fault.(soc.Fault)
		if !armed || point != at {return true}
		f.cuts += 1
		return false
	}
	return true
}

@(private)
execution_test_login :: proc(f: ^Execution_Test, alias, subject: string, role: sa.Profile,
                                rights: []sa.Right, targets: []string, expiry: i64 = 4000) -> bool {
	scopes := "bookmark.write follows.write like.write list.write mute.write tweet.read tweet.write users.read"
	spelling := "synthetic-execution-writer"
	if role == .X_Reader {
		scopes = "tweet.read users.read"
		spelling = "synthetic-execution-reader"
	}
	token, made := secret.make_secret(spelling)
	if !made {return false}
	defer secret.destroy(&token)
	policy := sa.Policy{version = 1, profile = role, origin = .X, credential = .Bearer,
		account = alias, owner = "local", issuer = "https://api.x.com", subject = subject,
		client = "execution-fixture", scopes = scopes, rights = rights, targets = targets, roots = {""},
		limits = {request_bytes = spec.MAX_DOCUMENT, response_bytes = spec.MAX_JSON_BYTES,
			requests = 1, seconds = 30}}
	_, status := sa.login(&f.accounts, policy, {subject = subject, scopes = scopes, client_id = policy.client,
		access = token, expires_at = expiry}, {})
	return status == .Ok
}

@(private)
execution_journal_entries :: proc(t: ^testing.T, root: File_Root, a: mem.Allocator) -> int {
	dir, opened := os.open(root.path, os.O_RDONLY)
	if !testing.expect(t, opened == nil) {return -1}
	defer testing.expect(t, os.close(dir) == nil)
	files, read := os.read_dir(dir, -1, a)
	if !testing.expect(t, read == nil) {return -1}
	defer os.file_info_slice_delete(files, a)
	entries := 0
	for file in files {
		name := file.name
		if strings.starts_with(name, "social-v1-") && !strings.has_suffix(name, "-7") ||
		   strings.starts_with(name, "social-action-v1-") || strings.starts_with(name, "x-time-") {
			entries += 1
		}
	}
	return entries
}

@(private)
execution_create_plan :: proc(t: ^testing.T, correlation: string, a: mem.Allocator) -> (Command, bool) {
	cmd, ok := parse({"create_post", "--account", "writer", "--grant", "create_post", "--arguments",
		`{"text":"Hi"}`, "--select", "id", "--correlation", correlation, "--plan"}, a)
	return cmd, testing.expect(t, ok)
}

@(private)
execution_status :: proc(cmd: Command, id: soc.Intent_ID) -> Command {
	return {verb = .Status, id = cmd.id, account = cmd.account, origin = cmd.origin,
		credential = cmd.credential, primary = cmd.primary, approval = {id = id}}
}

@(test)
x_unused_approval_expiry_denies_before_consumption :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		f: Execution_Test
		defer mem.zero_explicit(&f.key, size_of(f.key))
		if !testing.expect(t, execution_test_setup(&f, root, a)) {return}
		defer auth.close(&f.store)
		if !testing.expect(t, execution_test_login(&f, "writer", "9", .X_Writer, {right_of(.create_post)}, {""})) {return}
		plan, parsed := execution_create_plan(t, "expiry", a)
		if !parsed {return}
		for sample in ([?]struct {offset: i64, stale_login: bool}{{300, false}, {301, false}, {-1, false}, {1, true}}) {
			f.now = 1000
			approval, issued := integration_test_approval(t, &f.env, plan, a)
			if !testing.expect(t, issued) {return}
			entries := execution_journal_entries(t, root, a)
			if !testing.expect(t, entries > 0) {return}
			f.now += sample.offset
			if sample.stale_login {f.auth_now = 4000}
			apply := plan
			apply.verb, apply.approval = .Apply, approval
			out: [1024]u8
			code, result := execute(&f.env, apply, out[:], a)
			testing.expect(t, code == 2 && result.category == .Denied && result.confirmed == 0 && !result.durable)
			f.auth_now = 1000
			code, result = execute(&f.env, execution_status(plan, approval.id), out[:], a)
			testing.expect(t, code == 1 && result.category == .Unsent && result.confirmed == 0 && !result.durable)
			testing.expect_value(t, execution_journal_entries(t, root, a), entries)
		}

		f.now = 1000
		approval, issued := integration_test_approval(t, &f.env, plan, a)
		if !testing.expect(t, issued) {return}
		entries := execution_journal_entries(t, root, a)
		if !testing.expect(t, entries > 0) {return}
		f.now, f.fault = 1299, soc.Fault.Before_Consume
		apply := plan
		apply.verb, apply.approval = .Apply, approval
		out: [1024]u8
		code, result := execute(&f.env, apply, out[:], a)
		testing.expect(t, code == 1 && result.category == .Unsent && result.confirmed == 0 && !result.durable)
		testing.expect_value(t, f.cuts, 1)
		testing.expect_value(t, execution_journal_entries(t, root, a), entries)
		testing.expect(t, f.resolutions == 0 && f.writes == 0)
	})
}
