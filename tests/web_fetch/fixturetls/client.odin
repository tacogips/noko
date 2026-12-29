// A test process may reach only the loopback servers named in its configuration.
package fixturetls

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import transport "../../../odin/connectors/transport"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	grants: []Grant_Config,
	roots: []string,
	resolve: map[string][]string,
	hook: string,
	at: int,
	barrier: string,
	pid_file: string,
	fault: bool,
	expire_ms: int,
	switch_port: int,
	switch_grant: bool,
	cancelled: bool,
}

load :: proc(path: string, config: ^Config, allocator: mem.Allocator) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {return false}
	defer delete(data)
	return json.unmarshal(data, config, allocator = allocator) == nil
}

// Caller keeps this owner at the same address while its client is open.
Wire :: struct {
	setup: transport.Test_Setup,
	roots: cert_store.Store,
	grants: [8]transport.Test_Grant,
	config: ^Config,
}

open :: proc(w: ^Wire, config: ^Config, client: ^transport.Client) -> bool {
	w.config = config
	cert_store.init(&w.roots)
	for path in config.roots {
		pem, err := os.read_entire_file(path, context.allocator)
		if err != nil {return false}
		defer delete(pem)
		if cert_store.append_pem(&w.roots, pem) != nil {return false}
	}
	if config.switch_port < 0 || config.switch_port > 65535 || len(config.grants) > len(w.grants) {return false}
	for g, i in config.grants {
		if g.host == "" || g.port < 1 || g.port > 65535 {return false}
		for prior in w.grants[:i] {if prior.host == g.host {return false}}
		w.grants[i] = {host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)}
	}
	w.setup = {
		grants = w.grants[:len(config.grants)], roots = &w.roots, resolve = resolver,
		ctx = w, dialed = dialed,
	}
	return transport.client_open(client, {any_host = true, test = &w.setup}) == .None
}

destroy :: proc(w: ^Wire) {
	cert_store.destroy(&w.roots)
	w^ = {}
}

@(private)
resolver :: proc(data: rawptr, host: string, out: []transport.Address) -> int {
	wire := cast(^Wire)data
	list, has := wire.config.resolve[host]
	if !has || len(list) == 0 || len(list) > len(out) {return 0}
	for text, i in list {
		address: transport.Address
		switch a in net.parse_address(text) {
		case net.IP4_Address: address = transport.ipv4(a[0], a[1], a[2], a[3])
		case net.IP6_Address: address = {v6 = true, b = transmute([16]u8)a}
		case:
			fmt.eprintln("driver: bad address")
			os.exit(70)
		}
		out[i] = address
	}
	return len(list)
}

@(private)
dialed :: proc(data: rawptr, a: transport.Address, port: u16) {
	wire := cast(^Wire)data
	if a.v6 {
		fmt.eprintfln("dialed v6:%d", port)
	} else {
		fmt.eprintfln("dialed %d.%d.%d.%d:%d", a.b[0], a.b[1], a.b[2], a.b[3], port)
	}
	for grant in wire.setup.grants {
		if !a.v6 && a.b[0] == 127 && a.b[1] == 0 && a.b[2] == 0 && a.b[3] == 1 && port == grant.port {return}
	}
	when #config(CONNECTOR_MUTANT, "") != "address_unchecked" {
		fmt.eprintln("driver: outside fixture grant")
		os.exit(70)
	}
}
