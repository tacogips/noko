package main

// Argument grammar and host wiring of the package store verbs. Parsing performs
// no I/O. Package validation stays with pkgcli and is injected as a service.

import "base:runtime"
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
	case "--authorize-registry": return replays || verb == .Update, false
	}
	return false, false
}

// args starts with the verb. The result borrows args and allocates the grant.
package_store_parse :: proc(args: []string, allocator := context.allocator) -> (c: Package_Store_Command, usage: string) {
	if len(args) == 0 {return c, "unknown package command"}
	verb, claimed := package_store_verb(args[0])
	if !claimed {return c, "unknown package command"}
	c.options.verb = verb
	for arg in args[1:] {
		if arg == "--authorize-registry" || strings.has_prefix(arg, "--authorize-registry=") {
			for candidate in args[1:] {
				if candidate == "--help" || candidate == "-h" {c.help = true; return c, ""}
			}
			break
		}
	}
	grant, grant_error := make([dynamic]string, allocator)
	if grant_error != nil {return c, "out of memory"}
	defer delete(grant)
	seen, seen_error := make([dynamic]string, context.temp_allocator)
	if seen_error != nil {return c, "out of memory"}
	defer delete(seen)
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
		if _, seen_append := append(&seen, arg); seen_append != nil {return c, "out of memory"}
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
		case "--authorize-registry": c.options.authorize_registry = true
		case "--authorize-launch":
			if _, grant_append := append(&grant, arg); grant_append != nil {return c, "out of memory"}
		case "--claude", "--workdir", "--home", "--model":
			if _, grant_append := append(&grant, arg, value); grant_append != nil {return c, "out of memory"}
		}
	}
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
	if len(grant) > 0 {
		exact, copy_error := make([]string, len(grant), allocator)
		if copy_error != nil {return c, "out of memory"}
		copy(exact, grant[:])
		c.options.grant = exact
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
	// Tests replace the download; nil uses the client.
	download:  proc(source: reg.Github_Source, revision, path: string) -> connector_github.Result,
	// Tests replace the package service call; nil runs pkgcli.
	command:   proc(args: []string, cwd, home: string, allocator: runtime.Allocator) -> pkgcli.Outcome,
	// Tests replace the snapshot; nil runs pkgcli.
	snapshot:  proc(path, cwd: string, allocator: runtime.Allocator) -> (pkgcli.Snapshot, string),
	// Tests replace the scope verification; nil runs pkgcli.
	scope:     proc(scope, cwd, home: string, allocator: runtime.Allocator) -> (pkgcli.Verified_Scope, string),
}

// One package service call of this host.
package_service_call :: proc(host: ^Package_Store_Host, args: []string) -> pkgcli.Outcome {
	if host.command != nil {return host.command(args, host.cwd, host.home, context.allocator)}
	return pkgcli.run(args, host.cwd, host.home)
}

package_validate_service :: proc(ctx: rawptr, path: string) -> (v: pkglocal.Validated, err: string) {
	result := package_service_call((^Package_Store_Host)(ctx), {"validate", path, "--output", "json"})
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return v, pkglocal.service_reason(result.err)}
	return pkglocal.validated_result(result.out)
}

@(private = "file")
package_workflows :: proc(taken: []pkgcli.Snapshot_Workflow) -> ([]pkglocal.Workflow, bool) {
	workflows, failed := make([]pkglocal.Workflow, len(taken))
	if failed != nil {return nil, false}
	for w, i in taken {workflows[i] = {w.id, w.path, w.bytes}}
	return workflows, true
}

// The verified installations of one scope with their definition bytes.
package_verified_service :: proc(ctx: rawptr, scope: string) -> (v: pkglocal.Scope_Evidence, err: string) {
	host := (^Package_Store_Host)(ctx)
	taken: pkgcli.Verified_Scope
	if host.scope != nil {
		taken, err = host.scope(scope, host.cwd, host.home, context.allocator)
	} else {
		taken, err = pkgcli.verified_scope(scope, host.cwd, host.home)
	}
	if err != "" {return v, err}
	return package_scope_evidence(taken)
}

package_verified_held_service :: proc(ctx: rawptr, scope: string, guard: i32) -> (pkglocal.Scope_Evidence, string) {
	host := (^Package_Store_Host)(ctx)
	taken, err := pkgcli.verified_scope_guarded(scope, host.cwd, host.home, guard)
	if err != "" {return {}, err}
	return package_scope_evidence(taken)
}

