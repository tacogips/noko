#+build darwin
// Package webcli borrows argv, validates it before any I/O, calls the host
// adapter and owns output and exit mapping. Diagnostics are fixed strings that
// never echo arguments, paths or tokens.
package webcli

import "core:mem"
import "core:sys/posix"
import lw "../localweb"
import "../webhost"
import ins "../instances"
import we "../webeditor"
import wc "../webconfig"
import au "../authusers"

@(private)
HELP :: `Usage: noko serve [--profile NAME] [--host 127.0.0.1] [--port PORT]
       noko serve [--profile NAME] --store ROOT --scope user|project [--port PORT]
       noko serve [--store ROOT --scope S] --console-source FILE...
                  [--console-runs ROOT --console-run N ID...]
       noko serve [--profile NAME] --profile-dir ROOT [--port PORT]
       noko serve --graphql-public [--store ROOT --scope S] [--graphql-runs ROOT]
                  [--graphql-write]
                  [--graphql-console [--console-source FILE]...
                   [--console-runs ROOT --console-run N ID...]]
                  [--graphql-catalog STORE --graphql-catalog-config CONFIG
                   [--graphql-catalog-registry] [--graphql-catalog-source]
                   [--graphql-catalog-author] [--graphql-catalog-delete]
                   [--graphql-catalog-activate] [--graphql-catalog-deactivate]
                   [--graphql-catalog-consolidate]
                   [--graphql-catalog-project STORE
                    --graphql-catalog-project-config CONFIG]
                   [--graphql-catalog-bundle HANDLE=FILE]...
                   [--graphql-catalog-local-root ROOT]
                   [--graphql-catalog-consolidate-min N]
                   [--graphql-catalog-consolidate-max N]]
                  [--profile-dir ROOT [--graphql-config FIELD [OPERANDS]]...
                  [--graphql-provider OP [--actor ACTOR] [--expected-revision N]]...]
       noko serve --auth-root ROOT --auth-origin ORIGIN [--port PORT]
       noko serve --profile NAME --editor-root ROOT [--editor-write]
                  [--editor-agent AGENT --editor-agent-executable EXE
                   [--editor-agent-home DIR] [--editor-agent-model MODEL]
                   [--editor-agent-access LEVEL] [--editor-agent-deadline-ms N]]
       noko serve {status|health|overview|graphql}

Serve the loopback bootstrap, health, overview and /graphql endpoints.
Defaults are host 127.0.0.1, port 8787 and profile default. Port 0 asks the
operating system for a free port. Passkey sign-in stays unavailable unless
--auth-root and --auth-origin are both given.
--store and --scope select one private instance store for noko environment
status and reload. Both are required together and ROOT is absolute.
--console-source grants one private workflow file to the read-only console
routes (up to 16). --console-runs and --console-run assign journal N of a
private run root to instance ID (up to 16) and need a source and --store.
--profile-dir reports the desired port and enabled flag of the adopted
configuration ROOT whose active profile is NAME. It is read only and never
moves the listener.
--editor-root mounts one private project for the workflow editor and needs one
--profile. --editor-write allows copies, launches and drafts. --editor-agent
lets that agent write workflow drafts from a description. It runs with full
access unless --editor-agent-access says otherwise.
--graphql-public answers /graphql with the composite JSON schema instead of the
single typed root. It grants nothing by itself. --graphql-runs grants one
separate private session store to the session queries. --graphql-write allows
instance mutations and needs the NOKO_WEB_INSTANCE_WRITES writer.
--graphql-catalog and --graphql-catalog-config together grant read only
workflow definition history from one private catalog store and its
configuration directory. The other --graphql-catalog flags each grant one part
of the public workflow registry over that store.
--graphql-console adds the read-only consoleInstances, consoleInstance and
opsOverview queries over --store. opsOverview reads the --console-source and
--console-run grants and needs at least one source.
`
@(private)
STATUS_HELP :: "Usage: noko serve status\n\nProbe the running server's health endpoint.\n"
@(private)
HEALTH_HELP :: "Usage: noko serve health\n\nProbe the running server's health endpoint.\n"
@(private)
OVERVIEW_HELP :: "Usage: noko serve overview\n\nRequest the running server's overview.\n"
@(private)
GRAPHQL_HELP :: "Usage: noko serve graphql\n\nQuery the running server's GraphQL endpoint.\n"

