#+test
#+build darwin
package main

// Parsing, header admission and the final gate of the managed hosts, through
// the production identify and execute callbacks with counted domain seams.
// The gate passes a canonical private directory with
// -define:SERVICEKEY_TEST_ROOT. Sockets are exercised by the gate script.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import flowapi "../../flowapi"
import runhost "../../runhost"
import keylocal "../../servicekeys/local"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

@(private = "file")
MANAGED_TEST_ROOT :: #config(SERVICEKEY_TEST_ROOT, "")

@(private = "file")
managed_fixtures: int
@(private = "file")
root_opens: int
@(private = "file")
run_reads: int

@(private = "file")
TEST_INSTANCE :: "000102030405060708090a0b0c0d0e0f"

@(private = "file")
counted_root :: proc() -> (catalog.Verified_Root, bool) {
	root_opens += 1
	return {}, false
}

@(private = "file")
counted_close :: proc(root: catalog.Verified_Root) {}

@(private = "file")
counted_read :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_Status, bool) {
	run_reads += 1
	return runhost.Session_Status{session_id = id, revision = 1}, true
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

@(private = "file")
Managed_Fixture :: struct {
	keys, token: string,
	id:          [keylocal.ID_BYTES]u8,
}

@(private = "file")
private_dir_at :: proc(t: ^testing.T, path: string) {
	made := posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), transmute(posix.mode_t)u16(0o700))
	testing.expect(t, made == .OK)
}

// Issue one synthetic grant and claim its generation on serve.
@(private = "file")
managed_fixture :: proc(t: ^testing.T, serve: ^Managed_Serve, tail: []string, scopes: []string) -> (f: Managed_Fixture) {
	testing.expect(t, MANAGED_TEST_ROOT != "", "SERVICEKEY_TEST_ROOT must name a private absolute directory")
	managed_fixtures += 1
	base := fmt.tprintf("%s/managed%d", MANAGED_TEST_ROOT, managed_fixtures)
	f.keys = fmt.tprintf("%s/keys", base)
	out_dir := fmt.tprintf("%s/out", base)
	out := fmt.tprintf("%s/token", out_dir)
	private_dir_at(t, base)
	private_dir_at(t, f.keys)
	private_dir_at(t, out_dir)

	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, ..tail)
	append(&argv, "--keys", f.keys, "--instance", TEST_INSTANCE, "--generation", "1")
	for scope in scopes {append(&argv, "--scope", scope)}
	opts, parsed := managed_serve_parse(argv[:])
	testing.expect(t, parsed)

	options := keylocal.Options{wall = 1000}
	grant_scopes := opts.ceiling
	id, err := keylocal.issue(f.keys, opts.instance, 1, grant_scopes, 600, out, options)
	testing.expect_value(t, err, keylocal.Error.None)
	f.id = id
	testing.expect_value(t, managed_serve_init(serve, opts, options), keylocal.Error.None)
	// Requests use a later injected second. The listener also raises the floor by
	// real elapsed time, which must not pass the injected clock on a slow disk.
	serve.options.wall = 1120
	serve.authority_len = catalog_serve_authority(serve.authority[:], 4000)
	serve.root_open = counted_root
	serve.root_close = counted_close
	serve.read = counted_read

	fd := posix.open(strings.clone_to_cstring(out, context.temp_allocator), {})
	line: [keylocal.TOKEN_BYTES]u8
	got := posix.read(fd, raw_data(line[:]), uint(len(line)))
	posix.close(fd)
	testing.expect_value(t, int(got), keylocal.TOKEN_BYTES)
	f.token = strings.clone(string(line[:]), context.temp_allocator)
	return
}

@(private = "file")
request_headers :: proc(token: string) -> []transport.Header {
	headers := make([]transport.Header, 3, context.temp_allocator)
	headers[0] = {name = "Host", value = "127.0.0.1:4000"}
	headers[1] = {name = "Authorization", value = fmt.tprintf("Bearer %s", token)}
	headers[2] = {name = "X-Noko-Generation", value = "1"}
	return headers
}

@(private = "file")
expect_refused :: proc(t: ^testing.T, execute: transport.Execute_Proc, serve: ^Managed_Serve, principal: rawptr, body: string, code: gql.Error_Code) {
	response, err := execute(rawptr(serve), principal, transmute([]byte)body, flowapi.service_limits() if serve.runtime.read == nil else runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, response.outcome, gql.Outcome.Rejected)
	testing.expect_value(t, response.code, code)
}

