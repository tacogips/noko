package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../../odin/connectors/auth"
import registry "../../../../odin/connectors/registry"
import sa "../../../../odin/connectors/socialauth"
import secret "../../../../odin/connectors/secret"
import soc "../../../../odin/connectors/soceffects"
import transport "../../../../odin/connectors/transport"
import "../../../../odin/connectors/x"
import spec "../../../../odin/connectors/x/spec"

fail :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(1)
}

live :: proc(_: rawptr) -> bool {return true}
now :: proc(_: rawptr) -> i64 {return 1000}

verify :: proc(_: rawptr, expected: sa.Identity, kind: sa.Credential_Kind,
               access: secret.Secret, expires: i64) -> bool {
	return expected.issuer == "https://api.x.com" && expected.subject == "9" && expected.client == "fixture" &&
	       kind == .Bearer && expires == 2000 && secret.expose(access) == "synthetic-x"
}

setup_account :: proc(env: ^sa.Env, account: string, role: sa.Profile, rights: []sa.Right) {
	token, allocated := secret.make_secret("synthetic-x")
	if !allocated {fail("allocate fixture token")}
	defer secret.destroy(&token)
	scopes := "tweet.read users.read"
	if role == .X_Writer {scopes = "list.write tweet.read tweet.write users.read"}
	targets := [2]string{"", "a/b"}
	policy := sa.Policy{version = 1, profile = role, origin = .X, credential = .Bearer,
		account = account, owner = "local", issuer = "https://api.x.com", subject = "9", client = "fixture",
		scopes = scopes, rights = rights, targets = targets[:], roots = {""},
		limits = {request_bytes = spec.MAX_DOCUMENT, response_bytes = 1024 * 1024 * 1024, requests = 5005, seconds = 86400}}
	_, status := sa.login(env, policy, {subject = "9", scopes = scopes, client_id = "fixture",
		access = token, expires_at = 2000}, {})
	if status != .Ok {fail("install fixture login")}
}

main :: proc() {
	if len(os.args) < 5 {fail("expected private fixture directory, CA, port and verb")}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	command: x.Command
	if os.args[4] != "setup" {
		parsed: bool
		command, parsed = x.parse(os.args[4:], a)
		if !parsed {
			fmt.println(2, "Invalid", 0, false)
			return
		}
	}
	path, path_error := strings.clone_to_cstring(os.args[1], a)
	if path_error != nil {fail("fixture path")}
	port, port_ok := strconv.parse_u64(os.args[3], 10)
	if !port_ok || port == 0 || port > u64(max(u16)) {fail("fixture port")}
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {fail("fixture directory")}
	defer if posix.close(dir) != .OK {fail("close fixture directory")}
	account_path, joined := strings.concatenate({os.args[1], "/credentials"}, a)
	if joined != nil {fail("join fixture credentials path")}
	store, st := auth.open(account_path, os.args[4] == "setup")
	if st != .Ok {fail("fixture credential store")}
	defer auth.close(&store)
	deadline := time.tick_add(time.tick_now(), 10*time.Second)
	env := sa.Env{store = &store, owner = "local", catalog = x.catalog, scopes_allow = x.scopes_allow,
		now = now, gate = {live = live, active = live, deadline = deadline}, provider = {verify = verify}}
	if os.args[4] == "setup" {
		if _, found := registry.find("x"); !found {
			if !registry.register_x_family() {fail("register fixture discovery")}
		}
		family, found := registry.find("x")
		if !found || family.social == nil {fail("read native discovery")}
		for row in family.social.operations {
			if row.name == "account_me" && row.id != "noko.connector.x.account_me" {fail("X discovery ID")}
			if row.name == "lists.get" {fail("unapproved list read advertised")}
		}
		setup_account(&env, "xr", .X_Reader, {{sa.Operation(spec.ID.account_me), "account_me"},
			{sa.Operation(spec.ID.following_timeline), "following_timeline"}, {sa.Operation(spec.ID.stream_sample), "stream.sample"}})
		setup_account(&env, "xw", .X_Writer, {{sa.Operation(spec.ID.create_post), "create_post"},
			{sa.Operation(spec.ID.delete_list), "delete_list"}, {sa.Operation(spec.ID.follow_list), "follow_list"}})
		return
	}
	ca, error := os.read_entire_file(os.args[2], a)
	if error != nil {fail("fixture CA")}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, ca) != nil {fail("parse fixture CA")}
	grants := [1]transport.Test_Grant{{host = "api.x.com", address = {127, 0, 0, 1}, port = u16(port)}}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	key: soc.Digest
	defer mem.zero_explicit(&key, size_of(key))
	if command.verb != .Read && !x.open_key(dir, command.verb == .Plan, &key) {fail("fixture journal key")}
	host := x.Environment{account = &env, origin = command.origin, credential = command.credential,
		effects = {dir = dir, key = &key, test_transport = &setup, deadline = deadline, live = live, wall_seconds = now}}
	if spec.get(command.id).effect == .Stream {
		code, result := x.stream(&host, command, nil, proc(_: rawptr, selected: string) -> bool {
			fmt.println(selected)
			return true
		}, context.allocator)
		fmt.println(code, result.count, result.reason)
		return
	}
	output: [32768]u8
	code, result := x.execute(&host, command, output[:], context.allocator)
	fmt.println(code, result.category, result.confirmed, result.durable)
	if result.written > 0 {
		fmt.println(string(output[:result.written]))
	}
}
