package main

// Argument grammar and host wiring of the package store verbs. Parsing performs
// no I/O. Package validation stays with pkgcli and is injected as a service.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import connector_github "../../connectors/github"
import transport "../../connectors/transport"
import pdfcli "../../pdfcli"
import pkgcli "../../pkgcli"
import store "../../pkgstore"
import pkglocal "../../pkgstore/local"
import reg "../../pkgregistry"

PACKAGE_STORE_USAGE :: `Usage: noko package install [SOURCE|URL] [--source SOURCE] [--locked] [--overwrite] [--no-dependencies] [REGISTRY]
       noko package ci [NAME] [--source SOURCE] [--no-dependencies] [REGISTRY]
       noko package update NAME|URL [--dry-run] [--local-path DIR] [--registry-local-path DIR]
       noko package remove NAME
       noko package checkout NAME [--destination DIR] [--overwrite]
       noko package checkout URL [--overwrite]
       noko package sync [--scope user|project|all]
       noko package run TARGET [--store DIR] [--input FILE] [GRANT]
       noko package temp-run PATH [--store DIR] [--input FILE] [GRANT]
Common: [--scope project|user] [--working-dir DIR] [--output text|json]
URL: https://github.com/OWNER/REPO[/tree/REF/PATH], public repositories only
REGISTRY: [--registry ID] [--registry-url URL] [--local-path DIR] [--registry-local-path DIR]
GRANT: --authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]
`

Package_Store_Command :: struct {
	options:     pkglocal.Options,
	working_dir: string,
	help:        bool,
}

package_store_verb :: proc(word: string) -> (store.Verb, bool) {
	switch word {
	case "install": return .Install, true
	case "ci": return .Ci, true
	case "update": return .Update, true
	case "remove": return .Remove, true
	case "checkout": return .Checkout, true
	case "sync": return .Sync, true
	case "run": return .Run, true
	case "temp-run": return .Temp_Run, true
	}
	return .Install, false
}

package_store_claims :: proc(word: string) -> bool {
	_, claimed := package_store_verb(word)
	return claimed
}

// Whether a verb accepts a long option, and whether that option takes a value.
package_store_option :: proc(verb: store.Verb, name: string) -> (known, valued: bool) {
	runs := verb == .Run || verb == .Temp_Run
	replays := verb == .Install || verb == .Ci
	switch name {
	case "--scope", "--working-dir", "--output": return true, true
	case "--source": return replays, true
	case "--locked": return verb == .Install, false
	case "--overwrite": return verb == .Install || verb == .Checkout, false
	case "--no-dependencies": return replays, false
	case "--registry", "--registry-url": return replays, true
	case "--local-path", "--registry-local-path": return replays || verb == .Update, true
	case "--dry-run": return verb == .Update, false
	case "--destination": return verb == .Checkout, true
	case "--store", "--input", "--claude", "--workdir", "--home", "--model": return runs, true
	case "--authorize-launch": return runs, false
	}
	return false, false
}

// args starts with the verb. The result borrows args and allocates the grant.
package_store_parse :: proc(args: []string, allocator := context.allocator) -> (c: Package_Store_Command, usage: string) {
	if len(args) == 0 {return c, "unknown package command"}
	verb, claimed := package_store_verb(args[0])
	if !claimed {return c, "unknown package command"}
	c.options.verb = verb
	grant := make([dynamic]string, allocator)
	seen := make([dynamic]string, context.temp_allocator)
	operands := 0
	operand := ""
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--help" || arg == "-h" {
			c.help = true
			continue
		}
		if !strings.has_prefix(arg, "-") {
			operand = arg
			operands += 1
			continue
		}
		known, valued := package_store_option(verb, arg)
		if !known {return c, "unknown package option"}
		for prior in seen {
			if prior == arg {return c, "duplicate package option"}
		}
		append(&seen, arg)
		value := ""
		if valued {
			if i + 1 >= len(args) || args[i + 1] == "" || strings.has_prefix(args[i + 1], "-") {return c, "missing package option value"}
			i += 1
			value = args[i]
		}
		switch arg {
		case "--scope": c.options.scope = value
		case "--working-dir": c.working_dir = value
		case "--output":
			if value != "text" && value != "json" {return c, "invalid package output format"}
			c.options.json = value == "json"
		case "--source":
			// ci keeps --source as a pin selector beside its NAME operand.
			c.options.source = value
		case "--locked": c.options.locked = true
		case "--overwrite": c.options.overwrite = true
		case "--no-dependencies": c.options.no_dependencies = true
		case "--registry": c.options.registry = value
		case "--registry-url": c.options.registry_url = value
		case "--local-path", "--registry-local-path":
			if c.options.local_path != "" {return c, "duplicate package option"}
			c.options.local_path = value
		case "--dry-run": c.options.dry_run = true
		case "--destination": c.options.destination = value
		case "--store": c.options.run_store = value
		case "--input": c.options.input = value
		case "--authorize-launch": append(&grant, arg)
		case "--claude", "--workdir", "--home", "--model": append(&grant, arg, value)
		}
	}
	c.options.grant = grant[:]
	c.options.target = operand
	if c.help {return c, ""}
	if operands > 1 {return c, "unexpected package argument"}
	switch verb {
	case .Install:
		if operands == 1 && c.options.source != "" {return c, "expected one package source"}
		if c.options.source != "" {c.options.target, c.options.source = c.options.source, ""}
		if c.options.target == "" && !c.options.locked {return c, "expected one package source"}
	case .Update, .Remove, .Checkout, .Run, .Temp_Run:
		if operands != 1 {return c, "expected one package argument"}
	case .Sync:
		if operands != 0 {return c, "unexpected package argument"}
	case .Ci:
	}
	return c, ""
}

