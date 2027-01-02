#+build darwin
package main

// Linked only into the staged CLI. All policy, compilation, slot and journal
// handling remains in the production packages.
import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:strconv"
import "core:time"
import secret "../../connectors/secret"
import transport "../../connectors/transport"

HA_FIXTURE_HOST :: "assistant.fixture.test"

Ha_Fixture :: struct {
	roots: cert_store.Store,
	grant: [1]transport.Test_Grant,
	setup: transport.Test_Setup,
}

ha_fixture_env :: proc(key: string) -> string {
	return os.get_env(key, context.temp_allocator)
}

ha_fixture_barrier :: proc(variable: string) {
	path := ha_fixture_env(variable)
	if path == "" {return}
	if os.write_entire_file(path, nil) != nil {os.exit(70)}
	release, err := strings.concatenate({path, ".release"})
	if err != nil {os.exit(71)}
	defer delete(release)
	start := time.tick_now()
	for !os.exists(release) {
		if time.tick_since(start) > 10*time.Second {os.exit(72)}
		time.sleep(5*time.Millisecond)
	}
}

ha_fixture_secret :: proc(ctx: rawptr, a: mem.Allocator) -> secret.Secret {
	fmt.eprintln("home-credential-lookup")
	token := home_workflow_secret(ctx, a)
	ha_fixture_barrier("HA_AFTER_LOOKUP")
	return token
}

ha_fixture_resolve :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	fmt.eprintln("home-dns")
	if host != HA_FIXTURE_HOST || len(out) == 0 {os.exit(73)}
	out[0] = transport.ipv4(127, 0, 0, 1)
	return 1
}

ha_fixture_dialed :: proc(ctx: rawptr, addr: transport.Address, port: u16) {
	f := (^Ha_Fixture)(ctx)
	if addr != transport.ipv4(127, 0, 0, 1) || port != f.grant[0].port {os.exit(74)}
}

ha_fixture_setup :: proc(f: ^Ha_Fixture, a: mem.Allocator) -> bool {
	ha_fixture_barrier("HA_BEFORE_LOOKUP")
	port, valid := strconv.parse_u64(ha_fixture_env("HA_PORT"))
	if !valid || port == 0 || port > 65535 {return false}
	pem, problem := os.read_entire_file(ha_fixture_env("HA_CA"), a)
	if problem != nil {return false}
	defer delete(pem, a)
	cert_store.init(&f.roots)
	if cert_store.append_pem(&f.roots, pem) != nil {return false}
	f.grant[0] = {HA_FIXTURE_HOST, {127, 0, 0, 1}, u16(port), false}
	f.setup = {grants = f.grant[:], roots = &f.roots, ctx = f,
		resolve = ha_fixture_resolve, dialed = ha_fixture_dialed}
	return true
}