// The composed resolvers of POST /graphql. Installed once before any command
// runs. Without it the route stays not found.
@(private)
graphql_adapter: webhost.Graphql

graphql_install :: proc "contextless" (adapter: webhost.Graphql) {
	graphql_adapter = adapter
}

// The agent that writes workflow drafts. Every string borrows argv.
Draft_Config :: struct {
	agent, executable, home, model, access: string,
	deadline_ms: u64,
}

// open validates the whole grant, writes its own error and returns the exit
// status. close runs after serve returned.
Draft_Adapter :: struct {
	open:  proc(config: Draft_Config, allocator: mem.Allocator) -> (drafter: webhost.Drafter, exit: int),
	close: proc(drafter: ^webhost.Drafter),
}

@(private)
draft_adapter: Draft_Adapter

draft_install :: proc "contextless" (adapter: Draft_Adapter) {
	draft_adapter = adapter
}

DRAFT_DEADLINE_MS :: 600_000

Command :: enum u8 {
	Host,
	Help,
	Probe,
}

Request :: struct {
	command: Command,
	help:    string, // text for Help
	target:  webhost.Probe_Target,
	profile: string, // borrows argv
	port:    u16,
	store:   webhost.Store, // root borrows argv; empty when not selected
	console: webhost.Console_Config, // borrows argv
	editor:  webhost.Editor_Grant, // root borrows argv; empty without a mount
	draft:   Draft_Config, // agent is empty without one
	profile_dir: string, // borrows argv; empty without a configuration grant
	quota_fd: i32, // zero without the dedicated quota mode
	graphql_public: bool,
	graphql_write:  bool,
	graphql_console: bool, // the read-only console roots
	graphql_runs:   string, // borrows argv; empty without a session grant
	graphql_catalog:        string, // borrows argv; empty without a history grant
	graphql_catalog_config: string, // borrows argv; paired with graphql_catalog
	graphql_config:         [webhost.CONFIG_GRANTS_MAX]webhost.Launch_Grant,
	graphql_config_count:   int,
	graphql_provider:       [webhost.PROVIDER_GRANTS_MAX]webhost.Launch_Grant,
	graphql_provider_count: int,
	auth:                   webhost.Auth_Config, // borrows argv; empty without the passkey opt-in
	graphql_registry:       webhost.Catalog_Launch, // borrows argv
}

// A canonical positive u64.
@(private)
parse_run_number :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || s[0] == '0' {return 0, false}
	value: u64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		digit := u64(s[i] - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}

@(private)
parse_port :: proc(s: string) -> (u16, bool) {
	if len(s) == 0 {return 0, false}
	value := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		value = value * 10 + int(s[i] - '0')
		if value > 65535 {return 0, false}
	}
	return u16(value), true
}

@(private)
BEFORE_SNAPSHOT_ERROR :: "--before-snapshot pages workflow snapshot history; use noko workflow versions --before-snapshot"

@(private)
client_before_snapshot :: proc(tail: []string) -> bool {
	for arg in tail {
		if arg == "--before-snapshot" || (len(arg) >= 18 && arg[:18] == "--before-snapshot=") {return true}
	}
	return false
}

