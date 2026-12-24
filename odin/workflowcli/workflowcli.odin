// The argument grammar of the historical direct workflow verbs. Pure. Request
// strings borrow argv. See docs/migration/noko-legacy-workflowcli-compatibility.md.
package workflowcli

import "core:mem"
import "core:strconv"
import "core:strings"

Verb :: enum u8 {
	List,
	Show,
	Update,
	Delete,
	Import,
	Export,
}

Scope :: enum u8 {
	Auto,
	User,
	Project,
}

Output :: enum u8 {
	Text,
	Json,
	Jsonl,
	Table,
}

Source_Kind :: enum u8 {
	User,
	Package,
}

Activation :: enum u8 {
	Any,
	Active,
	Deactivated,
}

Refusal :: enum u8 {
	None,
	Removed_Flag,
	Usage,
	Forbidden,
	Id_Mismatch,
	Missing,
	Ownership,
	Stale_Revision,
}

Request :: struct {
	verb:                  Verb,
	id, path:              string,
	query:                 string,
	has_query:             bool,
	source:                Source_Kind,
	has_source:            bool,
	package_name:          string,
	has_package:           bool,
	description:           string,
	has_description:       bool,
	scope:                 Scope,
	activation:            Activation,
	output:                Output,
	compact:               bool,
	expected_revision:     i64,
	has_expected_revision: bool,
	paths:                 []string, // import only, owned by the parse allocator
	file, dir:             string,
	has_file, has_dir:     bool,
	overwrite:             bool,
}

@(private)
REMOVED_SUFFIX :: " has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands"

@(private)
VERB_NAMES := [Verb]string {
	.List   = "list",
	.Show   = "show",
	.Update = "update",
	.Delete = "delete",
	.Import = "import",
	.Export = "export",
}

@(private)
Flag :: enum u8 {
	Source,
	Package,
	Scope,
	Activation,
	Description,
	Output,
	Compact,
	Expected_Revision,
	Origin_Id,
	File,
	Dir,
	Overwrite,
}

@(private)
FLAG_NAMES := [Flag]string {
	.Source            = "source",
	.Package           = "package",
	.Scope             = "scope",
	.Activation        = "activation",
	.Description       = "description",
	.Output            = "output",
	.Compact           = "compact",
	.Expected_Revision = "expected-revision",
	.Origin_Id         = "origin-id",
	.File              = "file",
	.Dir               = "dir",
	.Overwrite         = "overwrite",
}

@(private)
VERB_FLAGS := [Verb]bit_set[Flag] {
	.List   = {.Source, .Package, .Scope, .Activation, .Description, .Output},
	.Show   = {.Compact, .Scope, .Output},
	.Update = {.Expected_Revision, .Scope, .Origin_Id, .Output},
	.Delete = {.Scope, .Origin_Id, .Output},
	.Import = {.Overwrite, .Output},
	.Export = {.File, .Dir, .Compact, .Scope, .Output},
}

@(private)
verb_named :: proc "contextless" (word: string) -> (Verb, bool) {
	for name, verb in VERB_NAMES {
		if name == word {
			return verb, true
		}
	}
	return .List, false
}

// Only the direct verbs handled here. `restore` belongs to the version grammar.
claims :: proc "contextless" (args: []string) -> bool {
	if len(args) == 0 {
		return false
	}
	_, known := verb_named(args[0])
	return known
}

// The message for the first removed flag in args, in either spelling. restore
// keeps the version grammar, which does not name the attached spelling.
removed_flag_diagnostic :: proc(args: []string, a: mem.Allocator) -> (diagnostic: string, found: bool) {
	for token in args {
		if !strings.has_prefix(token, "--") {
			continue
		}
		name := token[2:]
		if attached := strings.index_byte(name, '='); attached >= 0 {
			name = name[:attached]
		}
		if !removed_flag(name) {
			continue
		}
		return strings.concatenate({"--", name, REMOVED_SUFFIX}, a), true
	}
	return "", false
}

@(private)
removed_flag :: proc "contextless" (name: string) -> bool {
	switch name {
	case "workflow-definition-dir", "session-store", "mutable", "exclude-mutable":
		return true
	}
	return false
}

@(private)
positional_limit :: proc "contextless" (verb: Verb) -> int {
	return 2 if verb == .Update else 1
}

@(private)
usage :: proc(a: mem.Allocator, parts: ..string) -> (Refusal, string) {
	return .Usage, strings.concatenate(parts, a)
}

