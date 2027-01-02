#+build darwin
// Test driver for `noko gmail` with a sign-in, built with the shipped
// configuration. check.py gives it one operation and one JSON file and plays
// Google and Gmail on loopback. It joins the pieces as odin/cmd/noko does, with
// the test trust roots, a clock read from a file and a plain private folder.
// Secrets arrive on standard input only and are never printed.
package main

import "base:runtime"
import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../odin/connectors/auth"
import gmail "../../../odin/connectors/gmail"
import gmailcli "../../../odin/connectors/gmailcli"
import gmailwrite "../../../odin/connectors/gmailwrite"
import google "../../../odin/connectors/google"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	root:       string, // the credential store
	folder:     string, // the private folder of gmail.db
	clock_file: string, // unix seconds; the real time when absent
	roots:      []string,
	grants:     []Grant_Config,
	account:    string, // put
	scopes:     string, // put
	state:      string, // put
	expires_at: i64, // put
	args:       []string, // the words after "noko gmail"
	mailbox_trace, mailbox_reply, mailbox_fault, mailbox_bearer: string,
}

Secrets :: struct {
	access, refresh, client_private: string,
}

// Globals, so that everything borrowed from them lives until exit.
config: Config
secrets: Secrets
cancel: transport.Cancel
store: auth.Store
token_client: transport.Client
mail_client: transport.Client
roots: cert_store.Store
setup: transport.Test_Setup
grants: [dynamic]transport.Test_Grant

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(2)
}

now :: proc(_: rawptr) -> i64 {
	if config.clock_file != "" {
		if data, err := os.read_entire_file(config.clock_file, context.temp_allocator); err == nil {
			value, ok := strconv.parse_i64(strings.trim_space(string(data)))
			if !ok {die("clock")}
			return value
		}
	}
	return time.time_to_unix(time.now())
}

stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&cancel)
}

folder :: proc(_: rawptr, create: bool) -> (path: string, found, ok: bool) {
	if os.is_dir(config.folder) {return config.folder, true, true}
	if !create {return "", false, true}
	cpath := strings.clone_to_cstring(config.folder, context.temp_allocator)
	if posix.mkdir(cpath, {.IRUSR, .IWUSR, .IXUSR}) != .OK {return "", false, false}
	return config.folder, true, true
}

open_client :: proc(client: ^transport.Client, service: string) {
	family, found := registry.find(service)
	if !found {die("no family")}
	if code := transport.client_open(client, {hosts = family.hosts, test = &setup}); code != .None {die(transport.code_text(code))}
}

run_gmail :: proc() -> int {
	out, err := strings.builder_make(), strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	request, parsed := gmailcli.request_of(config.args)
	if parsed != .Ok {
		code := gmail.write_failure(&out, parsed)
		return gmailcli.print(&out, &err, code)
	}
	offline := request.op == .Digest
	if !offline {open_connections("gmail")}
	env := google.Env{store = &store, client = &token_client, cancel = &cancel, now = now}
	host := gmailcli.Host {
		google     = &env,
		client     = offline ? nil : &mail_client,
		folder     = folder,
		invocation = 10 * time.Minute,
		request    = 30 * time.Second,
	}
	code := gmailcli.run(&host, request, &out, &err)
	return gmailcli.print(&out, &err, code)
}

// Drafts and sending, in the order of odin/cmd/noko: parse and prepare before
// the signal handler and before the store is opened.
run_write :: proc() -> int {
	if gmailcli.route(config.args) == .Mailbox {return run_mailbox_fixture()}
	out, err := strings.builder_make(), strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	prepared: gmailwrite.Prepared
	defer gmailwrite.prepared_destroy(&prepared)
	request, st := gmailcli.write_request_of(config.args)
	trouble: gmailwrite.Trouble
	if st == .Ok {st, trouble = gmailwrite.prepare(request, &prepared)}
	if st != .Ok {
		code := gmailcli.write_refused(request, st, trouble, &out, &err)
		return gmailcli.print(&out, &err, code)
	}
	open_connections("gmail-write")
	env := google.Env{store = &store, client = &token_client, cancel = &cancel, now = now}
	host := gmailcli.Host {
		google     = &env,
		client     = &mail_client,
		invocation = 10 * time.Minute,
		request    = 30 * time.Second,
	}
	code := gmailcli.run_write(&host, &prepared, &out, &err)
	return gmailcli.print(&out, &err, code, code == 0 && gmailwrite.mutates(prepared.req.op))
}