// tail is argv after `serve`. A nonempty message is a usage error.
parse :: proc(tail: []string) -> (request: Request, message: string) {
	request = {command = .Host, profile = "default", port = 8787}
	if quota_requested(tail) {return parse_quota(tail, request)}
	if client_before_snapshot(tail) {return request, BEFORE_SNAPSHOT_ERROR}
	if len(tail) > 0 && (len(tail[0]) == 0 || tail[0][0] != '-') {
		help: string
		switch tail[0] {
		case "status": request.target, help = .Health, STATUS_HELP
		case "health": request.target, help = .Health, HEALTH_HELP
		case "overview": request.target, help = .Overview, OVERVIEW_HELP
		case "graphql": request.target, help = .Graphql, GRAPHQL_HELP
		case: return request, "unknown serve command"
		}
		if len(tail) == 2 && (tail[1] == "--help" || tail[1] == "-h") {
			request.command, request.help = .Help, help
			return request, ""
		}
		if len(tail) != 1 {return request, "unexpected probe arguments"}
		request.command = .Probe
		return request, ""
	}
	scoped := false
	profiles := 0
	// The grant that the following operand options belong to.
	grant: ^webhost.Launch_Grant
	provider_grant := false
	i := 0
	for i < len(tail) {
		arg := tail[i]
		if arg == "--help" || arg == "-h" {
			request.command, request.help = .Help, HELP
			return request, ""
		}
		flag, value := arg, ""
		attached := false
		for k in 0 ..< len(arg) {
			if arg[k] == '=' {
				flag, value, attached = arg[:k], arg[k + 1:], true
				break
			}
		}
		if arg == "--editor-write" {
			if request.editor.writable {return request, "duplicate --editor-write"}
			request.editor.writable = true
			i += 1
			continue
		}
		if arg == "--graphql-public" || arg == "--graphql-write" || arg == "--graphql-console" {
			selected: ^bool
			switch arg {
			case "--graphql-public": selected = &request.graphql_public
			case "--graphql-write": selected = &request.graphql_write
			case: selected = &request.graphql_console
			}
			if selected^ {return request, "duplicate GraphQL option"}
			selected^ = true
			i += 1
			continue
		}
		registry := &request.graphql_registry
		granted: ^bool
		switch arg {
		case "--graphql-catalog-registry": granted = &registry.registry
		case "--graphql-catalog-source": granted = &registry.source
		case "--graphql-catalog-author": granted = &registry.author
		case "--graphql-catalog-delete": granted = &registry.delete
		case "--graphql-catalog-activate": granted = &registry.activate
		case "--graphql-catalog-deactivate": granted = &registry.deactivate
		case "--graphql-catalog-consolidate": granted = &registry.consolidate
		}
		if granted != nil {
			if granted^ {return request, "duplicate GraphQL catalog option"}
			granted^ = true
			i += 1
			continue
		}
		config_operand, provider_operand := false, false
		switch flag {
		case "--directory", "--storage", "--instance", "--workflow", "--source-identity", "--workdir": config_operand = true
		case "--actor", "--expected-revision": provider_operand = true
		}
		if config_operand || provider_operand {
			if attached || i + 1 >= len(tail) || len(tail[i + 1]) == 0 {return request, "missing option value"}
			if grant == nil || provider_grant != provider_operand || grant.count + 2 > len(grant.operands) {
				return request, "a GraphQL grant operand has no matching grant"
			}
			grant.operands[grant.count], grant.operands[grant.count + 1] = arg, tail[i + 1]
			grant.count += 2
			i += 2
			continue
		}
		switch flag {
		case "--graphql-config", "--graphql-provider":
		case "--profile", "--host", "--port", "--store", "--scope", "--editor-root", "--profile-dir", "--graphql-runs", "--graphql-catalog", "--graphql-catalog-config":
		case "--auth-root", "--auth-origin":
		case "--editor-agent", "--editor-agent-executable", "--editor-agent-home", "--editor-agent-model", "--editor-agent-access", "--editor-agent-deadline-ms":
		case "--graphql-catalog-project", "--graphql-catalog-project-config", "--graphql-catalog-local-root":
		case "--graphql-catalog-bundle", "--graphql-catalog-consolidate-min", "--graphql-catalog-consolidate-max":
		case "--console-source", "--console-runs":
		case "--console-run":
			if attached || i + 2 >= len(tail) {return request, "--console-run needs a number and an instance"}
			number, number_ok := parse_run_number(tail[i + 1])
			identity := tail[i + 2]
			if !number_ok {return request, "invalid console run number"}
			if !ins.public_id(identity) {return request, "invalid console run instance"}
			if request.console.run_count == len(request.console.runs) {return request, "too many console runs"}
			for k in 0 ..< request.console.run_count {
				if request.console.runs[k].number == number {return request, "duplicate console run number"}
			}
			request.console.runs[request.console.run_count] = {number, identity}
			request.console.run_count += 1
			i += 3
			continue
		case "--server-name", "--web-root", "--working-dir", "--monitor-poll-ms", "--monitor-reattach-backoff-ms", "--monitor-ownership-retry-ms":
			return request, "this serve option is not supported"
		case: return request, "unknown serve option"
		}
		if !attached {
			i += 1
			if i >= len(tail) {return request, "missing option value"}
			value = tail[i]
		}
		if len(value) == 0 || (len(value) >= 2 && value[:2] == "--") {return request, "missing option value"}
		switch flag {
		case "--graphql-config":
			if request.graphql_config_count == len(request.graphql_config) {return request, "too many --graphql-config grants"}
			grant = &request.graphql_config[request.graphql_config_count]
			grant.name, provider_grant = value, false
			request.graphql_config_count += 1
		case "--graphql-provider":
			if request.graphql_provider_count == len(request.graphql_provider) {return request, "too many --graphql-provider grants"}
			grant = &request.graphql_provider[request.graphql_provider_count]
			grant.name, provider_grant = value, true
			request.graphql_provider_count += 1
		case "--console-source":
			if !ins.path_ok(value) {return request, "--console-source needs an absolute file"}
			if request.console.source_count == len(request.console.sources) {return request, "too many console sources"}
			for k in 0 ..< request.console.source_count {
				if request.console.sources[k] == value {return request, "duplicate --console-source"}
			}
			request.console.sources[request.console.source_count] = value
			request.console.source_count += 1
		case "--console-runs":
			if request.console.runs_root != "" {return request, "duplicate --console-runs"}
			if !ins.path_ok(value) {return request, "--console-runs needs an absolute directory"}
			request.console.runs_root = value
		case "--profile":
			if !lw.profile_valid(value) {return request, "invalid profile"}
			request.profile = value
			profiles += 1
		case "--profile-dir":
			if request.profile_dir != "" {return request, "duplicate --profile-dir"}
			if !wc.root_admitted(value) {return request, "--profile-dir needs an absolute directory"}
			request.profile_dir = value
		case "--graphql-runs":
			if request.graphql_runs != "" {return request, "duplicate --graphql-runs"}
			if !ins.path_ok(value) {return request, "--graphql-runs needs an absolute directory"}
			request.graphql_runs = value
		case "--graphql-catalog", "--graphql-catalog-config":
			target := &request.graphql_catalog if flag == "--graphql-catalog" else &request.graphql_catalog_config
			if target^ != "" {return request, "duplicate GraphQL catalog option"}
			if !ins.path_ok(value) {return request, "the GraphQL catalog options need absolute directories"}
			target^ = value
		case "--auth-root":
			if request.auth.root != "" {return request, "duplicate --auth-root"}
			if !ins.path_ok(value) {return request, "--auth-root needs an absolute directory"}
			request.auth.root = value
		case "--auth-origin":
			if request.auth.origin != "" {return request, "duplicate --auth-origin"}
			if _, ok := au.parse_origin(value); !ok {return request, "--auth-origin needs an HTTPS or HTTP localhost origin"}
			request.auth.origin = value
		case "--graphql-catalog-project", "--graphql-catalog-project-config", "--graphql-catalog-local-root":
			target := &registry.local_root
			if flag == "--graphql-catalog-project" {target = &registry.project}
			if flag == "--graphql-catalog-project-config" {target = &registry.project_config}
			if target^ != "" {return request, "duplicate GraphQL catalog option"}
			if !ins.path_ok(value) {return request, "the GraphQL catalog options need absolute directories"}
			target^ = value
		case "--graphql-catalog-bundle":
			if registry.bundle_count == len(registry.bundles) {return request, "too many GraphQL catalog bundles"}
			registry.bundles[registry.bundle_count] = value
			registry.bundle_count += 1
		case "--graphql-catalog-consolidate-min", "--graphql-catalog-consolidate-max":
			target := &registry.consolidate_min if flag == "--graphql-catalog-consolidate-min" else &registry.consolidate_max
			if target^ != 0 {return request, "duplicate GraphQL catalog option"}
			number, number_ok := parse_run_number(value)
			if !number_ok || number > 255 {return request, "invalid consolidation source bound"}
			target^ = int(number)
		case "--editor-root":
			if request.editor.root != "" {return request, "duplicate --editor-root"}
			if !ins.path_ok(value) {return request, "--editor-root needs an absolute directory"}
			request.editor.root = value
		case "--editor-agent", "--editor-agent-executable", "--editor-agent-home", "--editor-agent-model", "--editor-agent-access":
			target: ^string
			switch flag {
			case "--editor-agent": target = &request.draft.agent
			case "--editor-agent-executable": target = &request.draft.executable
			case "--editor-agent-home": target = &request.draft.home
			case "--editor-agent-model": target = &request.draft.model
			case: target = &request.draft.access
			}
			if target^ != "" {return request, "duplicate editor agent option"}
			target^ = value
		case "--editor-agent-deadline-ms":
			if request.draft.deadline_ms != 0 {return request, "duplicate editor agent option"}
			number, number_ok := parse_run_number(value)
			if !number_ok || number < 1_000 || number > 86_399_000 {return request, "--editor-agent-deadline-ms is 1000 to 86399000"}
			request.draft.deadline_ms = number
		case "--host":
			if value != lw.LOOPBACK_HOST {return request, "only --host 127.0.0.1 is supported"}
		case "--port":
			port, ok := parse_port(value)
			if !ok {return request, "invalid port"}
			request.port = port
		case "--store":
			if request.store.root != "" {return request, "duplicate --store"}
			if !ins.path_ok(value) {return request, "--store needs an absolute directory"}
			request.store.root = value
		case "--scope":
			if scoped {return request, "duplicate --scope"}
			switch value {
			case "user": request.store.scope = .User
			case "project": request.store.scope = .Project
			case: return request, "invalid scope"
			}
			scoped = true
		}
		i += 1
	}
	if (request.auth.root != "") != (request.auth.origin != "") {return request, "--auth-root and --auth-origin are used together"}
	if (request.store.root != "") != scoped {return request, "--store and --scope are used together"}
	if scoped && !ins.public_id(request.profile) {return request, "invalid profile"}
	if request.editor.writable && request.editor.root == "" {return request, "--editor-write needs --editor-root"}
	if request.editor.root != "" {
		// The mounted scope is one explicit profile.
		if profiles != 1 {return request, "--editor-root needs exactly one --profile"}
		if !we.public_id(request.profile) {return request, "invalid profile"}
	}
	if request.draft.agent == "" {
		if request.draft != {} {return request, "the editor agent options need --editor-agent"}
	} else {
		if !request.editor.writable {return request, "--editor-agent needs --editor-write"}
		if request.draft.executable == "" {return request, "--editor-agent needs --editor-agent-executable"}
		if request.draft.deadline_ms == 0 {request.draft.deadline_ms = DRAFT_DEADLINE_MS}
	}
	console := &request.console
	if (console.runs_root != "") != (console.run_count > 0) {return request, "--console-runs and --console-run are used together"}
	if console.run_count > 0 {
		if console.source_count == 0 || !scoped {return request, "console runs need a console source and --store"}
		if console.runs_root == request.store.root {return request, "console runs and instances need separate roots"}
	}
	if (request.graphql_write || request.graphql_runs != "") && !request.graphql_public {
		return request, "--graphql-runs and --graphql-write need --graphql-public"
	}
	if request.graphql_console && (!request.graphql_public || !scoped) {
		return request, "--graphql-console needs --graphql-public and --store"
	}
	if (request.graphql_catalog != "") != (request.graphql_catalog_config != "") {
		return request, "--graphql-catalog and --graphql-catalog-config are used together"
	}
	if request.graphql_catalog != "" && !request.graphql_public {return request, "--graphql-catalog needs --graphql-public"}
	if request.graphql_registry != (webhost.Catalog_Launch{}) && request.graphql_catalog == "" {
		return request, "the GraphQL catalog registry options need --graphql-catalog"
	}
	if (request.graphql_registry.project != "") != (request.graphql_registry.project_config != "") {
		return request, "--graphql-catalog-project and --graphql-catalog-project-config are used together"
	}
	if request.graphql_config_count + request.graphql_provider_count > 0 && (!request.graphql_public || request.profile_dir == "") {
		return request, "--graphql-config and --graphql-provider need --graphql-public and --profile-dir"
	}
	return request, ""
}