// args starts at the verb. A refusal carries a diagnostic owned by a or static.
parse :: proc(args: []string, a: mem.Allocator) -> (request: Request, refusal: Refusal, diagnostic: string) {
	if len(args) == 0 {
		return {}, .Usage, "missing workflow command"
	}
	verb, known := verb_named(args[0])
	if !known {
		return {}, .Usage, "unsupported workflow command"
	}
	request.verb = verb
	positionals: [2]string
	count := 0
	// Import takes any number of paths.
	paths := make([dynamic]string, a)
	for i := 1; i < len(args); i += 1 {
		token := args[i]
		if len(token) < 2 || token[0] != '-' {
			if verb == .Import {
				append(&paths, token)
				continue
			}
			if count >= positional_limit(verb) {
				refusal, diagnostic = usage(a, "invalid workflow ", args[0], " arguments")
				return
			}
			positionals[count] = token
			count += 1
			continue
		}
		if token[1] != '-' || len(token) == 2 {
			refusal, diagnostic = usage(a, "invalid workflow ", args[0], " arguments")
			return
		}
		name := token[2:]
		attached := strings.index_byte(name, '=')
		if attached >= 0 {
			name = name[:attached]
		}
		if removed_flag(name) {
			return {}, .Removed_Flag, strings.concatenate({"--", name, REMOVED_SUFFIX}, a)
		}
		if attached >= 0 {
			refusal, diagnostic = usage(a, "invalid workflow ", args[0], " arguments")
			return
		}
		flag: Flag
		found := false
		for known_name, candidate in FLAG_NAMES {
			if known_name == name && candidate in VERB_FLAGS[verb] {
				flag, found = candidate, true
			}
		}
		if !found {
			refusal, diagnostic = usage(a, "unsupported option --", name)
			return
		}
		if flag == .Compact {
			request.compact = true
			continue
		}
		if flag == .Overwrite {
			request.overwrite = true
			continue
		}
		if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {
			refusal, diagnostic = usage(a, "--", name, " requires a value")
			return
		}
		i += 1
		value := args[i]
		switch flag {
		case .Compact, .Overwrite, .Origin_Id:
		// The origin ID is accepted for callers and never selects a workflow.
		case .File:
			request.file, request.has_file = value, true
		case .Dir:
			request.dir, request.has_dir = value, true
		case .Source:
			switch value {
			case "user":
				request.source = .User
			case "package":
				request.source = .Package
			case:
				return {}, .Usage, "invalid --source (expected user|package)"
			}
			request.has_source = true
		case .Package:
			request.package_name, request.has_package = value, true
		case .Scope:
			switch value {
			case "auto":
				request.scope = .Auto
			case "user":
				request.scope = .User
			case "project":
				request.scope = .Project
			case:
				return {}, .Usage, "invalid --scope (expected auto|user|project)"
			}
		case .Activation:
			switch value {
			case "active":
				request.activation = .Active
			case "deactivated":
				request.activation = .Deactivated
			case:
				return {}, .Usage, "invalid --activation (expected active|deactivated)"
			}
		case .Description:
			request.description, request.has_description = value, true
		case .Output:
			switch {
			case value == "text":
				request.output = .Text
			case value == "json":
				request.output = .Json
			case value == "jsonl" && verb == .List:
				request.output = .Jsonl
			case value == "table" && verb == .List:
				request.output = .Table
			case:
				return {}, .Usage, "invalid output format"
			}
		case .Expected_Revision:
			revision, ok := strconv.parse_i64(value, 10)
			if !ok {
				return {}, .Usage, "invalid --expected-revision"
			}
			if revision < 1 {
				return {}, .Usage, "--expected-revision must be >= 1"
			}
			request.expected_revision, request.has_expected_revision = revision, true
		}
	}
	switch verb {
	case .List:
		if count == 1 {
			request.query, request.has_query = positionals[0], true
		}
	case .Show, .Delete:
		if count != 1 {
			return {}, .Usage, "missing workflow id"
		}
		request.id = positionals[0]
	case .Update:
		if count != 2 {
			return {}, .Usage, "workflow update requires 2 positional argument(s)"
		}
		request.id, request.path = positionals[0], positionals[1]
	case .Import:
		if len(paths) == 0 {
			return {}, .Usage, "workflow import requires at least one path"
		}
		request.paths = paths[:]
	case .Export:
		if count != 1 {
			return {}, .Usage, "missing workflow id"
		}
		if request.has_file && request.has_dir {
			return {}, .Usage, "--file and --dir cannot be combined"
		}
		request.id = positionals[0]
	}
	return request, .None, ""
}
