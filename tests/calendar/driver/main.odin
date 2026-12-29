// Test driver for noko calendar, built with the shipped configuration. It
// stores a grant or runs one command against loopback TLS servers. Secrets
// arrive on standard input only and are never printed. Waits are recorded in a
// file and return at once.
//
// usage: driver put|run <config.json>
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"
import auth "../../../odin/connectors/auth"
import canceller "../../connector_base/canceller"
import calendar "../../../odin/connectors/calendar"
import google "../../../odin/connectors/google"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	root:         string,
	roots:        []string,
	grants:       []Grant_Config,
	account:      string,
	args:         []string, // the words after "noko calendar"
	scopes:       string,
	expires_at:   i64,
	pause_file:   string,
	fixed_now:    i64,    // zero uses the real clock
	pause_action: string, // cancel or replace on the first fixed-clock pause
	cancel_after: string, // cancel once this file exists

	expected_api_dials: int, // zero leaves dial counting disabled
}

Secrets :: struct {
	access, refresh, client_private: string,
}

config: Config
secrets: Secrets
cancel: transport.Cancel
watcher: canceller.Watcher
store: auth.Store
roots: cert_store.Store
setup: transport.Test_Setup
grants: [dynamic]transport.Test_Grant
pauses: strings.Builder
api_dials: int

// A callback can end the driver with the watcher running; stop does nothing
// when there is none.
die :: proc(what: string) -> ! {
	canceller.stop(&watcher)
	fmt.eprintln("driver:", what)
	os.exit(2)
}

now :: proc(_: rawptr) -> i64 {
	if config.fixed_now != 0 {return config.fixed_now}
	return time.time_to_unix(time.now())
}

pause :: proc(_: rawptr, ms: i64) -> bool {
	fmt.sbprintf(&pauses, "%d\n", ms)
	if os.write_entire_file(config.pause_file, strings.to_string(pauses)) != nil {die("pause file")}
	if config.fixed_now == 0 {return true}
	if ms != 1000 || config.fixed_now > max(i64) - 61 {die("fixed clock pause")}
	config.fixed_now += 1
	action := config.pause_action
	config.pause_action = ""
	switch action {
	case "":
	case "cancel":  transport.cancel(&cancel)
	case "replace": put_grant(config.fixed_now + 60)
	case:           die("pause action")
	}
	return true
}

open_client :: proc(client: ^transport.Client, service: string) {
	family, found := registry.find(service)
	if !found {die("no family")}
	if code := transport.client_open(client, {hosts = family.hosts, test = &setup}); code != .None {die(transport.code_text(code))}
}

count_api_dial :: proc(_: rawptr, address: transport.Address, port: u16) {
	// Both clients dial synchronously in one command. The sign-in grant has a
	// different port, so a token renewal also fails this check.
	if address != transport.ipv4(127, 0, 0, 1) || port != grants[1].port {die("unexpected dial")}
	if api_dials == config.expected_api_dials {
		api_dials = -1 // A count above the expectation stays at the sentinel.
	} else if api_dials >= 0 {
		api_dials += 1
	}
}

trust :: proc() {
	if config.expected_api_dials != 0 {
		if config.expected_api_dials < 0 || len(config.grants) != 2 {die("dial grants")}
		token, api := config.grants[0], config.grants[1]
		max_port :: int(max(u16))
		if token.host != "oauth2.googleapis.com" || api.host != "www.googleapis.com" ||
		   token.port <= 0 || token.port > max_port || api.port <= 0 || api.port > max_port ||
		   token.port == api.port {die("dial grants")}
	}
	cert_store.init(&roots)
	for path in config.roots {
		pem, err := os.read_entire_file(path, context.allocator)
		if err != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	for g in config.grants {
		_, err := append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)})
		if err != nil {die("grants")}
	}
	setup = {grants = grants[:], roots = &roots}
	if config.expected_api_dials != 0 {setup.dialed = count_api_dial}
}

// The caller ends the watcher with canceller.stop once the command is over.
start_cancel :: proc() {
	if config.cancel_after == "" {return}
	job := canceller.Job {
		marker = config.cancel_after,
		delay = 100 * time.Millisecond,
		wait = canceller.MARKER_WAIT,
		cancel = &cancel,
	}
	if !canceller.start(&watcher, job) {die("no thread for the cancellation")}
}

make_token :: proc(value: string) -> secret.Secret {
	s, ok := secret.make_secret(value)
	if !ok {die("secret")}
	return s
}

put_grant :: proc(expires_at: i64) {
	grant := auth.Grant {
		scopes         = config.scopes,
		client_id      = "fixture-client",
		expires_at     = expires_at,
		access         = make_token(secrets.access),
		refresh_key    = make_token(secrets.refresh),
		client_private = make_token(secrets.client_private),
	}
	_, st := auth.put(&store, google.SERVICE, config.account, grant)
	secret.destroy(&grant.access)
	secret.destroy(&grant.refresh_key)
	secret.destroy(&grant.client_private)
	if st != .Ok {die(auth.status_text(st))}
}

run_command :: proc() -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {die("arena")}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	plan, prepared := calendar.prepare(config.args, allocator)
	if prepared != .Ok {
		b := strings.builder_make()
		calendar.write_usage_error(&b, prepared)
		os.write_string(os.stderr, strings.to_string(b))
		code, _ := calendar.exit_of(prepared)
		return code
	}
	if plan.help {
		os.write_string(os.stdout, calendar.USAGE)
		return 0
	}
	trust()
	sign_in_client, client: transport.Client
	open_client(&sign_in_client, google.SERVICE)
	open_client(&client, calendar.SERVICE)
	defer transport.client_close(&sign_in_client)
	defer transport.client_close(&client)
	sign_in := google.Env{store = &store, client = &sign_in_client, cancel = &cancel, now = now}
	env := calendar.Env{google_env = &sign_in, client = &client, pause = pause}
	start_cancel()
	out: [dynamic]u8
	defer delete(out)
	err := strings.builder_make()
	defer strings.builder_destroy(&err)
	code := calendar.run(&env, &plan, allocator, &out, &err)
	canceller.stop(&watcher)
	if api_dials != config.expected_api_dials {die("API dial count")}
	os.write_string(os.stderr, strings.to_string(err))
	if _, werr := os.write(os.stdout, out[:]); werr != nil {die("output")}
	return code
}

main :: proc() {
	if len(os.args) != 3 {die("usage: driver put|run <config.json>")}
	data, err := os.read_entire_file(os.args[2], context.allocator)
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}
	input: [dynamic]u8
	buf: [4096]u8
	for {
		n, rerr := os.read(os.stdin, buf[:])
		if n <= 0 || rerr != nil {break}
		append(&input, ..buf[:n])
	}
	if len(input) > 0 && json.unmarshal(input[:], &secrets) != nil {die("secrets")}
	st: auth.Status
	store, st = auth.open(config.root, true)
	if st != .Ok {die(auth.status_text(st))}
	code: int
	switch os.args[1] {
	case "put": put_grant(config.expires_at)
	case "run": code = run_command()
	case:       die("unknown operation")
	}
	auth.close(&store)
	os.exit(code)
}