// A private directory reached without links and apart from every other grant of
// the public profile.
@(private)
console_root_apart :: proc(path: string, request: Request, writer: ^Writer) -> bool {
	chain: Chain
	fd, ok := walk(path, &chain)
	if !ok {return false}
	_, owned := private_dir(fd)
	close_fd(fd)
	if !owned {return false}
	others := [10]string {
		request.store.root, request.graphql_runs, request.graphql_catalog,
		request.graphql_catalog_config, request.editor.root, request.profile_dir,
		request.auth.root, request.graphql_registry.project,
		request.graphql_registry.project_config, request.graphql_registry.local_root,
	}
	for other in others {
		if !disjoint_dirs(&chain, other) {return false}
	}
	if writer == nil {return true}
	definition, _, split := split_path(writer.at.definition)
	return split && disjoint_dirs(&chain, writer.at.runs) && disjoint_dirs(&chain, definition)
}

// The run root and every source directory of the console queries.
@(private)
console_roots_ok :: proc(request: Request, writer: ^Writer) -> bool {
	console := request.console
	if console.runs_root != "" && !console_root_apart(console.runs_root, request, writer) {return false}
	for i in 0 ..< console.source_count {
		parent, _, split := split_path(console.sources[i])
		if !split || !console_root_apart(parent, request, writer) {return false}
	}
	return true
}