Package_Store_Host :: struct {
	cwd, home: string,
	// lifetime: package_store_main owns the client, opens it on the first
	// download and closes it after pkglocal.run returns. The host is never
	// copied, so the client keeps its address.
	client:    transport.Client,
	connected: bool,
}

// A refusal of the package service without its command prefix.
package_service_reason :: proc(text: string) -> string {
	return strings.clone(strings.trim_suffix(strings.trim_prefix(text, "package: "), "\n"))
}

package_validate_service :: proc(ctx: rawptr, path: string) -> (v: pkglocal.Validated, err: string) {
	host := (^Package_Store_Host)(ctx)
	result := pkgcli.run({"validate", path, "--output", "json"}, host.cwd, host.home)
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return v, package_service_reason(result.err)}
	parsed, problem := json.parse(transmute([]u8)result.out, .JSON, true)
	object, is_object := parsed.(json.Object)
	if problem != nil || !is_object {return v, "unreadable package validation"}
	name, named := object["name"].(json.String)
	version, versioned := object["version"].(json.String)
	digest, digested := object["digest"].(json.String)
	if !named || !versioned || !digested {return v, "unreadable package validation"}
	return pkglocal.Validated{strings.clone(name), strings.clone(version), strings.clone(digest)}, ""
}

// The installed join of one scope: lockfile, receipts, digests and dependencies.
package_verify_service :: proc(ctx: rawptr, scope: string) -> string {
	host := (^Package_Store_Host)(ctx)
	result := pkgcli.run({"list", "--scope", scope}, host.cwd, host.home)
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return package_service_reason(result.err)}
	return ""
}

// The heap allocator, not the arena of the command: the transport starts a
// guard thread and the client outlives that arena.
package_github_service :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string {
	host := (^Package_Store_Host)(ctx)
	if !host.connected {
		if !connector_github.open(&host.client, nil, runtime.heap_allocator()) {
			return connector_github.message({status = .Unsupported})
		}
		host.connected = true
	}
	result := connector_github.fetch(&host.client, source, revision, path)
	if result.status == .Ok {return ""}
	return connector_github.message(result)
}

package_real_path :: proc(path: string) -> (string, bool) {
	buf: [posix.PATH_MAX]u8
	if posix.realpath(strings.clone_to_cstring(path, context.temp_allocator), raw_data(buf[:])) == nil {return "", false}
	return strings.clone(string(cstring(raw_data(buf[:])))), true
}

// NOKO_DB_PATH wins. Its existing parent is resolved once.
package_database_path :: proc(configured, home: string) -> string {
	if configured == "" {
		return "" if home == "" else strings.concatenate({home, "/", pkglocal.DATABASE_NAME})
	}
	if configured[0] != '/' {return ""}
	slash := strings.last_index_byte(configured, '/')
	parent, resolved := package_real_path(configured[:max(slash, 1)])
	if !resolved {return configured}
	return strings.concatenate({parent, configured[slash:]})
}

package_store_main :: proc(args: []string) -> int {
	command, usage := package_store_parse(args)
	if usage != "" {
		_ = pdfcli.write_all(.Err, fmt.tprintf("package: %s\n", usage))
		return 2
	}
	if command.help {
		return 0 if pdfcli.write_all(.Out, PACKAGE_STORE_USAGE) else 1
	}
	cwd, found := package_real_path(command.working_dir if command.working_dir != "" else ".")
	if !found {
		_ = pdfcli.write_all(.Err, "package: cannot resolve the working directory\n")
		return 1
	}
	home := ""
	if typed := string(posix.getenv("HOME")); strings.has_prefix(typed, "/") {
		if resolved, ok := package_real_path(typed); ok {home = resolved}
	}
	host := Package_Store_Host{cwd = cwd, home = home}
	defer if host.connected {transport.client_close(&host.client)}
	environment := pkglocal.Env{cwd, home, package_database_path(string(posix.getenv("NOKO_DB_PATH")), home)}
	services := pkglocal.Services {
		ctx          = &host,
		validate     = package_validate_service,
		verify_scope = package_verify_service,
		github       = package_github_service,
	}
	result := pkglocal.run(command.options, environment, services)
	defer pkglocal.outcome_destroy(&result)
	if !pdfcli.write_all(.Out, result.out) {
		_ = pdfcli.write_all(.Err, "package: writing the result failed\n")
		return 1
	}
	_ = pdfcli.write_all(.Err, result.err)
	return result.code
}