// The credential store, the signal and the two clients to the loopback servers.
open_connections :: proc(service: string) {
	opened, st := auth.open(config.root, false)
	#partial switch st {
	case .Ok:     store = opened
	case .Absent:
	case:         die(auth.status_text(st))
	}
	posix.signal(.SIGINT, stop)
	cert_store.init(&roots)
	for path in config.roots {
		pem, rerr := os.read_entire_file(path, context.allocator)
		if rerr != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	for g in config.grants {
		append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)})
	}
	setup = {grants = grants[:], roots = &roots}
	open_client(&token_client, google.SERVICE)
	open_client(&mail_client, service)
}

// An absent value stays absent; a supplied one that cannot become a secret is
// refused.
supplied :: proc(value: string, out: ^secret.Secret) -> bool {
	if value == "" {return true}
	ok: bool
	out^, ok = secret.make_secret(value)
	return ok
}

// Prepares a record in the given state and reads it back: a refused step must
// not leave a case running against another record than it asked for.
run_put :: proc() -> int {
	opened, ost := auth.open(config.root, true)
	if ost != .Ok {die(auth.status_text(ost))}
	store = opened
	grant := auth.Grant{scopes = config.scopes, client_id = "fixture-client", expires_at = config.expires_at}
	built := supplied(secrets.access, &grant.access) && supplied(secrets.refresh, &grant.refresh_key) &&
	         supplied(secrets.client_private, &grant.client_private)
	generation: u64
	st := auth.Status.Invalid
	if built {generation, st = auth.put(&store, google.SERVICE, config.account, grant)}
	// The store keeps its own copy; die below runs no deferred release.
	secret.destroy(&grant.access)
	secret.destroy(&grant.refresh_key)
	secret.destroy(&grant.client_private)
	if !built {die("a supplied secret was refused")}
	if st != .Ok {die(auth.status_text(st))}
	want := auth.State.Active
	switch config.state {
	case "", "active":
	case "rejected":
		_, got := auth.acquire(&store, {
			service = google.SERVICE, account = config.account, rejected = generation,
			now = proc(_: rawptr) -> i64 {return 0},
			refresh = proc(_: rawptr, _: ^auth.Grant, _: ^auth.Refreshed) -> auth.Refresh_Result {return .Rejected},
		})
		if got != .Login_Required {die(auth.status_text(got))}
		want = .Rejected
		generation += 1
	case "revoked":
		if got := auth.revoke(&store, google.SERVICE, config.account, nil, nil); got != .Ok {die(auth.status_text(got))}
		want = .Revoked
		generation += 1
	case:
		die("unknown state")
	}
	// Login_Required alone also answers for a record that stayed active.
	sum, ist := auth.inspect(&store, google.SERVICE, config.account)
	defer auth.summary_destroy(&sum)
	if ist != .Ok || sum.state != want || sum.generation != generation {die("the staged record differs")}
	return 0
}

main :: proc() {
	// As odin/cmd/noko does, so that a closed pipe is a failed write.
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	if len(os.args) != 3 {die("usage: driver gmail|write|put|mailbox-parse <config.json>")}
	data, err := os.read_entire_file(os.args[2], context.allocator)
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}
	// Only put takes secrets; a write command may read its mail from stdin.
	input: [dynamic]u8
	if os.args[1] == "put" {
		buf: [4096]u8
		for {
			n, rerr := os.read(os.stdin, buf[:])
			if n <= 0 || rerr != nil {break}
			append(&input, ..buf[:n])
		}
	}
	if len(input) > 0 && json.unmarshal(input[:], &secrets) != nil {die("secrets")}
	code: int
	switch os.args[1] {
	case "gmail": code = run_gmail()
	case "write": code = run_write()
	case "put":   code = run_put()
	case "mailbox-parse": code = mailbox_parse_fixture()
	case:         die("unknown operation")
	}
	os.exit(code)
}