@(private)
report :: proc(text: string, code: int) -> int {
	_ = write_all(2, "noko serve: error: ")
	_ = write_all(2, text)
	_ = write_all(2, "\n")
	return code
}

@(private)
announce :: proc(line: string) -> bool {
	return write_all(1, line)
}

// Instance writes are off unless the operator opts in with exactly "1" and
// names a store, one definition and a separate run root. Anything else that is
// set is refused before the listener starts.
@(private)
open_writes :: proc(request: Request) -> (writer: ^Writer, ok: bool) {
	switch string(posix.getenv("NOKO_WEB_INSTANCE_WRITES")) {
	case "": return nil, true
	case "1":
	case: return nil, false
	}
	if request.store.root == "" {return nil, false}
	writer = writer_open({
		root = request.store.root,
		profile = request.profile,
		scope = request.store.scope,
		definition = string(posix.getenv("NOKO_WEB_INSTANCE_DEFINITION")),
		runs = string(posix.getenv("NOKO_WEB_INSTANCE_RUNS")),
	}, context.allocator)
	return writer, writer != nil
}

// The explicit worker opt-in. An absent variable leaves the feature off. A
// present one must name the selected profile, and the write grant needs it.
@(private)
workers_config :: proc(profile: string) -> (workers: webhost.Workers, ok: bool) {
	enable := posix.getenv("NOKO_WORKERS_PROFILE")
	write := posix.getenv("NOKO_WORKERS_WRITE_PROFILE")
	if enable != nil {
		if string(enable) != profile {return {}, false}
		workers.enabled = true
	}
	if write != nil {
		if !workers.enabled || string(write) != profile {return {}, false}
		workers.writable = true
	}
	return workers, true
}

