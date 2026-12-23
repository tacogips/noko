#+build darwin
package eventvalidationcli

// The events validate route. Read order is configuration, event file, then the
// catalog only for a clean configuration with rules and an admitted scope.
// Reports are one JSON line on stdout. Infrastructure failures print one
// bounded line on stderr and publish no report.

import "core:c"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import catalog "../catalog"
import ev "../eventvalidation"
import es "../eventschedules"
import esf "../eventschedulefile"
import pdfcli "../pdfcli"

// Supplied by the CLI host, which owns the catalog environment and grants.
Catalog_Host :: struct {
	open_root:  proc() -> (catalog.Verified_Root, bool),
	close_root: proc(root: catalog.Verified_Root),
}

@(private)
USAGE :: "Usage: noko events validate [--scope user|project|auto|all] [--output json|jsonl|text|table]\n" +
	"Checks events.json and its rule workflows offline. Exit 0 is clean, 1 reports diagnostics.\n" +
	"--dry-run, --read-only, --event-file, --file, --mock-scenario, --runtime-environment-channel,\n" +
	"--limit and --status are accepted and have no effect.\n"

@(private)
Rule_Ref :: struct {
	id, workflow: string,
}

@(private)
Report :: struct {
	diagnostics: [dynamic]string,
	rules:       [dynamic]Rule_Ref,
	root:        string,
	failed:      bool, // an allocation failed
}

@(private)
report_destroy :: proc(r: ^Report) {
	for text in r.diagnostics {
		delete(text)
	}
	for rule in r.rules {
		delete(rule.id)
		delete(rule.workflow)
	}
	delete(r.diagnostics)
	delete(r.rules)
}

// Takes a copy of the joined parts.
@(private)
note :: proc(r: ^Report, parts: []string) -> bool {
	text, err := strings.concatenate(parts, context.allocator)
	if err != nil {
		r.failed = true
		return false
	}
	if _, append_err := append(&r.diagnostics, text); append_err != nil {
		delete(text)
		r.failed = true
		return false
	}
	return true
}

@(private)
collect_diagnostic :: proc(diagnostic: es.Diagnostic, user: rawptr) -> bool {
	return note((^Report)(user), {diagnostic.message, diagnostic.subject})
}

@(private)
collect_config :: proc(config: ^es.Config, user: rawptr) {
	r := (^Report)(user)
	if !es.each_diagnostic(config, r.root, collect_diagnostic, user) {
		r.failed = true
		return
	}
	if len(r.diagnostics) != 0 {
		return
	}
	for rule in config.rules {
		id, id_err := strings.clone(rule.id)
		workflow, workflow_err := strings.clone(rule.workflow)
		if id_err != nil || workflow_err != nil {
			delete(id)
			delete(workflow)
			r.failed = true
			return
		}
		if _, err := append(&r.rules, Rule_Ref{id, workflow}); err != nil {
			delete(id)
			delete(workflow)
			r.failed = true
			return
		}
	}
}

// The result is allocated with the temporary allocator.
@(private)
environment :: proc(key: string) -> string {
	value, _ := os.lookup_env_alloc(key, context.temp_allocator)
	return value
}

@(private)
join :: proc(parts: []string) -> string {
	text, err := strings.concatenate(parts, context.temp_allocator)
	return "" if err != nil else text
}

// The historical locator. An explicit invalid location is refused.
@(private)
config_directory :: proc() -> (string, bool) {
	if xdg := environment("XDG_CONFIG_HOME"); xdg != "" {
		if !absolute_ok(xdg) {
			return "", false
		}
		return join({xdg, "/noko"}), true
	}
	home := environment("HOME")
	if !absolute_ok(home) {
		return "", false
	}
	return join({home, "/.config/noko"}), true
}

