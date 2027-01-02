// Test driver of verify:matrix: the production lanes against the scripted TLS
// server on 127.0.0.1. check.py gives it one JSON file and the token on standard
// input. Only this program fills the test setup of the transport; no command
// does.
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import mx "../../../odin/connectors/matrix"
import transport "../../../odin/connectors/transport"
import host "../../../odin/specialisthost"
import matrix_lanes "../../../odin/specialistmatrix"

Input :: struct {
	config:   string, // transport configuration text
	port:     int,
	ca:       string,
	root:     string, // job root, private
	routing:  string,
	position: string,
	mode:     string, // once-intake, once-delivery or serve
}

Output :: struct {
	halt:          string,
	accepted:      []string,
	continuations: []string,
	delivered:     []string,
}

terminated: i32 // atomic

on_term :: proc "c" (_: posix.Signal) {
	sync.atomic_store(&terminated, 1)
}

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(2)
}

note :: proc(text: string) {
	os.write_string(os.stderr, strings.concatenate({text, "\n"}, context.temp_allocator))
}

open_directory :: proc(path: string) -> i32 {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

read_token :: proc() -> string {
	out := strings.builder_make()
	buffer: [4096]u8
	for {
		n, err := os.read(os.stdin, buffer[:])
		if n > 0 {strings.write_bytes(&out, buffer[:n])}
		if n <= 0 || err != nil {break}
	}
	return strings.trim_space(strings.to_string(out))
}

// The calls a consumer of the connector wrote before requests were checked. It
// only has to compile: a changed signature or a fifth Session field fails here.
original_calls :: proc(config: ^mx.Config, client: ^transport.Client, cancel: ^transport.Cancel) {
	session := mx.Session{config, client, {}, cancel}
	b := strings.builder_make(context.temp_allocator)
	encoded: bool = mx.encode(&b, config.room)
	sync_text: string
	send_text: string
	synced, sendable: bool
	sync_text, synced = mx.sync_url(session.config, "", 0)
	send_text, sendable = mx.send_url(session.config, "txn")
	body: string = mx.send_body("", "text")
	if !encoded || !synced || !sendable || sync_text == "" || send_text == "" || body == "" {die("original calls")}
}

main :: proc() {
	if len(os.args) != 2 {die("usage: driver INPUT")}
	_ = posix.signal(.SIGTERM, on_term)
	data, read_error := os.read_entire_file(os.args[1], context.allocator)
	if read_error != nil {die("unreadable input")}
	input: Input
	if json.unmarshal(data, &input) != nil {die("bad input")}
	token := read_token()

	config: mx.Config
	if failed := mx.config_parse(input.config, &config); failed != .None {die(mx.config_error_text(failed))}
	original_calls(&config, nil, nil)
	roots: cert_store.Store
	cert_store.init(&roots)
	pem, pem_error := os.read_entire_file(input.ca, context.allocator)
	if pem_error != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	grants := [1]transport.Test_Grant{{host = config.host, address = {127, 0, 0, 1}, port = u16(input.port)}}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots}

	store, status := host.open_store(input.root, .Create, open_directory)
	if status != .Ok {die("cannot create the store")}
	host.close_store(&store)

	lanes: matrix_lanes.Lanes
	settings := matrix_lanes.Settings {
		config         = &config,
		root           = input.root,
		open_directory = open_directory,
		routing        = input.routing,
		position       = input.position,
		test           = &setup,
		note           = note,
	}
	if halt := matrix_lanes.open(&lanes, settings, token); halt != .None {die(matrix_lanes.halt_text(halt))}

	switch input.mode {
	case "once-intake", "once-delivery":
		kind := matrix_lanes.Lane_Kind.Intake if input.mode == "once-intake" else matrix_lanes.Lane_Kind.Delivery
		if !matrix_lanes.start(&lanes, kind, true) {die("cannot start a lane")}
		for !matrix_lanes.done(&lanes, kind) {
			if sync.atomic_load(&terminated) != 0 {transport.cancel(&lanes.cancel)}
			time.sleep(10 * time.Millisecond)
		}
		matrix_lanes.join(&lanes, kind)
	case "serve":
		for kind in matrix_lanes.Lane_Kind {
			if !matrix_lanes.start(&lanes, kind, false) {die("cannot start a lane")}
		}
		for sync.atomic_load(&terminated) == 0 && matrix_lanes.halted(&lanes) == .None {
			time.sleep(10 * time.Millisecond)
		}
		matrix_lanes.stop(&lanes)
	case:
		die("unknown mode")
	}

	halt := matrix_lanes.halted(&lanes)
	output := Output {
		halt          = matrix_lanes.halt_text(halt),
		accepted      = lanes.lanes[.Intake].first[:],
		continuations = lanes.lanes[.Intake].second[:],
		delivered     = lanes.lanes[.Delivery].first[:],
	}
	text, failed := json.marshal(output)
	if failed != nil {die("marshal")}
	os.write_string(os.stdout, string(text))
	os.write_string(os.stdout, "\n")
	matrix_lanes.close(&lanes)
	mx.config_destroy(&config)
	os.exit(0 if halt == .None else 1)
}