@(test)
managed_forms_are_exact_and_ordered :: proc(t: ^testing.T) {
	catalog_form := []string{"--managed", "catalog", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "catalog.read", "--scope", "catalog.source"}
	opts, ok := managed_serve_parse(catalog_form)
	testing.expect(t, ok && opts.host == .Catalog && opts.generation == 7)
	runtime_form := []string{"--managed", "runtime", "3", "--store", "/r", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "8", "--scope", "session.status"}
	opts, ok = managed_serve_parse(runtime_form)
	testing.expect(t, ok && opts.host == .Runtime && opts.run_id == 3)

	bad := [][]string {
		{"--managed"},
		{"--managed", "catalog"},
		catalog_form[:8],
		catalog_form[1:],
		runtime_form[:11],
		{"--managed", "other", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "catalog.read"},
		{"--managed", "catalog", "--keys", "k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "catalog.read"},
		{"--managed", "catalog", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "0", "--scope", "catalog.read"},
		{"--managed", "catalog", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "catalog.source"},
		{"--managed", "catalog", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "session.status"},
		{"--managed", "catalog", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "catalog.read", "--once"},
		{"--managed", "catalog", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "7", "--scope", "catalog.read", "--scope", "catalog.read"},
		{"--managed", "runtime", "3", "--store", "/r", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "8", "--scope", "catalog.read"},
	}
	for form in bad {
		_, accepted := managed_serve_parse(form)
		testing.expectf(t, !accepted, "%v must be refused", form)
	}
	key, key_ok := service_key_parse({"issue", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "18446744073709551615", "--scope", "session.status", "--ttl", "86400", "--out", "/o/t"})
	testing.expect(t, key_ok && key.generation == max(u64) && key.ttl == 86400)
	for ttl in ([]string{"0", "86401", "01", "-1"}) {
		_, accepted := service_key_parse({"issue", "--keys", "/k", "--instance", TEST_INSTANCE, "--generation", "1", "--scope", "session.status", "--ttl", ttl, "--out", "/o/t"})
		testing.expect(t, !accepted)
	}
}

@(test)
managed_request_headers_are_exact :: proc(t: ^testing.T) {
	token := strings.concatenate({"nk1_", strings.repeat("a", 64, context.temp_allocator)}, context.temp_allocator)
	bearer := fmt.tprintf("Bearer %s", token)
	good := []transport.Header{{name = "host", value = "127.0.0.1:4000"}, {name = "authorization", value = bearer}, {name = "x-noko-generation", value = "7"}, {name = "Origin", value = "http://127.0.0.1:4000"}}
	got, ok := managed_request_token(good, "127.0.0.1:4000", "7")
	testing.expect(t, ok && got == token)
	_, ok = managed_request_token(good[:3], "127.0.0.1:4000", "7")
	testing.expect(t, ok)
	_, ok = managed_request_token(good, "127.0.0.1:4000", "8")
	testing.expect(t, !ok)
	_, ok = managed_request_token(good, "127.0.0.1:4001", "7")
	testing.expect(t, !ok)
	_, ok = managed_request_token(good[:2], "127.0.0.1:4000", "7")
	testing.expect(t, !ok)
	foreign_origin := []transport.Header{good[0], good[1], good[2], {name = "Origin", value = "http://localhost:4000"}}
	_, ok = managed_request_token(foreign_origin, "127.0.0.1:4000", "7")
	testing.expect(t, !ok)
	repeated := []transport.Header{good[0], good[1], good[2], {name = "Accept", value = "a"}, {name = "accept", value = "b"}}
	_, ok = managed_request_token(repeated, "127.0.0.1:4000", "7")
	testing.expect(t, !ok)
}

@(test)
managed_catalog_denials_open_no_root :: proc(t: ^testing.T) {
	serve := new(Managed_Serve)
	defer free(serve)
	f := managed_fixture(t, serve, {"--managed", "catalog"}, {"catalog.read"})
	root_opens = 0
	execute: transport.Execute_Proc = managed_catalog_execute_proc
	list := `{"query":"{ catalogList { bytes } }"}`
	remove := `{"query":"mutation { catalogDelete(id: \"a\", expected: \"x\", request: \"r\", reason: \"t\") { bytes } }"}`

	// A failed response allocation returns no bytes, consumes the identification
	// and leaves the listener state usable.
	starved, admitted := managed_catalog_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, admitted)
	empty, _ := execute(rawptr(serve), starved, transmute([]byte)list, flowapi.service_limits(), mem.Allocator{procedure = refuse_allocation})
	testing.expect_value(t, len(empty.body), 0)
	testing.expect(t, !serve.live && !serve.fault)
	root_opens = 0

	// The authorized read reaches the one counted open.
	principal, ok := managed_catalog_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, ok)
	response, err := execute(rawptr(serve), principal, transmute([]byte)list, flowapi.service_limits(), context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, root_opens, 1)
	// One identification allows one execution.
	expect_refused(t, execute, serve, principal, list, .Unauthenticated)

	_, ok = managed_catalog_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, ok)
	other: u8
	expect_refused(t, execute, serve, rawptr(&other), list, .Unauthenticated)
	expect_refused(t, execute, serve, principal, remove, .Forbidden)

	// Revoke between identify and dispatch.
	_, ok = managed_catalog_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, keylocal.revoke(f.keys, f.id, keylocal.Options{wall = 1000}), keylocal.Error.None)
	expect_refused(t, execute, serve, principal, list, .Forbidden)
	_, ok = managed_catalog_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, root_opens, 1)
	testing.expect(t, !serve.fault)
}

