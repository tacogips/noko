// Test driver for `noko storage s3`: the shipped package with a client that may
// reach the loopback server of check.py. It takes one JSON file; standard input
// goes to the package as it is.
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import auth "../../../odin/connectors/auth"
import connector_s3 "../../../odin/connectors/s3"
import transport "../../../odin/connectors/transport"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	root:        string,
	roots:       []string,
	grants:      []Grant_Config,
	args:        []string, // the words after "noko storage s3"
	cancel_file: string, // cancel once it exists
	read_mark:   string, // created when the input is read
}

config: Config
cancel: transport.Cancel
store: auth.Store
roots: cert_store.Store
setup: transport.Test_Setup
grants: [dynamic]transport.Test_Grant
finished: u32 // atomic

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(2)
}

connect :: proc(_: rawptr, client: ^transport.Client, hosts: []string) -> transport.Code {
	return transport.client_open(client, {hosts = hosts, test = &setup})
}

input :: proc(_: rawptr, credential: bool, limit: int, out: ^[dynamic]u8) -> connector_s3.Input {
	if config.read_mark != "" {
		if os.write_entire_file(config.read_mark, "read") != nil {die("mark")}
	}
	if credential && reserve(out, limit + 1) != nil {return .Memory}
	buf: [64 * 1024]u8
	for {
		n, err := os.read(os.stdin, buf[:])
		if n > 0 {
			if n > limit - len(out) {return .Too_Large}
			added, aerr := append(out, ..buf[:n])
			if aerr != nil || added != n {return .Memory}
		}
		if n <= 0 || err != nil {return .Ok}
	}
}

write :: proc(_: rawptr, to: connector_s3.Stream, data: []u8) -> bool {
	file := to == .Out ? os.stdout : os.stderr
	rest := data
	for len(rest) > 0 {
		n, err := os.write(file, rest)
		if err != nil || n <= 0 {return false}
		rest = rest[n:]
	}
	return true
}

// lifetime: path borrows config, which lives until the process ends.
Watch :: struct {
	path: string,
}

watch :: proc(w: Watch) {
	for sync.atomic_load(&finished) == 0 {
		if os.exists(w.path) {
			transport.cancel(&cancel)
			return
		}
		time.sleep(10 * time.Millisecond)
	}
}

run :: proc() -> int {
	cert_store.init(&roots)
	for path in config.roots {
		pem, err := os.read_entire_file(path, context.allocator)
		if err != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	for g in config.grants {
		append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)})
	}
	setup = {grants = grants[:], roots = &roots, sleep = proc(_: rawptr, _: time.Duration) {}}

	env := connector_s3.Env {
		store = &store,
		cancel = &cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
		connect = connect,
		input = input,
		write = write,
	}
	r, parsed := connector_s3.parse(config.args)
	if !parsed {return connector_s3.write_error(&env, .Usage)}

	watcher: ^thread.Thread
	if config.cancel_file != "" {
		watcher = thread.create_and_start_with_poly_data(Watch{config.cancel_file}, watch)
		if watcher == nil {die("no thread for the cancellation")}
	}
	code := connector_s3.run(&env, &r)
	sync.atomic_store(&finished, 1)
	if watcher != nil {thread.destroy(watcher)}
	return code
}

main :: proc() {
	if len(os.args) != 2 {die("usage: driver <config.json>")}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}
	st: auth.Status
	store, st = auth.open(config.root, true)
	if st != .Ok {die(auth.status_text(st))}
	code := run()
	auth.close(&store)
	os.exit(code)
}