// The explicit key settings opt-in, with the same rules as the workers one.
@(private)
settings_config :: proc(profile: string) -> (settings: webhost.Settings, ok: bool) {
	enable := posix.getenv("NOKO_SETTINGS_PROFILE")
	write := posix.getenv("NOKO_SETTINGS_WRITE_PROFILE")
	if enable != nil {
		if string(enable) != profile {return {}, false}
		settings.enabled = true
	}
	if write != nil {
		if !settings.enabled || string(write) != profile {return {}, false}
		settings.writable = true
	}
	return settings, true
}

// The explicit device authorization opt-in. An absent variable leaves the routes
// unmounted. A present one must name an absolute directory.
@(private)
device_config :: proc() -> (root: string, ok: bool) {
	value := posix.getenv("NOKO_DEVICE_AUTH_ROOT")
	if value == nil {return "", true}
	root = string(value)
	return root, ins.path_ok(root)
}

// All three strings borrow immutable compiled bytes for the serving lifetime.
@(private)
browser_document :: proc() -> webhost.Browser_Document {
	body :: #load("browser.html", string)
	#assert(len(body) > 0 && len(body) <= 15_360)
	return {body = body, script_csp = browser_script_csp, style_csp = browser_style_csp}
}

@(private)
run_host :: proc(home: string, request: Request) -> int {
	if request.quota_fd != 0 {return run_quota(home, request)}
	settings, chosen := settings_config(request.profile)
	if !chosen {return report("key settings must name the selected profile", 2)}
	device_root, rooted := device_config()
	if !rooted {return report("NOKO_DEVICE_AUTH_ROOT must be an absolute directory", 2)}
	workers, selected := workers_config(request.profile)
	if !selected {return report("worker settings must name the selected profile", 2)}
	writer, configured := open_writes(request)
	if !configured {return report("instance write authority is unavailable or ambiguous", 1)}
	defer writer_close(writer)
	console := request.console
	console.read_receipt = read_receipt
	if request.graphql_write && writer == nil {return report("--graphql-write needs the instance writer", 1)}
	if request.graphql_runs != "" && !session_root_ok(request, writer) {
		return report("the GraphQL session store is unsafe or overlaps another grant", 1)
	}
	if request.graphql_catalog != "" && !catalog_roots_ok(request, writer) {
		return report("the GraphQL catalog is unsafe or overlaps another grant", 1)
	}
	if request.graphql_console && !console_roots_ok(request, writer) {
		return report("the GraphQL console grants are unsafe or overlap another grant", 1)
	}
	drafter: webhost.Drafter
	if request.draft.agent != "" {
		if draft_adapter.open == nil {return report("no draft agent is available", 1)}
		exit: int
		drafter, exit = draft_adapter.open(request.draft, context.allocator)
		if exit != 0 {return exit}
	}
	defer if drafter.user != nil {draft_adapter.close(&drafter)}
	adapter := graphql_adapter
	adapter.config = {
		profile = request.profile,
		store = request.store,
		grants = {
			public = request.graphql_public,
			scope = .Operate if request.graphql_write else .Read,
			write = request.graphql_write,
			config = request.graphql_config,
			config_count = request.graphql_config_count,
			provider = request.graphql_provider,
			provider_count = request.graphql_provider_count,
			catalog = request.graphql_registry,
			console = request.graphql_console,
		},
	}
	if request.graphql_console {adapter.config.console = console}
	roots := &adapter.config.services.roots
	roots[.Instances] = request.store.root
	roots[.Runs] = request.graphql_runs
	roots[.Config] = request.profile_dir
	roots[.Console] = request.console.runs_root
	roots[.Catalog] = request.graphql_catalog
	adapter.config.catalog_config = request.graphql_catalog_config
	if writer != nil {roots[.Definitions] = writer.at.definition}
	// serve owns the context once it is called and releases it on every return.
	if adapter.open != nil {
		ctx, opened := adapter.open(&adapter.config, context.allocator)
		if !opened {return report("cannot mount the GraphQL schema", 1)}
		adapter.ctx = ctx
	}
	return serve_exit(webhost.serve(
		home,
		request.profile,
		request.port,
		announce,
		context.allocator,
		request.store,
		console,
		writer_writes(writer),
		request.editor,
		workers,
		request.profile_dir,
		adapter,
		request.auth,
		settings,
		device_root,
		drafter,
		browser = browser_document(),
	))
}

