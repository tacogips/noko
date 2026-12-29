// Test driver for Google sign-in, built with the shipped configuration.
// check.py gives it one operation and one JSON file and plays the browser and
// Google. Secrets arrive on standard input only and are never printed. The
// client file is read from the path in the configuration.
package main

import "core:crypto/cert_store"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import auth "../../../odin/connectors/auth"
import canceller "../../connector_base/canceller"
import gmail "../../../odin/connectors/gmail"
import google "../../../odin/connectors/google"
import spec "../../../odin/connectors/googleservice/spec"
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
	args:        []string, // the words after "noko google"
	client_file: string,
	url_file:    string, // the browser: the URL is written here
	say_file:    string, // the record's state at each line for the user
	hold:        string, // login stops between exchange and store until it exists
	hold_ms:     int, // how long it may take to exist; 0 selects HOLD_LIMIT
	// A scripted hold in place of the clock and the wait: "release" creates the
	// marker before the last look, "never" does not. "" waits in real time.
	hold_script: string,
	need:        string,
	rejected:    u64,
	now:         i64,
	expires_at:  i64,
	scopes:      string,
	state:       string,
	cancel_ms:   int,
	program:     string,
	url:         string,
}

Secrets :: struct {
	access, refresh, client_private: string,
}

config: Config
secrets: Secrets
cancel: transport.Cancel
watcher: canceller.Watcher
store: auth.Store
client: transport.Client
roots: cert_store.Store
setup: transport.Test_Setup
grants: [dynamic]transport.Test_Grant

// A callback can end the driver with the watcher running; stop does nothing
// when there is none.
die :: proc(what: string) -> ! {
	canceller.stop(&watcher)
	fmt.eprintln("driver:", what)
	os.exit(2)
}

now :: proc(_: rawptr) -> i64 {
	return config.now != 0 ? config.now : time.time_to_unix(time.now())
}

write_private :: proc(path, text: string) {
	temporary := strings.concatenate({path, ".part"})
	if os.write_entire_file(temporary, text, os.Permissions{.Read_User, .Write_User}) != nil {die("write")}
	if os.rename(temporary, path) != nil {die("rename")}
}

open_url :: proc(_: rawptr, url: string) -> bool {
	if config.url_file == "" {return false}
	write_private(config.url_file, url)
	return true
}

said: strings.Builder

say :: proc(_: rawptr, line: string) {
	if config.url_file != "" && strings.has_prefix(line, "https://accounts.google.com/") {
		write_private(config.url_file, line)
		return
	}
	fmt.eprintln(line)
	if config.say_file == "" {return}
	sum, st := auth.inspect(&store, google.SERVICE, config.account)
	fmt.sbprintf(&said, "%v %v %d\n", st, sum.state, sum.generation)
	write_private(config.say_file, strings.to_string(said))
}

open_client :: proc(extra: []string) {
	cert_store.init(&roots)
	for path in config.roots {
		pem, err := os.read_entire_file(path, context.allocator)
		if err != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	for g in config.grants {
		append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port)})
	}
	setup = {grants = grants[:], roots = &roots}
	family, found := registry.find(google.SERVICE)
	if !found {die("no google family")}
	hosts := make([dynamic]string)
	append(&hosts, ..family.hosts)
	append(&hosts, ..extra)
	if code := transport.client_open(&client, {hosts = hosts[:], test = &setup}); code != .None {die(transport.code_text(code))}
}

environment :: proc() -> google.Env {
	return {store = &store, client = &client, cancel = &cancel, now = now, open = open_url, say = say}
}

client_config :: proc(out: ^google.Client_Config) {
	data, err := os.read_entire_file(config.client_file, context.allocator)
	if err != nil || google.client_parse(data, out) != .None {die("client file")}
}

// The caller ends the watcher with canceller.stop once the command is over.
start_cancel :: proc() {
	if config.cancel_ms == 0 {return}
	job := canceller.Job{delay = time.Duration(config.cancel_ms) * time.Millisecond, cancel = &cancel}
	if !canceller.start(&watcher, job) {die("no thread for the cancellation")}
}

request_of :: proc() -> google.Request {
	r, ok := google.cli_parse(config.args)
	if !ok {die("arguments")}
	return r
}

run_cli :: proc() -> int {
	r := request_of()
	client_data: google.Client_Config
	if r.verb == .Login {client_config(&client_data)}
	env := environment()
	start_cancel()
	out, err := strings.builder_make(), strings.builder_make()
	code := google.cli_run(&env, &r, &client_data, &out, &err)
	canceller.stop(&watcher)
	os.write_string(os.stdout, strings.to_string(out))
	os.write_string(os.stderr, strings.to_string(err))
	return code
}

HOLD_LIMIT :: 30 * time.Minute

