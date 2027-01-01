#+test
package x

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../auth"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import "spec"

@(private)
Writer_Offline_Probe :: struct {wire_checks, stopped: int, exact: bool}

@(test)
x_writer_execute_commits_exact_request_and_fences_reopen :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	made, err := os.make_directory_temp("", "noko-x-writer-test-*", a)
	if !testing.expect(t, err == nil) {return}
	defer testing.expect(t, os.remove_all(made) == nil)
	path, path_err := strings.clone_to_cstring(made, a)
	if !testing.expect(t, path_err == nil) {return}
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(path, raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	dir := posix.open(real, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	if !testing.expect(t, posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	store_path, joined := strings.concatenate({string(real), "/credentials"}, a)
	if !testing.expect(t, joined == nil) {return}
	store, opened := auth.open(store_path, true)
	if !testing.expect(t, opened == .Ok) {return}
	defer auth.close(&store)

	live_fixture :: proc(_: rawptr) -> bool {return true}
	now_fixture :: proc(_: rawptr) -> i64 {return 1000}
	token, allocated := secret.make_secret("synthetic-writer-fixture")
	if !testing.expect(t, allocated) {return}
	defer secret.destroy(&token)
	deadline := time.tick_add(time.tick_now(), 30*time.Second)
	accounts := sa.Env{
		store = &store, owner = "local", catalog = catalog, scopes_allow = scopes_allow,
		now = now_fixture, gate = {live = live_fixture, active = live_fixture, deadline = deadline},
		provider = {verify = proc(_: rawptr, identity: sa.Identity, kind: sa.Credential_Kind,
		                          access: secret.Secret, expires: i64) -> bool {
			return identity.issuer == "https://api.x.com" && identity.subject == "9" &&
			       identity.client == "fixture" && kind == .Bearer &&
			       secret.expose(access) == "synthetic-writer-fixture" && expires == 2000
		}},
	}
	scopes :: "tweet.read tweet.write users.read"
	policy := sa.Policy{version = 1, profile = .X_Writer, origin = .X, credential = .Bearer,
		account = "writer", owner = "local", issuer = "https://api.x.com", subject = "9", client = "fixture",
		scopes = scopes, rights = {{sa.Operation(spec.ID.create_post), "create_post"}},
		targets = {""}, roots = {""},
		limits = {request_bytes = spec.MAX_DOCUMENT, response_bytes = spec.MAX_JSON_BYTES, requests = 1, seconds = 30}}
	_, logged := sa.login(&accounts, policy, {subject = "9", scopes = scopes, client_id = "fixture",
		access = token, expires_at = 2000}, {})
	if !testing.expect(t, logged == .Ok) {return}

	key: soc.Digest
	defer mem.zero_explicit(&key, size_of(key))
	if !testing.expect(t, open_key(dir, true, &key)) {return}
	probe := Writer_Offline_Probe{}
	env := Environment{account = &accounts, origin = .X, credential = .Bearer,
		effects = {dir = dir, key = &key, deadline = deadline, user = &probe,
			live = live_fixture, wall_seconds = now_fixture,
			authorize = proc(user: rawptr, request: soc.Authorization) -> bool {
				if request.http_authority != "" {
					state := (^Writer_Offline_Probe)(user)
					state.wire_checks += 1
					state.exact = request.http_authority == "api.x.com" && request.http_target == "/2/tweets" &&
					              request.method == .POST && request.wire != {}
					return state.exact
				}
				return true
			},
			fault = proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
				if point != .Before_Wire {return true}
				if ordinal == 1 {(^Writer_Offline_Probe)(user).stopped += 1}
				return false
			},
		},
	}
	argv := []string{"create_post", "--account", "writer", "--grant", "create_post", "--arguments",
		`{"text":"Synthetic"}`, "--select", "id", "--plan"}
	cmd, parsed := parse(argv, a)
	if !testing.expect(t, parsed) {return}
	out: [4096]u8
	code, planned := execute(&env, cmd, out[:], a)
	if !testing.expect(t, code == 0 && planned.durable && probe.wire_checks == 0) {return}
	line, _, _ := strings.partition(string(out[:planned.written]), "\n")
	root, decoded := decode_input_json(line, a)
	if !testing.expect(t, decoded) {return}
	id, _ := soc.json_member(root, "intent")
	confirm, _ := soc.json_member(root, "confirm")
	apply := argv[:len(argv)-1]
	apply_args := [13]string{}
	n := copy(apply_args[:], apply)
	n += copy(apply_args[n:], []string{"--apply", id.text, "--confirm", confirm.text})
	command, valid := parse(apply_args[:n], a)
	if !testing.expect(t, valid) {return}

	mutated := command
	values := spec.values_of(mutated.operands.args)
	values[spec.parameter_index(.create_post, "text")] = string("Changed")
	mutated.operands.args = spec.arguments(.create_post, values)
	refusal: soc.Outcome
	code, refusal = execute(&env, mutated, out[:], a)
	testing.expect(t, code == 2 && refusal.category == .Denied && probe.wire_checks == 0)

	result: soc.Outcome
	code, result = execute(&env, command, out[:], a)
	testing.expect(t, code == 1 && result.category == .Unknown && probe.exact && probe.wire_checks == 1 && probe.stopped == 1)
	status, status_ok := parse({"create_post", "--account", "writer", "--grant", "create_post", "--status", id.text}, a)
	if !testing.expect(t, status_ok) {return}
	code, result = execute(&env, status, out[:], a)
	testing.expect(t, code == 1 && result.category == .Unknown && probe.wire_checks == 1)
	code, result = execute(&env, command, out[:], a)
	testing.expect(t, code == 1 && result.category == .Unknown && probe.wire_checks == 1 && probe.stopped == 1)
}
