// External fixture for the production Threads parser, binding, wire and journal.
package main

import "core:crypto/cert_store"
import "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../../odin/connectors/auth"
import secret "../../../../odin/connectors/secret"
import accounts "../../../../odin/connectors/socialauth"
import journal "../../../../odin/connectors/intentstore"
import effects "../../../../odin/connectors/soceffects"
import native "../../../../odin/connectors/thread"
import spec "../../../../odin/connectors/thread/spec"
import transport "../../../../odin/connectors/transport"

Fixture :: struct {cut: bool}

fail :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(1)
}

live :: proc(_: rawptr) -> bool {return true}
clock :: proc(_: rawptr) -> i64 {return 1000}
verify :: proc(_: rawptr, expected: accounts.Identity, kind: accounts.Credential_Kind,
               token: secret.Secret, expires: i64) -> bool {
	return expected.subject == "100" && expected.client == "fixture-app" && kind == .Bearer &&
	       (secret.expose(token) == "fixture-reader" || secret.expose(token) == "fixture-writer" ||
	        secret.expose(token) == "fixture-exchanged") &&
	       expires == 2000
}
authorize :: proc(_: rawptr, request: effects.Authorization) -> bool {
	return request.access.family == .Thread &&
	       (request.http_authority == "" || request.http_authority == spec.HOST)
}
fault :: proc(user: rawptr, at: effects.Fault, _: u32) -> bool {
	return !((^Fixture)(user).cut && at == .After_Wire)
}

seed :: proc(env: ^accounts.Env, alias, token: string, profile: accounts.Profile,
             rights: []accounts.Right, targets: []string) {
	value, ok := secret.make_secret(token)
	if !ok {fail("fixture token")}
	defer secret.destroy(&value)
	scopes := accounts.profile_info(profile).scopes
	_, status := accounts.login(env, {
		version = 1, profile = profile, origin = .Threads, credential = .Bearer,
		account = alias, owner = env.owner, issuer = "https://graph.threads.com", subject = "100",
		client = "fixture-app", scopes = scopes, rights = rights, targets = targets,
		roots = {""}, limits = {spec.WIRE_BYTES, spec.RESPONSE_BYTES, 0, 2, 120},
	}, {subject = "100", scopes = scopes, client_id = "fixture-app", access = value, expires_at = 2000}, {})
	if status != .Ok {fail(auth.status_text(status))}
}

main :: proc() {
	if len(os.args) < 6 {fail("fixture argv")}
	state := os.args[1]
	path, err := strings.clone_to_cstring(state)
	if err != nil {fail("fixture path")}
	defer delete(path)
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {fail("fixture journal")}
	defer if posix.close(dir) != .OK {fail("fixture close")}
	port, valid := spec.decimal(os.args[3], 65535)
	if !valid || port == 0 {fail("fixture port")}
	pepper: effects.Digest
	hash.hash_string_to_buffer(.SHA256, "thread-fixture-journal", pepper[:])
	credentials, path_error := strings.concatenate({state, "/credentials"})
	if path_error != nil {fail("fixture path")}
	defer delete(credentials)
	mode := os.args[4]
	store, stored := auth.open(credentials, mode == "seed" || mode == "seed-oauth")
	if stored != .Ok {fail(auth.status_text(stored))}
	defer auth.close(&store)
	deadline := time.tick_add(time.tick_now(), 15*time.Second)
	env := accounts.Env{store = &store, owner = "thread-fixture", catalog = native.catalog,
		now = clock, gate = {nil, live, live, deadline}, provider = {verify = verify}}
	if mode == "seed-oauth" {
		seed(&env, "writer", "fixture-writer", .Threads_Writer, {EXCHANGE_RIGHT}, {""})
		return
	}
	if os.args[4] == "seed" {
		seed(&env, "reader", "fixture-reader", .Threads_Reader,
			{{accounts.Operation(spec.ID.Container_Status), "container-status"},
			 {accounts.Operation(spec.ID.Me), "me"},
			 {accounts.Operation(spec.ID.Post), "post"},
			 {accounts.Operation(spec.ID.Posts), "posts"}}, {"", "100", "200", "400", "401", "402", "403", "404", "405"})
		seed(&env, "writer", "fixture-writer", .Threads_Writer,
			{{accounts.Operation(spec.ID.Approve_Reply), "approve-reply"},
			 {accounts.Operation(spec.ID.Create), "create"},
			 {accounts.Operation(spec.ID.Delete), "delete"},
			 {accounts.Operation(spec.ID.Hide_Reply), "hide-reply"},
			 {accounts.Operation(spec.ID.Ignore_Reply), "ignore-reply"},
			 {accounts.Operation(spec.ID.Publish), "publish"},
			 {accounts.Operation(spec.ID.Repost), "repost"},
			 {accounts.Operation(spec.ID.Unhide_Reply), "unhide-reply"}}, {"100", "200", "400", "401", "402", "403", "404", "405"})
		return
	}
	pem, io_error := os.read_entire_file(os.args[2], context.allocator)
	if io_error != nil {fail("fixture cert")}
	defer delete(pem)
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, pem) != nil {fail("fixture CA")}
	grants := [1]transport.Test_Grant{{host = spec.HOST, address = {127, 0, 0, 1}, port = u16(port)}}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	fixture := Fixture{os.args[4] == "cut"}
	ctx := effects.Context{user = &fixture, dir = dir, key = &pepper, test_transport = &setup,
		deadline = deadline, authorize = authorize, fault = fault, live = live, wall_seconds = clock}
	host := native.Host{&env, &ctx}
	selection, parsed := spec.parse(os.args[5:])
	if !parsed {fmt.println("Invalid"); return}
	if selection.id == .Oauth_Exchange {
		fmt.println(exchange(&host, selection, mode))
		return
	}
	preview, launch: effects.Digest
	if os.args[4] == "saved" || os.args[4] == "fresh" || os.args[4] == "resume" {
		hash.hash_string_to_buffer(.SHA256, "fixture-catalog-snapshot-step", preview[:])
		if selection.mode == .Apply {
			hash.hash_string_to_buffer(.SHA256, "fixture-pinned-run-ticket", launch[:])
		}
	}
	if os.args[4] == "fresh" || os.args[4] == "resume" {
		binding, accepted := native.bind_approval(&host, selection, preview, {},
			os.args[4] == "fresh", context.allocator)
		if !accepted {fmt.println("Denied"); return}
		fmt.printf("%x\n", binding)
		return
	}
	out: [16*1024]u8
	n, result := native.invoke(&host, selection, preview, launch, out[:], context.allocator)
	fmt.println(result.category)
	if n > 0 && !journal.write_all(1, out[:n]) {fail("fixture output")}
}