@(private)
serve_exit :: proc(result: webhost.Serve_Error) -> int {
	switch result {
	case .None: return 0
	case .State: return report("private server state is unavailable", 1)
	case .Entropy: return report("random generation failed", 1)
	case .Bind: return report("cannot bind the loopback port", 1)
	case .Publish: return report("cannot publish server state", 1)
	case .Announce: return report("cannot announce readiness", 1)
	case .Listener: return report("listener failed", 1)
	case .Cleanup: return report("cannot clean up server state", 1)
	case .Control: return report("cannot own the private control socket", 1)
	case .Console: return report("cannot validate the console grants", 1)
	case .Workers: return report("cannot create the local worker pool", 1)
	case .Configuration: return report("cannot validate the configuration grant", 1)
	case .Auth: return report("cannot open the passkey store", 1)
	case .Settings: return report("cannot open the private settings store", 1)
	case .Device: return report("cannot open the device authorization store", 1)
	}
	return 1
}

@(private)
report_status :: proc(status: int) -> int {
	digits: [3]u8 = {u8('0' + status / 100 % 10), u8('0' + status / 10 % 10), u8('0' + status % 10)}
	_ = write_all(2, "noko serve: error: HTTP ")
	_ = write_all(2, string(digits[:]))
	_ = write_all(2, "\n")
	return 1
}

