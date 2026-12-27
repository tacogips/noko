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
import "core:time"
import "core:sync"
import collection "../../../odin/connectors/webcollect"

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
	hook: string,
	at: int,
	barrier: string,
	pid_file: string,
	fault: bool,
	expire_ms: int,
	switch_port: int,
	switch_grant: bool,
}

config: Config

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(70)
}

resolver :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	list, has := config.resolve[host]
	if !has || len(list) == 0 || len(list) > len(out) {return 0}
	n := 0
	for text in list {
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

Fixture :: struct {
	setup: ^transport.Test_Setup,
	cancel: ^transport.Cancel,
	matches: int,
	now: time.Tick,
}

barrier :: proc(f: ^Fixture, name: string) -> bool {
	if name != config.hook {return true}
	f.matches += 1
	if f.matches != config.at {return true}
	if config.expire_ms != 0 {f.now = time.tick_add(f.now, time.Duration(config.expire_ms) * time.Millisecond)}
	if config.fault {return false}
	if config.barrier != "" {
		if os.write_entire_file(config.barrier, transmute([]u8)name) != nil {die("barrier notice")}
		fmt.eprintfln("held %s %d", name, os.get_pid())
		byte: [1]u8
		n, err := os.read(os.stdin, byte[:])
		if err != nil || n != 1 {return false}
		if byte[0] == 'c' {sync.atomic_store(&f.cancel.flag, 1)}
	}
	return true
}

fixture_reach :: proc(data: rawptr, point: web.Collection_Point) -> bool {
	f := cast(^Fixture)data
	if point == .After_Admission {fmt.eprintln("authorized")}
	if point == .After_Answer && config.switch_grant {
		if config.switch_port == 0 {
			f.setup.grants = nil
		} else if len(f.setup.grants) == 1 {
			f.setup.grants[0].port = u16(config.switch_port)
		}
	}
	return barrier(f, fmt.tprintf("%v", point))
}

fixture_persist :: proc(data: rawptr, point: collection.Point, committing: bool) -> bool {
	return !committing || barrier(cast(^Fixture)data, fmt.tprintf("%v", point))
}

fixture_clock :: proc(data: rawptr) -> time.Tick {
	return (cast(^Fixture)data).now
}

fixture_main :: proc() -> int {
	if len(os.args) < 2 {die("usage")}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}
	defer delete(data)
	if config.pid_file != "" {
		pid := fmt.tprintf("%d", os.get_pid())
		if os.write_entire_file(config.pid_file, transmute([]u8)pid) != nil {die("pid file")}
	}

	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	for path in config.roots {
		pem, rerr := os.read_entire_file(path, context.allocator)
		if rerr != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
		delete(pem)
	}
	grants: [dynamic]transport.Test_Grant
	defer delete(grants)
	if config.switch_port < 0 || config.switch_port > 65535 || len(config.grants) > 8 {die("grant bounds")}
	for g in config.grants {
		if g.host == "" || g.port < 1 || g.port > 65535 {die("invalid grant")}
		for prior in grants {if prior.host == g.host {die("duplicate grant")}}
		if _, err := append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)});
		   err != nil {die("grant memory")}
	}
	setup := transport.Test_Setup {
		grants  = grants[:],
		roots   = &roots,
		resolve = resolver,
		dialed  = proc(data: rawptr, a: transport.Address, port: u16) {
			if a.v6 {
				fmt.eprintfln("dialed v6:%d", port)
			} else {
				fmt.eprintfln("dialed %d.%d.%d.%d:%d", a.b[0], a.b[1], a.b[2], a.b[3], port)
			}
			f := cast(^Fixture)data
			for grant in f.setup.grants {
				if !a.v6 && a.b[0] == 127 && a.b[1] == 0 && a.b[2] == 0 && a.b[3] == 1 && port == grant.port {return}
			}
			when #config(CONNECTOR_MUTANT, "") != "address_unchecked" {die("outside fixture grant")}
		},
	}
	cancel: transport.Cancel
	fixture := Fixture{setup = &setup, cancel = &cancel, now = time.tick_now()}
	setup.ctx = &fixture
	controls := web.Collection_Controls{data = &fixture, reach = fixture_reach, persist = fixture_persist, cancel = &cancel}
	if config.expire_ms != 0 {controls.now = fixture_clock}
	client: transport.Client
	if code := transport.client_open(&client, {any_host = true, test = &setup}); code != .None {
		die(transport.code_text(code))
	}
	defer transport.client_close(&client)
	out, err_out := strings.builder_make()
	if err_out != nil {die("output memory")}
	defer strings.builder_destroy(&out)
	code := web.run_collection_fixture(&client, os.args[2:], &out, controls)
	text := strings.to_string(out)
	for len(text) > 0 {
		n, write_error := os.write_string(os.stdout, text)
		if write_error != nil || n <= 0 {die("output")}
		text = text[n:]
	}
	return code
}

main :: proc() {
	os.exit(fixture_main())
}
