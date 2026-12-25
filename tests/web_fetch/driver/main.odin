// Test driver for `noko web`: the same arguments, a client that may reach
// only the loopback servers named in the configuration, and an injected
// resolver so that no name is looked up.
//
// usage: driver <config.json> <noko web arguments>...
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import transport "../../../odin/connectors/transport"
import web "../../../odin/connectors/web"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	grants:  []Grant_Config,
	roots:   []string,
	resolve: map[string][]string,
}

config: Config

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(70)
}

resolver :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	list, has := config.resolve[host]
	if !has {return 0}
	n := 0
	for text in list {
		if n == len(out) {break}
		address: transport.Address
		switch a in net.parse_address(text) {
		case net.IP4_Address:
			address = transport.ipv4(a[0], a[1], a[2], a[3])
		case net.IP6_Address:
			address.v6 = true
			address.b = transmute([16]u8)a
		case:
			die("bad address")
		}
		out[n] = address
		n += 1
	}
	return n
}

main :: proc() {
	if len(os.args) < 2 {die("usage")}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}

	roots: cert_store.Store
	cert_store.init(&roots)
	for path in config.roots {
		pem, rerr := os.read_entire_file(path, context.allocator)
		if rerr != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	grants: [dynamic]transport.Test_Grant
	for g in config.grants {
		append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)})
	}
	setup := transport.Test_Setup {
		grants  = grants[:],
		roots   = &roots,
		resolve = resolver,
		dialed  = proc(_: rawptr, a: transport.Address, port: u16) {
			if a.v6 {
				fmt.eprintfln("dialed v6:%d", port)
			} else {
				fmt.eprintfln("dialed %d.%d.%d.%d:%d", a.b[0], a.b[1], a.b[2], a.b[3], port)
			}
		},
	}
	client: transport.Client
	if code := transport.client_open(&client, {any_host = true, test = &setup}); code != .None {
		die(transport.code_text(code))
	}
	out := strings.builder_make()
	code := web.run(&client, os.args[2:], &out)
	os.write_string(os.stdout, strings.to_string(out))
	os.exit(code)
}
