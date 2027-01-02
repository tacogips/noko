// Test driver for `noko web`: the same arguments, a client that may reach
// only the loopback servers named in the configuration, and an injected
// resolver so that no name is looked up.
//
// usage: driver <config.json> <noko web arguments>...
package main

import "core:fmt"
import "core:mem/virtual"
import "../fixturetls"
import "core:os"
import "core:strings"
import "core:time"
import "core:sync"
import collection "../../../odin/connectors/webcollect"

import transport "../../../odin/connectors/transport"
import web "../../../odin/connectors/web"
import webmodel "../../../odin/cmd/noko/webmodel"

config: fixturetls.Config

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(70)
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
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {die("config memory")}
	defer virtual.arena_destroy(&arena)
	if !fixturetls.load(os.args[1], &config, virtual.arena_allocator(&arena)) {die("config")}
	if config.pid_file != "" {
		pid := fmt.tprintf("%d", os.get_pid())
		if os.write_entire_file(config.pid_file, transmute([]u8)pid) != nil {die("pid file")}
	}

	wire: fixturetls.Wire
	client: transport.Client
	defer fixturetls.destroy(&wire)
	if !fixturetls.open(&wire, &config, &client) {die("fixture client")}
	defer transport.client_close(&client)
	cancel: transport.Cancel
	if config.cancelled {sync.atomic_store(&cancel.flag, 1)}
	fixture := Fixture{setup = &wire.setup, cancel = &cancel, now = time.tick_now()}
	controls := web.Collection_Controls{data = &fixture, reach = fixture_reach, persist = fixture_persist, cancel = &cancel}
	if config.expire_ms != 0 {controls.now = fixture_clock}
	out, err_out := strings.builder_make()
	if err_out != nil {die("output memory")}
	defer strings.builder_destroy(&out)
	home_buffer: [1025]u8
	home, _ := os.lookup_env(home_buffer[:], "HOME")
	owner := webmodel.Owner{home = home, cancel = &cancel}
	defer webmodel.destroy(&owner)
	host := webmodel.host(&owner)
	host.strategy_probe, host.strategy_probe_data = fixture_persist, &fixture
	code := web.run_collection_fixture(&client, os.args[2:], &out, controls, host)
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
