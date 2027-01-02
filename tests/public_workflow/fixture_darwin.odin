#+build darwin
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import fp "../../flowplan"
import secret "../../connectors/secret"
import transport "../../connectors/transport"

Fixture_Entry :: struct {host, ca: string, port: u16}
Fixture_Config :: struct {endpoints: []Fixture_Entry, mixed: string}
Fixture_Transport :: struct {
	setup: transport.Test_Setup,
	grants: [10]transport.Test_Grant,
	roots: cert_store.Store,
	config: Fixture_Config,
	arena: mem.Dynamic_Arena,
}

fixture_env :: proc(name: string) -> string {
	return os.get_env(name, context.temp_allocator)
}

fixture_revoked :: proc() -> bool {
	path := fixture_env("PW_REVOKE")
	return path != "" && os.exists(path)
}

fixture_secret :: proc(ctx: rawptr, handle: fp.Public_Credential, a: mem.Allocator) -> secret.Secret {
	fmt.eprintln("credential-lookup")
	if path := fixture_env("PW_REVOKE"); path != "" {
		if os.write_entire_file(path, nil) != nil {os.exit(70)}
	}
	return public_workflow_secret(ctx, handle, a)
}

fixture_resolve :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	fmt.eprintfln("dns %s", host)
	f := (^Fixture_Transport)(ctx)
	if host == f.config.mixed {
		out[0] = transport.ipv4(93, 184, 216, 34)
		out[1] = {v6 = true, b = {0 = 0xfd}}
		return 2
	}
	out[0] = transport.ipv4(127, 0, 0, 1)
	return 1
}

fixture_dialed :: proc(ctx: rawptr, address: transport.Address, port: u16) {
	f := (^Fixture_Transport)(ctx)
	for g in f.setup.grants {
		if !address.v6 && address.b[0] == 127 && port == g.port {return}
	}
	os.exit(71)
}

fixture_open :: proc(f: ^Fixture_Transport, a: mem.Allocator) -> bool {
	text, err := os.read_entire_file(fixture_env("PW_TRANSPORT"), a)
	if err != nil {return false}
	defer delete(text, a)
	mem.dynamic_arena_init(&f.arena, a, a)
	if json.unmarshal(text, &f.config, allocator = mem.dynamic_arena_allocator(&f.arena)) != nil ||
	   len(f.config.endpoints) > len(f.grants) {return false}
	cert_store.init(&f.roots)
	for entry, i in f.config.endpoints {
		pem, problem := os.read_entire_file(entry.ca, a)
		if problem != nil {return false}
		defer delete(pem, a)
		if entry.port == 0 || cert_store.append_pem(&f.roots, pem) != nil {return false}
		f.grants[i] = {entry.host, {127, 0, 0, 1}, entry.port, false}
	}
	f.setup = {grants = f.grants[:len(f.config.endpoints)], roots = &f.roots,
		ctx = f, resolve = fixture_resolve, dialed = fixture_dialed}
	return true
}