// True once path exists. The last look is taken after the limit has passed.
// With a script the clock reads 0 and then exactly the limit, the wait between
// the two looks creates the marker or nothing, and a third look is refused.
// looks counts them.
released :: proc(path: string, limit: time.Duration, script: string) -> (found: bool, looks: int) {
	start := time.tick_now()
	for {
		looks += 1
		if script != "" && looks > 2 {return false, looks}
		elapsed := time.tick_since(start)
		if script != "" {elapsed = looks == 1 ? 0 : limit}
		late := elapsed >= limit
		if os.exists(path) {return true, looks}
		if late {return false, looks}
		switch script {
		case "":        time.sleep(10 * time.Millisecond)
		case "release": write_private(path, "")
		case "never":
		case:           die("unknown hold script")
		}
	}
}

// A sign-in in its public steps, with a stop between exchange and store.
run_hold :: proc() -> int {
	r := request_of()
	client_data: google.Client_Config
	client_config(&client_data)
	env := environment()
	s: google.Sign_In
	defer google.signin_end(&s)
	st := google.signin_begin(&s, &env, {account = r.account, needs = r.needs[:r.need_count], config = &client_data})
	for st == .Ok {
		done, polled := google.signin_poll(&s, 50 * time.Millisecond)
		st = polled
		if done {break}
	}
	if st == .Ok {st = google.signin_exchange(&s)}
	if st == .Ok {
		write_private(strings.concatenate({config.hold, ".exchanged"}), "")
		limit := config.hold_ms > 0 ? time.Duration(config.hold_ms) * time.Millisecond : HOLD_LIMIT
		found, looks := released(config.hold, limit, config.hold_script)
		// A script allows exactly two looks: before the wait and at the limit.
		counted := config.hold_script == "" || looks == 2
		if !found || !counted {
			google.signin_end(&s) // die runs no deferred release
			die(counted ? "the hold was never released" : "a scripted hold did not look twice")
		}
		result: google.Result
		st = google.signin_store(&s, &result)
		google.result_destroy(&result)
	}
	fmt.printfln(`{{"status":"%v"}}`, st)
	code, _ := google.exit_of(st)
	return code
}

sha :: proc(text: string) -> string {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, text, digest[:])
	b := strings.builder_make()
	for x in digest {fmt.sbprintf(&b, "%02x", x)}
	return strings.to_string(b)
}

run_lease :: proc(scoped := false) -> int {
	need, ok := google.need_parse(config.need)
	if !ok {die("need")}
	env := environment()
	lease: auth.Lease
	st: google.Status
	if scoped {
		role: spec.Role
		#partial switch need.access {
		case .Reader: role = .Reader
		case .Writer: role = .Writer
		case .Deleter: role = .Deleter
		case .Admin: role = .Admin
		}
		binding, found := google.service_binding(&env, config.account, role)
		if found {lease, st = google.service_lease(&env, binding, config.rejected)}
		else {st = .Scope_Missing}
	} else {
		lease, st = google.lease(&env, config.account, need, config.rejected)
	}
	defer auth.lease_destroy(&lease)
	text := strings.builder_make()
	needs := [1]google.Need{need}
	google.message(&text, st, config.account, needs[:])
	encoded, err := json.marshal(struct {
		status, message, access_sha: string,
		generation:                  u64,
	}{fmt.aprintf("%v", st), strings.to_string(text), st == .Ok ? sha(secret.expose(lease.access)) : "", lease.generation})
	if err != nil {die("marshal")}
	fmt.println(string(encoded))
	return 0
}

// Gmail as the consumer: the lease of google and the shipped read path.
run_gmail :: proc() -> int {
	env := environment()
	lease, st := google.lease(&env, config.account, {.Gmail, .Reader})
	if st != .Ok {die(fmt.aprintf("%v", st))}
	defer auth.lease_destroy(&lease)
	allowed := [?]gmail.Grant{{account = config.account, op = .Profile, readonly = true, expires = now(nil) + 100, store_read = true}}
	context_value := gmail.Context{principal = "driver", grants = allowed[:], now = now(nil)}
	read := gmail.Env{ctx = &context_value, client = &client, bearer = lease.access}
	return gmail.run(&read, {"profile", "--account", config.account})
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
	if len(os.args) != 3 {die("usage: driver <operation> <config.json>")}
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
	if os.args[1] == "launch" {
		fmt.println(google.launch(config.program, config.url) ? "true" : "false")
		return
	}
	st: auth.Status
	store, st = auth.open(config.root, true)
	if st != .Ok {die(auth.status_text(st))}
	open_client(os.args[1] == "gmail" ? []string{"gmail.googleapis.com"} : nil)
	code: int
	switch os.args[1] {
	case "cli":   code = run_cli()
	case "hold":  code = run_hold()
	case "lease": code = run_lease()
	case "service-lease": code = run_lease(true)
	case "gmail": code = run_gmail()
	case "put":   code = run_put()
	case:         die("unknown operation")
	}
	os.exit(code)
}
