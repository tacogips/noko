#+build darwin
// Test driver for `noko plugin`: the same arguments, a transport that may reach
// only the loopback servers named in the configuration, and an injected
// resolver so that no name is looked up.
//
// usage: driver <config.json> <plugin arguments>...
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:sys/posix"
import plugrun "../../../odin/pluginexec/local"
import transport "../../../odin/connectors/transport"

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
	if len(os.args) < 3 {die("usage")}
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
	cwd_buf: [4096]u8
	cwd := posix.getcwd(raw_data(cwd_buf[:]), len(cwd_buf))
	if cwd == nil {die("cwd")}
	env := plugrun.Env {
		home            = string(posix.getenv("HOME")),
		xdg_config_home = string(posix.getenv("XDG_CONFIG_HOME")),
		cwd             = string(cwd),
		executable      = os.args[0],
		transport       = &setup,
	}
	result := plugrun.run_plugin(os.args[2:], env)
	os.write_string(os.stdout, result.out)
	os.write_string(os.stderr, result.diagnostic)
	code := result.code
	plugrun.destroy_result(&result)
	os.exit(code)
}