@(private = "file")
package_scope_evidence :: proc(taken: pkgcli.Verified_Scope) -> (v: pkglocal.Scope_Evidence, err: string) {
	packages, failed := make([]pkglocal.Verified_Package, len(taken.packages))
	if failed != nil {return v, "out of memory"}
	for p, i in taken.packages {
		workflows, ok := package_workflows(p.workflows)
		if !ok {return v, "out of memory"}
		packages[i] = {p.name, p.version, workflows}
	}
	return {taken.lock_name, taken.lock_bytes, packages}, ""
}

// The validated facts and definition bytes of one directory, from one sample.
package_snapshot_service :: proc(ctx: rawptr, path: string) -> (v: pkglocal.Package_Snapshot, err: string) {
	host := (^Package_Store_Host)(ctx)
	taken: pkgcli.Snapshot
	if host.snapshot != nil {
		taken, err = host.snapshot(path, host.cwd, context.allocator)
	} else {
		taken, err = pkgcli.snapshot(path, host.cwd)
	}
	if err != "" {return v, err}
	workflows, ok := package_workflows(taken.workflows)
	if !ok {return v, "out of memory"}
	v.validated = {taken.name, taken.version, taken.digest}
	v.dependencies, v.requirements, v.workflows = taken.dependencies, taken.requirements, workflows
	return v, ""
}

// The installed join of one scope: lockfile, receipts, digests and dependencies.
package_verify_service :: proc(ctx: rawptr, scope: string) -> string {
	result := package_service_call((^Package_Store_Host)(ctx), {"list", "--scope", scope})
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return pkglocal.service_reason(result.err)}
	return ""
}

// The heap allocator, not the arena of the command: the transport starts a
// guard thread and the client outlives that arena.
package_github_service :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string {
	result := package_github_fetch((^Package_Store_Host)(ctx), source, revision, path)
	if result.status == .Ok {return ""}
	return package_github_refusal(result)
}

// The same download with the publication bit of the connector, which does not
// depend on the memory of its message.
package_github_download_service :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> pkglocal.Download {
	result := package_github_fetch((^Package_Store_Host)(ctx), source, revision, path)
	if result.status == .Ok {return {}}
	return {package_github_refusal(result), result.published}
}

package_github_fetch :: proc(host: ^Package_Store_Host, source: reg.Github_Source, revision, path: string) -> connector_github.Result {
	if host.download != nil {return host.download(source, revision, path)}
	if !host.connected {
		if !connector_github.open_public(&host.client, runtime.heap_allocator()) {return {status = .Unsupported}}
		host.connected = true
	}
	return connector_github.fetch(&host.client, source, revision, path)
}

// "" would report success, so a refusal whose message cannot be made still has
// a text.
package_github_refusal :: proc(result: connector_github.Result) -> string {
	text := connector_github.message(result)
	return text if text != "" else pkglocal.GITHUB_FAILED
}

package_real_path :: proc(path: string, missing: ^bool = nil) -> (string, bool) {
	if missing != nil {missing^ = false}
	if strings.index_byte(path, 0) >= 0 {return "", false}
	name, name_error := strings.clone_to_cstring(path, context.temp_allocator)
	if name_error != nil {return "", false}
	buf: [posix.PATH_MAX]u8
	if posix.realpath(name, raw_data(buf[:])) == nil {
		if missing != nil {missing^ = posix.get_errno() == .ENOENT}
		return "", false
	}
	resolved, copy_error := strings.clone(string(cstring(raw_data(buf[:]))))
	return resolved, copy_error == nil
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
	watch := registry_watch(args)
	defer registry_unwatch(watch)
	return package_store_process(args, registry_service(&registry_interrupt))
}

package_store_process :: proc(args: []string, registry: reg.Service) -> int {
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
		snapshot     = package_snapshot_service,
		verified     = package_verified_service,
		verify_scope = package_verify_service,
		github       = package_github_service,
		github_download = package_github_download_service,
		registry = registry,
	}
	result := pkglocal.run(command.options, environment, services)
	defer pkglocal.outcome_destroy(&result)
	return package_store_emit(result)
}

// Writes one reply: the report, then the diagnosis. result is borrowed.
package_store_emit :: proc(result: pkglocal.Outcome, output := Command_Output{}) -> int {
	if !command_write(output, .Out, result.out) {
		_ = command_write(output, .Err, "package: writing the result failed\n")
		return 1
	}
	_ = command_write(output, .Err, result.err)
	return result.code
}