@(private)
run_probe :: proc(home: string, target: webhost.Probe_Target) -> int {
	body, status, err := webhost.probe(home, target)
	defer delete(body)
	switch err {
	case .None:
		if !write_all(1, string(body)) || !write_all(1, "\n") {return report("writing the result failed", 1)}
		return 0
	case .State: return report("server state is missing or invalid", 1)
	case .Out_Of_Memory: return report("out of memory", 1)
	case .Refused: return report("connection to the server failed", 1)
	case .Timeout: return report("probe response timed out", 1)
	case .Invalid_Response: return report("invalid probe response", 1)
	case .Status: return report_status(status)
	}
	return 1
}

// Entry for `noko serve ...`. Help exits 0, usage errors 2, failures 1.
process_main :: proc(tail: []string) -> int {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	if len(tail) > 0 && tail[0] == "client" && !quota_requested(tail) {
		if client_before_snapshot(tail) {return report(BEFORE_SNAPSHOT_ERROR, 2)}
		return client_main(tail[1:])
	}
	if len(tail) > 0 && tail[0] == "--account-console" && !quota_requested(tail) {
		if client_before_snapshot(tail) {return report(BEFORE_SNAPSHOT_ERROR, 2)}
		return account_main(tail[1:])
	}
	request, message := parse(tail)
	if message != "" {return report(message, 2)}
	if request.command == .Help {
		if request.help == QUOTA_HELP {return quota_help()}
		if !write_all(1, request.help) {return report("writing the result failed", 1)}
		return 0
	}
	if request.quota_fd != 0 && !quota_environment_clear() {
		return report("quota serve excludes environment resource grants", 2)
	}
	home := string(posix.getenv("HOME"))
	if len(home) == 0 || home[0] != '/' {return report("HOME must be an absolute directory", 1)}
	if request.command == .Probe {return run_probe(home, request.target)}
	return run_host(home, request)
}