@(test)
managed_runtime_reads_only_after_the_final_gate :: proc(t: ^testing.T) {
	serve := new(Managed_Serve)
	defer free(serve)
	f := managed_fixture(t, serve, {"--managed", "runtime", "1", "--store", "/nonexistent/noko-store"}, {"session.status"})
	run_reads = 0
	execute: transport.Execute_Proc = managed_runtime_execute_proc
	query := `{"query":"{ sessionStatus { sessionId revision terminal { cause } } }"}`

	testing.expect(t, managed_runtime_begin(serve, "/nonexistent/noko-store", 1))
	principal, ok := managed_runtime_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, ok)
	// Foreign and cross-host principals never reach the run store.
	other: u8
	expect_refused(t, execute, serve, rawptr(&other), query, .Unauthenticated)
	expect_refused(t, execute, serve, rawptr(&serve.principal), query, .Unauthenticated)
	testing.expect_value(t, run_reads, 0)
	response, err := execute(rawptr(serve), principal, transmute([]byte)query, runtime_limits(), context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, response.outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(string(response.body), `"sessionId":"1"`))
	gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, run_reads, 1)

	testing.expect(t, managed_runtime_begin(serve, "/nonexistent/noko-store", 1))
	principal, ok = managed_runtime_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, keylocal.revoke(f.keys, f.id, keylocal.Options{wall = 1000}), keylocal.Error.None)
	expect_refused(t, execute, serve, principal, query, .Forbidden)
	testing.expect(t, managed_runtime_begin(serve, "/nonexistent/noko-store", 1))
	_, ok = managed_runtime_identify(rawptr(serve), request_headers(f.token), context.temp_allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, run_reads, 1)
}

@(test)
managed_inventory_checks_render_capacity_and_allocation_failures :: proc(t: ^testing.T) {
	instance, ok := managed_parse_id(TEST_INSTANCE)
	testing.expect(t, ok)
	entry := keylocal.Entry{
		id = instance,
		info = {instance, max(u64), {.Catalog_Read, .Catalog_Source, .Catalog_Author, .Catalog_Delete}, 1000, 1060, .Active},
	}
	expected :: `{"id":"000102030405060708090a0b0c0d0e0f","instance":"000102030405060708090a0b0c0d0e0f","generation":"18446744073709551615","scopes":["catalog.read","catalog.source","catalog.author","catalog.delete"],"issuedAt":1000,"expiresAt":1060,"state":"active"}`
	storage: [len(expected)]u8
	out := Key_JSON{buffer = storage[:]}
	key_append_info(&out, entry)
	testing.expect(t, !out.failed && string(storage[:out.used]) == expected)
	out = Key_JSON{buffer = storage[:len(storage) - 1]}
	key_append_info(&out, entry)
	testing.expect(t, out.failed)

	for allowed in 0 ..< 2 {
		// The store path is deliberately invalid. An allocation failure must
		// win over a path refusal and release any earlier allocation.
		fault := Activity_Failing{backing = context.allocator, left = allowed}
		buffer, used, err := key_list_buffer("", {}, activity_failing_allocator(&fault))
		testing.expect(t, err == .Unavailable && buffer == nil && used == 0 && fault.left == 0)
	}
}