// The selected event root. false refuses the configuration.
@(private)
event_root :: proc(directory: string) -> (string, bool) {
	configured := ""
	fd, found := open_directory(directory)
	#partial switch found {
	case .Ok:
		defer _ = posix.close(posix.FD(fd))
		data, read := read_private(fd, "config.toml", context.temp_allocator)
		#partial switch read {
		case .Ok:
			parsed, ok := parse_config(string(data), context.temp_allocator)
			if !ok {
				return "", false
			}
			configured = parsed
		case .Absent:
		case:
			return "", false
		}
	case .Absent:
	case:
		return "", false
	}
	if configured != "" {
		return configured, true
	}
	home := environment("HOME")
	if !absolute_ok(home) {
		return "", false
	}
	return join({home, "/.noko/nokoapp/events"}), true
}

@(private)
rejected :: proc(r: ^Report, text: string) -> ev.Config_Status {
	return .Rejected if note(r, {text}) else .Failed
}

// Reads ROOT/events.json and fills the report.
@(private)
check_events :: proc(r: ^Report) -> ev.Config_Status {
	fd, found := open_directory(r.root)
	if found != .Ok {
		return rejected(r, "cannot read event configuration")
	}
	defer _ = posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !es.root_admitted(meta_of(st)) {
		return rejected(r, "cannot read event configuration")
	}
	data, read := read_private(fd, "events.json")
	switch read {
	case .Ok:
	case .Absent, .Unsafe:
		return rejected(r, "cannot read event configuration")
	case .Too_Large:
		return rejected(r, "invalid event configuration")
	case .Out_Of_Memory:
		return .Failed
	}
	// Ownership of data passes to the call.
	switch esf.visit_bytes(data, collect_config, r) {
	case .Invalid:
		return rejected(r, "invalid event configuration")
	case .Out_Of_Memory:
		return .Failed
	case .Ok:
	}
	if r.failed {
		return .Failed
	}
	return .Rejected if len(r.diagnostics) != 0 else .Clean
}

@(private)
directory_identity :: proc(path: string) -> (Identity, bool) {
	fd, found := open_directory(path)
	if found != .Ok {
		return {}, false
	}
	defer _ = posix.close(posix.FD(fd))
	return identity_of(fd)
}

