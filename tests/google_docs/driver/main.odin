// Test driver for `noko gdocs`, built with the shipped configuration. check.py
// gives it one operation and one JSON file and plays Google on loopback TLS
// servers. Secrets arrive on standard input only and are never printed.
//
//   driver put <config.json>   prepares a credential record
//   driver run <config.json>   cli_parse and run with the arguments of the file
package main

import "base:runtime"
import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import auth "../../../odin/connectors/auth"
import canceller "../../connector_base/canceller"
import google "../../../odin/connectors/google"
import googledocs "../../../odin/connectors/googledocs"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	root:        string,
	roots:       []string,
	grants:      []Grant_Config,
	account:     string,
	args:        []string, // the words after "noko gdocs"
	cancel_file: string, // the command is cancelled once this file exists
	clock_file:  string, // a case-local marker advances the fixture clock by one second
	scopes:      string,
	state:       string,
	expires_at:  i64,
	fail_step:   string, // a step of saving a download that fails: close, publish or sync_dir; "reserve" refuses the output its memory
}

Secrets :: struct {
	access, refresh, client_private: string,
}

config: Config
secrets: Secrets
cancel: transport.Cancel
watcher: canceller.Watcher
store: auth.Store
token_client, api_client: transport.Client
roots: cert_store.Store
setup: transport.Test_Setup
grants: [dynamic]transport.Test_Grant

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(2)
}

open_clients :: proc() {
	cert_store.init(&roots)
	for path in config.roots {
		pem, err := os.read_entire_file(path, context.allocator)
		if err != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	for g in config.grants {
		if _, err := append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)}); err != nil {
			die("memory")
		}
	}
	setup = {grants = grants[:], roots = &roots}
	signin, signin_found := registry.find(google.SERVICE)
	family, family_found := registry.find("googledocs")
	if !signin_found || !family_found {die("no family")}
	if code := transport.client_open(&token_client, {hosts = signin.hosts, test = &setup}); code != .None {
		die(transport.code_text(code))
	}
	if code := transport.client_open(&api_client, {hosts = family.hosts, test = &setup}); code != .None {
		die(transport.code_text(code))
	}
}

// The caller ends the watcher with canceller.stop once the command is over.
start_cancel :: proc() {
	if config.cancel_file == "" {return}
	job := canceller.Job{marker = config.cancel_file, wait = canceller.MARKER_WAIT, cancel = &cancel}
	if !canceller.start(&watcher, job) {die("no thread for the cancellation")}
}

write_all :: proc(file: ^os.File, text: string) {
	rest := text
	for len(rest) > 0 {
		n, err := os.write_string(file, rest)
		if err != nil || n <= 0 {die("write")}
		rest = rest[n:]
	}
}

// Refuses every request for memory.
no_memory :: proc(_: rawptr, mode: runtime.Allocator_Mode, _, _: int, _: rawptr, _: int, _ := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

fail_close :: proc(_: rawptr, step: transport.Save_Step) -> bool {return step != .Close}
fail_publish :: proc(_: rawptr, step: transport.Save_Step) -> bool {return step != .Publish}
fail_sync :: proc(_: rawptr, step: transport.Save_Step) -> bool {return step != .Sync_Dir}

run_command :: proc() -> int {
	out, err: strings.Builder
	code: int
	request, parsed := googledocs.cli_parse(config.args)
	if parsed != .Ok {
		code = googledocs.report_parse(parsed, &err)
	} else {
		signin_env := google.Env {
			store = &store,
			client = &token_client,
			cancel = &cancel,
			now = proc(_: rawptr) -> i64 {
				if config.clock_file == "" {return time.time_to_unix(time.now())}
				return os.exists(config.clock_file) ? 1_700_000_001 : 1_700_000_000
			},
		}
		env := googledocs.Env{google = &signin_env, client = &api_client, cancel = &cancel}
		switch config.fail_step {
		case "":
		case "reserve":  out.buf.allocator = {procedure = no_memory}
		case "close":    env.save_probe = {at = fail_close}
		case "publish":  env.save_probe = {at = fail_publish}
		case "sync_dir": env.save_probe = {at = fail_sync}
		case:            die("unknown step")
		}
		start_cancel()
		code = googledocs.run(&env, &request, &out, &err)
		canceller.stop(&watcher)
	}
	write_all(os.stdout, strings.to_string(out))
	write_all(os.stderr, strings.to_string(err))
	return code
}

make_token :: proc(value: string) -> secret.Secret {
	s, ok := secret.make_secret(value)
	if !ok {die("secret")}
	return s
}

// Prepares a record in the given state.
run_put :: proc() -> int {
	grant := auth.Grant {
		scopes         = config.scopes,
		client_id      = "fixture-client",
		expires_at     = config.expires_at,
		access         = make_token(secrets.access),
		refresh_key    = make_token(secrets.refresh),
		client_private = make_token(secrets.client_private),
	}
	_, st := auth.put(&store, google.SERVICE, config.account, grant)
	if st != .Ok {die(auth.status_text(st))}
	if config.state == "revoked" {
		if got := auth.revoke(&store, google.SERVICE, config.account, nil, nil); got != .Ok {die(auth.status_text(got))}
	}
	return 0
}

main :: proc() {
	if len(os.args) != 3 {die("usage: driver <operation> <config.json>")}
	data, err := os.read_entire_file(os.args[2], context.allocator)
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}
	input: [dynamic]u8
	buf: [4096]u8
	for {
		n, rerr := os.read(os.stdin, buf[:])
		if n <= 0 || rerr != nil {break}
		if added, aerr := append(&input, ..buf[:n]); aerr != nil || added != n {die("memory")}
	}
	if len(input) > 0 && json.unmarshal(input[:], &secrets) != nil {die("secrets")}
	st: auth.Status
	store, st = auth.open(config.root, true)
	if st != .Ok {die(auth.status_text(st))}
	open_clients()
	code: int
	switch os.args[1] {
	case "run": code = run_command()
	case "put": code = run_put()
	case:       die("unknown operation")
	}
	os.exit(code)
}
