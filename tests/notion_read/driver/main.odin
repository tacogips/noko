// Test driver for `noko notion`: the same words and output, a private
// credential folder and a client that reaches only the loopback servers in the
// configuration.
//
// usage: driver <config.json> cli <noko notion arguments>...
//        driver <config.json> put <account> [write]        (token on standard input)
package main

import "base:runtime"
import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../odin/connectors/auth"
import notion "../../../odin/connectors/notion"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	root:   string, // the credential folder, absolute
	grants: []Grant_Config,
	roots:  []string,
}

cancel: transport.Cancel

stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&cancel)
}

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(70)
}

read_input :: proc() -> string {
	data: [dynamic]u8
	buffer: [4096]u8
	for {
		n, err := os.read(os.stdin, buffer[:])
		if n <= 0 {break}
		append(&data, ..buffer[:n])
		if err != nil {break}
	}
	return string(data[:])
}

finish :: proc(out: ^notion.Sink, code: int) -> ! {
	if out.failed {die("output")}
	os.write_string(os.stdout, strings.to_string(out.b))
	os.exit(code)
}

main :: proc() {
	if len(os.args) < 3 {die("usage")}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	config: Config
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}

	if os.args[2] == "put" {
		if len(os.args) != 4 && !(len(os.args) == 5 && os.args[4] == "write") {die("usage")}
		account := os.args[3]
		store, st := auth.open(config.root, true)
		if st != .Ok {die(auth.status_text(st))}
		access, made := secret.make_secret(strings.trim_right(read_input(), "\n"))
		if !made {die("secret")}
		_, stored := auth.put(&store, notion.SERVICE, account, {
			subject = strings.concatenate({"Workspace of ", account}),
			scopes = len(os.args) == 5 ? notion.WRITE_SCOPE : notion.READ_SCOPE,
			access = access,
		})
		if stored != .Ok {die(auth.status_text(stored))}
		os.exit(0)
	}
	// "operation <account> <name> <json>" calls the exported read, not the CLI.
	direct := os.args[2] == "operation"
	if direct ? len(os.args) != 6 : os.args[2] != "cli" {die("usage")}

	out: notion.Sink
	request: notion.Request
	if !direct {
		parsed: bool
		request, parsed = notion.cli_parse(os.args[3:])
		if !parsed {die("arguments")}
		if code, done := notion.cli_refuse(&request, &out); done {finish(&out, code)}
	}

	action: posix.sigaction_t
	action.sa_handler = stop
	posix.sigemptyset(&action.sa_mask)
	posix.sigaction(.SIGINT, &action, nil)

	token: string
	if !direct {switch request.input {
	case .None:
	case .Token:
		token = strings.trim_right(read_input(), "\r\n ")
	case .Json:
		request.json = read_input()
	}}
	if !direct {
		if code, done := notion.cli_check(&request, token, &out); done {finish(&out, code)}
	}

	login := !direct && request.verb == .Login
	store, st := auth.open(config.root, login)
	if st != .Ok && st != .Absent {die(auth.status_text(st))}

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
		grants = grants[:],
		roots = &roots,
		sleep = proc(_: rawptr, d: time.Duration) {
			fmt.eprintfln("wait %d", i64(d / time.Millisecond))
		},
	}
	family, found := registry.find(notion.SERVICE)
	if !found {die("registry")}
	client: transport.Client
	if code := transport.client_open(&client, {hosts = family.hosts, test = &setup}); code != .None {
		die(transport.code_text(code))
	}
	env := notion.Env {
		store = &store,
		client = &client,
		cancel = &cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	if direct {
		op, known := notion.operation_find(os.args[4])
		if !known {die("operation")}
		plan: notion.Plan
		if notion.plan_open(&plan, op, os.args[5]).status != .Ok {die("plan")}
		// What the caller already holds stays in front of the value.
		notion.put(&out, "prefix:")
		fault := notion.run_operation(&env, os.args[3], &plan, &out)
		notion.plan_close(&plan)
		if fault.status != .Ok {
			// The code's bytes are never written: only which of three shapes it has.
			shape := "other"
			if fault.code_n == 0 && fault.code == {} {
				shape = "none"
			} else if string(fault.code[:fault.code_n]) == "validation_error" {
				shape = "kept"
			}
			fmt.eprintfln("fault %v status=%d code=%s message=%s", fault.status, fault.http_status, shape,
				string(fault.message[:fault.message_n]))
		}
		if out.failed {die("output")}
		os.write_string(os.stdout, strings.to_string(out.b))
		os.exit(fault.status == .Ok ? 0 : 1)
	}
	code := notion.cli_run(&env, &request, token, &out)
	finish(&out, code)
}
