// Argument grammar of the local package verbs. Parsing performs no I/O.
package pkgcli

import "core:fmt"
import "core:strings"

@(private)
Verb :: enum u8 {
	Init,
	Validate,
	List,
	Status,
	Pack,
	Search,
	Registry_Add,
	Registry_List,
	Registry_Index,
	Registry_Remove,
	Publish,
	Unsupported,
}

@(private)
Command :: struct {
	verb:                              Verb,
	operands:                          []string,
	json, overwrite, all, refresh:     bool,
	help, authorize_registry:          bool,
	package_name, scope, registry:     string,
	limit:                             string,
	has_name, has_registry, has_limit: bool,
	tags, backends:                    []string,
	destination, registry_url:         string,
	has_destination, has_url, check:   bool,
	registry_local_path, package_id:   string,
	branch, pr_base:                   string,
	has_local_path, has_package_id:    bool,
	has_branch, has_pr_base:           bool,
	dry_run, yes, create_pr:           bool,
}

@(private)
USAGE :: `Usage: noko package init DIR [--package-name NAME] [--overwrite] [--output text|json]
       noko package validate PATH [--output text|json]
       noko package list [--scope project|user] [--all] [--tag TAG] [--backend NAME] [--registry ID] [--limit N] [--output text|json]
       noko package status [NAME] [list options]
       noko package pack DIR [--destination FILE] [--overwrite]
       noko package search [QUERY] [--scope project|user] [--all] [--tag TAG] [--backend NAME] [--registry ID_OR_URL] [--limit N] [--output text|json]
       noko package registry add [ID [URL]] [--destination DIR] [--registry ID] [--registry-url URL] [--check]
       noko package registry list [--destination DIR] [--registry ID] [--registry-url URL] [--check] [--output text|json]
       noko package registry index ROOT [--destination FILE] [--registry ID] [--registry-url URL] [--check]
       noko package registry remove [ID] [--destination DIR] [--registry ID] [--registry-url URL] [--check]
       noko package publish SOURCE [--registry ID_OR_URL] [--registry-local-path PATH] [--package-id NAME] [--branch NAME] [--dry-run] [--yes] [--create-pr] [--pr-base NAME]
`

@(private)
REGISTRY_USAGE :: "Usage: noko package registry <add|list|remove|index> [arguments]"

// Verbs without an implementation. They are claimed so that they fail before
// any I/O instead of reaching another command family.
@(private)
unavailable :: proc(verb: string) -> bool {
	switch verb {
	case "checkout", "install", "update", "remove", "ci", "sync", "run", "temp-run": return true
	}
	return false
}

// True for exactly the verbs this package owns.
claims :: proc(verb: string) -> bool {
	switch verb {
	case "init", "validate", "list", "status", "pack", "search", "registry", "publish": return true
	}
	return unavailable(verb)
}

@(private)
parse_command :: proc(args: []string) -> (c: Command, usage: string) {
	if len(args) == 0 || !claims(args[0]) {return c, "unknown package command"}
	if unavailable(args[0]) {
		c.verb = .Unsupported
		return c, ""
	}
	switch args[0] {
	case "init": c.verb = .Init
	case "validate": c.verb = .Validate
	case "list": c.verb = .List
	case "status": c.verb = .Status
	case "pack": c.verb = .Pack
	case "search": c.verb = .Search
	case "publish": c.verb = .Publish
	}
	first := 1
	if args[0] == "registry" {
		action := args[1] if len(args) > 1 else ""
		switch action {
		case "add": c.verb = .Registry_Add
		case "list": c.verb = .Registry_List
		case "index": c.verb = .Registry_Index
		case "remove": c.verb = .Registry_Remove
		case "--help", "-h":
			c.help = true
			return c, ""
		case: return c, REGISTRY_USAGE
		}
		first = 2
	}
	configured := c.verb == .Registry_Add || c.verb == .Registry_List || c.verb == .Registry_Index || c.verb == .Registry_Remove
	reading := c.verb == .List || c.verb == .Status || c.verb == .Search
	publishing := c.verb == .Publish
	operands := make([dynamic]string)
	tags := make([dynamic]string)
	backends := make([dynamic]string)
	seen := make(map[string]bool)
	c.scope = "project"
	for i := first; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--help" || arg == "-h" {
			c.help = true
			continue
		}
		if len(arg) < 2 || arg[0] != '-' {
			append(&operands, arg)
			continue
		}
		if arg[1] != '-' {return c, fmt.aprintf("unknown option %s", arg)}
		name, attached := arg[2:], ""
		has_attached := false
		if eq := strings.index_byte(name, '='); eq >= 0 {
			name, attached, has_attached = name[:eq], name[eq + 1:], true
		}
		boolean, known := false, false
		switch name {
		case "output": known = c.verb != .Pack && c.verb != .Registry_Add && c.verb != .Registry_Index && c.verb != .Registry_Remove && !publishing
		case "package-name": known = c.verb == .Init
		case "overwrite": known, boolean = c.verb == .Init || c.verb == .Pack, true
		case "scope", "limit", "tag", "backend": known = reading
		case "registry": known = reading || configured || publishing
		case "registry-local-path", "package-id", "branch", "pr-base": known = publishing
		case "dry-run", "yes", "create-pr": known, boolean = publishing, true
		case "all", "refresh", "authorize-registry": known, boolean = reading, true
		case "destination": known = configured || c.verb == .Pack
		case "registry-url": known = configured
		case "check": known, boolean = configured, true
		}
		if !known {return c, fmt.aprintf("unknown option --%s", name)}
		if name != "tag" && name != "backend" {
			if name in seen {return c, "duplicate package option"}
			seen[name] = true
		}
		value := attached
		if boolean {
			if has_attached {return c, fmt.aprintf("option --%s takes no value", name)}
		} else if has_attached {
			if value == "" {return c, fmt.aprintf("missing value for --%s", name)}
		} else {
			if i + 1 >= len(args) || args[i + 1] == "" || strings.has_prefix(args[i + 1], "-") {
				return c, fmt.aprintf("missing value for --%s", name)
			}
			i += 1
			value = args[i]
		}
		switch name {
		case "output":
			if value != "text" && value != "json" {return c, "invalid package output format"}
			c.json = value == "json"
		case "package-name": c.package_name, c.has_name = value, true
		case "overwrite": c.overwrite = true
		case "scope": c.scope = value
		case "registry": c.registry, c.has_registry = value, true
		case "limit": c.limit, c.has_limit = value, true
		case "tag": append(&tags, value)
		case "backend": append(&backends, value)
		case "all": c.all = true
		case "refresh": c.refresh = true
		case "authorize-registry": c.authorize_registry = true
		case "destination": c.destination, c.has_destination = value, true
		case "registry-url": c.registry_url, c.has_url = value, true
		case "check": c.check = true
		case "registry-local-path": c.registry_local_path, c.has_local_path = value, true
		case "package-id": c.package_id, c.has_package_id = value, true
		case "branch": c.branch, c.has_branch = value, true
		case "pr-base": c.pr_base, c.has_pr_base = value, true
		case "dry-run": c.dry_run = true
		case "yes": c.yes = true
		case "create-pr": c.create_pr = true
		}
	}
	c.operands, c.tags, c.backends = operands[:], tags[:], backends[:]
	return c, ""
}

// Checked unsigned machine integer.
@(private)
parse_limit :: proc(text: string) -> (u64, bool) {
	if text == "" {return 0, false}
	value: u64
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {return 0, false}
		d := u64(text[i] - '0')
		if value > (max(u64) - d) / 10 {return 0, false}
		value = value * 10 + d
	}
	return value, true
}