// The authority directory is the current project's .noko. A host project
// variable that names another directory makes the binding ambiguous.
@(private)
is_project_authority :: proc(authority: Identity) -> bool {
	cwd := i32(posix.open(".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if cwd < 0 {
		return false
	}
	defer _ = posix.close(posix.FD(cwd))
	here, here_ok := identity_of(cwd)
	if !here_ok {
		return false
	}
	if path := environment("NOKO_CATALOG_PROJECT"); path != "" {
		named, ok := directory_identity(path)
		if !ok || named != here {
			return false
		}
	}
	if text := environment("NOKO_CATALOG_PROJECT_FD"); text != "" {
		number, parsed := strconv.parse_int(text, 10)
		if !parsed || number < 3 || number > int(max(c.int)) {
			return false
		}
		named, ok := identity_of(i32(number))
		if !ok || named != here {
			return false
		}
	}
	local := i32(posix.openat(posix.FD(cwd), ".noko", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if local < 0 {
		return false
	}
	defer _ = posix.close(posix.FD(local))
	found, ok := identity_of(local)
	return ok && found == authority
}

@(private)
resolution_of :: proc(state: catalog.Reference_State) -> ev.Resolution {
	switch state {
	case .Unresolved:
		return .Unresolved
	case .Live:
		return .Live
	case .Absent:
		return .Absent
	case .Deactivated:
		return .Deactivated
	case .Refused:
		return .Refused
	}
	return .Unresolved
}

@(private)
MISS_TEXT := [ev.Miss]string {
	.None             = "",
	.Unknown_Workflow = ": unknown workflow",
	.Deactivated      = ": workflow is deactivated",
	.Not_Admitted     = ": workflow admission failed",
}

// Returns a static failure text, empty when the batch closed.
@(private)
resolve_rules :: proc(m: ^ev.Machine, r: ^Report, scope: ev.Scope, directory: string, host: Catalog_Host) -> string {
	root, opened := host.open_root()
	if !opened {
		ev.fail(m)
		return "catalog failed"
	}
	defer host.close_root(root)
	is_project, is_personal := false, false
	if scope != .Auto {
		authority := Identity{root.config_device, root.config_inode}
		personal, ok := directory_identity(directory)
		is_personal = ok && personal == authority
		is_project = is_project_authority(authority)
	}
	if !ev.authorize(m, ev.scope_admitted(scope, is_project, is_personal)) {
		return "scope not admitted"
	}
	ids, ids_err := make([]string, len(r.rules))
	defer delete(ids)
	states, states_err := make([]catalog.Reference_State, len(r.rules))
	defer delete(states)
	if ids_err != nil || states_err != nil {
		ev.fail(m)
		return "out of memory"
	}
	for rule, i in r.rules {
		ids[i] = rule.workflow
	}
	batch := catalog.resolve_references(root, ids, states, context.allocator)
	ev.open(m, batch == .None)
	if batch != .None {
		return "out of memory" if batch == .Out_Of_Memory else "catalog failed"
	}
	for state, i in states {
		miss := ev.resolve(m, i, resolution_of(state))
		if miss != .None && !note(r, {"rule ", r.rules[i].id, MISS_TEXT[miss]}) {
			ev.fail(m)
			return "out of memory"
		}
	}
	ev.close(m, true)
	return "" if ev.publishable(m^) else "catalog failed"
}

@(private)
put :: proc(out: ^[dynamic]u8, text: string) -> bool {
	_, err := append(out, text)
	return err == nil
}

@(private)
put_quoted :: proc(out: ^[dynamic]u8, text: string) -> bool {
	digits := "0123456789abcdef"
	put(out, `"`) or_return
	start := 0
	for i in 0 ..< len(text) {
		b := text[i]
		if b >= 0x20 && b != '"' && b != '\\' {
			continue
		}
		put(out, text[start:i]) or_return
		start = i + 1
		switch b {
		case '"':
			put(out, `\"`) or_return
		case '\\':
			put(out, `\\`) or_return
		case '\n':
			put(out, `\n`) or_return
		case '\r':
			put(out, `\r`) or_return
		case '\t':
			put(out, `\t`) or_return
		case '\b':
			put(out, `\b`) or_return
		case '\f':
			put(out, `\f`) or_return
		case:
			escape := [6]u8{'\\', 'u', '0', '0', digits[b >> 4], digits[b & 15]}
			put(out, string(escape[:])) or_return
		}
	}
	put(out, text[start:]) or_return
	return put(out, `"`)
}

@(private)
render :: proc(out: ^[dynamic]u8, diagnostics: []string) -> bool {
	put(out, `{"diagnostics":[`) or_return
	for text, i in diagnostics {
		if i != 0 {
			put(out, ",") or_return
		}
		put_quoted(out, text) or_return
	}
	return put(out, "]}\n")
}

@(private)
complain :: proc(reason: string) {
	_ = pdfcli.write_all(.Err, "noko: error: events validate: ")
	_ = pdfcli.write_all(.Err, reason)
	_ = pdfcli.write_all(.Err, "\n")
}

// args is the whole tail after `events`. Returns the process exit status.
run :: proc(args: []string, host: Catalog_Host) -> int {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	m: ev.Machine
	options, reason := parse_args(args)
	ev.parse(&m, reason == "")
	if reason != "" {
		complain(reason)
		return ev.publish(&m, true)
	}
	if options.help {
		return 0 if pdfcli.write_all(.Out, USAGE) else 1
	}

	r: Report
	defer report_destroy(&r)
	status := ev.Config_Status.Failed
	failure := "configuration refused"
	directory, located := config_directory()
	if located {
		root, admitted := event_root(directory)
		if admitted {
			r.root = root
			status = check_events(&r)
			failure = "out of memory"
		}
	}
	ev.load(&m, status, len(r.rules))
	if m.phase == .Scoped {
		failure = resolve_rules(&m, &r, options.scope, directory, host)
	}
	if !ev.publishable(m) {
		complain(failure)
		return ev.publish(&m, false)
	}
	out: [dynamic]u8
	defer delete(out)
	if !render(&out, r.diagnostics[:]) {
		ev.fail(&m)
		complain("out of memory")
		return ev.publish(&m, false)
	}
	written := pdfcli.write_all(.Out, string(out[:]))
	if !written {
		complain("writing the result failed")
	}
	return ev.publish(&m, written)
}
