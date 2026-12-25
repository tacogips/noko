// Test driver for the package store verbs over GitHub addresses: the store of
// `noko package` with a GitHub client that may reach only the loopback servers
// named in the configuration. Every other name has no address. Package
// validation goes through pkgcli, as in the command.
//
// usage: driver <config.json> VERB [TARGET] [--overwrite] [--dry-run] [--json]
//               [--no-dependencies] [--locked] [--source S]
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import connector_github "../../../odin/connectors/github"
import transport "../../../odin/connectors/transport"
import pkgcli "../../../odin/pkgcli"
import store "../../../odin/pkgstore"
import pkglocal "../../../odin/pkgstore/local"
import reg "../../../odin/pkgregistry"

Grant_Config :: struct {
	host: string,
	port: int,
}

Config :: struct {
	cwd, home, db: string,
	grants:        []Grant_Config,
	roots:         []string,
}

Host :: struct {
	cwd, home: string,
	client:    transport.Client, // lifetime: main owns it for the whole run
}

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(70)
}

resolver :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	return 0
}

reason :: proc(text: string) -> string {
	return strings.clone(strings.trim_suffix(strings.trim_prefix(text, "package: "), "\n"))
}

validate_service :: proc(ctx: rawptr, path: string) -> (v: pkglocal.Validated, err: string) {
	host := (^Host)(ctx)
	result := pkgcli.run({"validate", path, "--output", "json"}, host.cwd, host.home)
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return v, reason(result.err)}
	parsed, problem := json.parse(transmute([]u8)result.out, .JSON, true)
	object, is_object := parsed.(json.Object)
	if problem != nil || !is_object {return v, "unreadable package validation"}
	name, named := object["name"].(json.String)
	version, versioned := object["version"].(json.String)
	digest, digested := object["digest"].(json.String)
	if !named || !versioned || !digested {return v, "unreadable package validation"}
	return pkglocal.Validated{strings.clone(name), strings.clone(version), strings.clone(digest)}, ""
}

verify_service :: proc(ctx: rawptr, scope: string) -> string {
	host := (^Host)(ctx)
	result := pkgcli.run({"list", "--scope", scope}, host.cwd, host.home)
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return reason(result.err)}
	return ""
}

github_service :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string {
	host := (^Host)(ctx)
	result := connector_github.fetch(&host.client, source, revision, path)
	if result.status == .Ok {return ""}
	return connector_github.message(result)
}

verb_of :: proc(word: string) -> store.Verb {
	switch word {
	case "install": return .Install
	case "ci": return .Ci
	case "update": return .Update
	case "checkout": return .Checkout
	case "remove": return .Remove
	}
	die("verb")
}

main :: proc() {
	if len(os.args) < 3 {die("usage")}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	config: Config
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}

	options := pkglocal.Options{verb = verb_of(os.args[2])}
	for i := 3; i < len(os.args); i += 1 {
		switch os.args[i] {
		case "--overwrite": options.overwrite = true
		case "--dry-run": options.dry_run = true
		case "--json": options.json = true
		case "--no-dependencies": options.no_dependencies = true
		case "--locked": options.locked = true
		case "--source":
			if i + 1 >= len(os.args) {die("source")}
			i += 1
			options.source = os.args[i]
		case:
			if strings.has_prefix(os.args[i], "-") || options.target != "" {die("argument")}
			options.target = os.args[i]
		}
	}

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
			fmt.eprintfln("dialed %d.%d.%d.%d:%d", a.b[0], a.b[1], a.b[2], a.b[3], port)
		},
	}
	host := Host{cwd = config.cwd, home = config.home}
	if !connector_github.open(&host.client, &setup) {die("client")}

	services := pkglocal.Services {
		ctx          = &host,
		validate     = validate_service,
		verify_scope = verify_service,
		github       = github_service,
	}
	result := pkglocal.run(options, {config.cwd, config.home, config.db}, services)
	os.write_string(os.stdout, result.out)
	os.write_string(os.stderr, result.err)
	code := result.code
	pkglocal.outcome_destroy(&result)
	transport.client_close(&host.client)
	os.exit(code)
}
