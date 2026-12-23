// The argument grammar of the historical scanner. Every string borrows argv.
package definitioncli

import "core:mem"
import "core:strings"

Action :: enum u8 {
	History,
	Show,
	Diff,
	Update,
	Restore,
	Import,
	Export,
	Versions,
	Version_Show,
	Version_Diff,
	Version_Restore,
}

Option :: enum u8 {
	Actor,
	Actor_Kind,
	Evidence,
	Expected_Revision,
	Expected_Version,
	History_Retention,
	Output,
	Reason,
	Request_Id,
	Version,
	Field,
	Limit,
	From,
	To,
	To_Source,
	Patch,
	File,
	From_File,
	Before_Snapshot,
	Authored,
	Dry_Run,
	Force,
	Overwrite,
	Yes,
}

Options :: bit_set[Option]

@(private)
OPTION_NAMES := [Option]string {
	.Actor             = "actor",
	.Actor_Kind        = "actor-kind",
	.Evidence          = "evidence",
	.Expected_Revision = "expected-revision",
	.Expected_Version  = "expected-version",
	.History_Retention = "history-retention",
	.Output            = "output",
	.Reason            = "reason",
	.Request_Id        = "request-id",
	.Version           = "version",
	.Field             = "field",
	.Limit             = "limit",
	.From              = "from",
	.To                = "to",
	.To_Source         = "to-source",
	.Patch             = "patch",
	.File              = "file",
	.From_File         = "from-file",
	.Before_Snapshot   = "before-snapshot",
	.Authored          = "authored",
	.Dry_Run           = "dry-run",
	.Force             = "force",
	.Overwrite         = "overwrite",
	.Yes               = "yes",
}

SWITCHES :: Options{.Authored, .Dry_Run, .Force, .Overwrite, .Yes}

@(private)
WRITE_OPTIONS :: Options{.Actor, .Actor_Kind, .Evidence, .Expected_Revision, .Expected_Version, .History_Retention, .Reason, .Dry_Run, .Yes}

VERSIONS_DEFAULT_LIMIT :: 100
VERSIONS_MAX_LIMIT :: 1000

Output :: enum u8 {
	Text,
	Json,
	Table,
}

// operands are the workflow name and then the version IDs.
Command :: struct {
	action:        Action,
	operands:      [3]string,
	operand_count: int,
	given:         Options,
	values:        [Option]string,
	output:        Output,
	limit:         int,
}

applicable :: proc "contextless" (action: Action) -> Options {
	switch action {
	case .History:
		return {.Output, .Limit}
	case .Show:
		return {.Output, .Version, .Field, .Authored}
	case .Diff:
		return {.Output, .From, .To, .To_Source}
	case .Update:
		return WRITE_OPTIONS + {.Output, .Request_Id, .Patch, .File, .From_File}
	case .Restore:
		return WRITE_OPTIONS + {.Output, .Request_Id, .Version}
	case .Import:
		return WRITE_OPTIONS + {.Output, .Request_Id, .From_File, .Force}
	case .Export:
		return WRITE_OPTIONS + {.Output, .To, .File, .Version, .Overwrite}
	case .Versions:
		return {.Output, .Limit, .Before_Snapshot}
	case .Version_Show, .Version_Diff:
		return {.Output}
	case .Version_Restore:
		return {.Output, .Yes}
	}
	return {}
}

// The definition verbs this grammar owns. The older explicit verbs stay with
// their own stricter parsers.
definition_action :: proc "contextless" (word: string) -> (Action, bool) {
	switch word {
	case "history":
		return .History, true
	case "show":
		return .Show, true
	case "diff":
		return .Diff, true
	case "update":
		return .Update, true
	case "restore":
		return .Restore, true
	case "import":
		return .Import, true
	case "export":
		return .Export, true
	}
	return .History, false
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
option_named :: proc "contextless" (name: string) -> (Option, bool) {
	for known, option in OPTION_NAMES {
		if known == name {
			return option, true
		}
	}
	return .Actor, false
}

@(private)
joined :: proc(a: mem.Allocator, parts: ..string) -> string {
	return strings.concatenate(parts, a)
}

@(private)
Token_Kind :: enum {
	Positional,
	Flag,
	Invalid,
}

// Short flags, attached values and the terminator are refused.
@(private)
classify :: proc(token: string) -> (Token_Kind, string) {
	if len(token) < 2 || token[0] != '-' {
		return .Positional, token
	}
	if len(token) == 2 || token[1] != '-' || strings.index_byte(token, '=') >= 0 {
		return .Invalid, token
	}
	return .Flag, token[2:]
}

@(private)
removed_message :: proc(name: string, a: mem.Allocator) -> string {
	return joined(a, "--", name, " has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands")
}

@(private)
set_output :: proc(command: ^Command, value: string, table: bool) -> bool {
	switch value {
	case "text":
		command.output = .Text
	case "json":
		command.output = .Json
	case "table":
		if !table {
			return false
		}
		command.output = .Table
	case:
		return false
	}
	return true
}

// args follow `workflow definition ACTION`. A non empty diagnostic is a usage
// error.
parse_definition :: proc(word: string, args: []string, a: mem.Allocator) -> (command: Command, diagnostic: string) {
	action, known := definition_action(word)
	if !known {
		return {}, joined(a, "unknown definition action ", word)
	}
	command.action = action
	for i := 0; i < len(args); i += 1 {
		kind, text := classify(args[i])
		if kind == .Positional {
			if command.operand_count == 1 {
				return {}, "invalid definition arguments"
			}
			command.operands[0] = text
			command.operand_count = 1
			continue
		}
		if kind == .Invalid {
			return {}, "invalid definition arguments"
		}
		if removed_flag(text) {
			return {}, removed_message(text, a)
		}
		option, found := option_named(text)
		if !found || option not_in applicable(action) {
			return {}, joined(a, "--", text, " is not applicable to definition ", word)
		}
		command.given += {option}
		if option in SWITCHES {
			continue
		}
		if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "-") {
			return {}, joined(a, "--", text, " requires a value")
		}
		i += 1
		command.values[option] = args[i]
		if option == .Output && !set_output(&command, args[i], true) {
			return {}, "invalid output format"
		}
	}
	if command.operand_count != 1 {
		return {}, "missing workflow"
	}
	return command, ""
}

@(private)
parse_limit :: proc "contextless" (text: string) -> (int, bool) {
	body := text[1:] if len(text) > 1 && text[0] == '+' else text
	if len(body) == 0 {
		return 0, false
	}
	n := 0
	for i in 0 ..< len(body) {
		c := body[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
		if n > VERSIONS_MAX_LIMIT {
			return 0, false
		}
	}
	return n, n >= 1
}

// word is `versions` itself or the word after `version`, and args follow it.
parse_versions :: proc(word: string, args: []string, a: mem.Allocator) -> (command: Command, diagnostic: string) {
	known := true
	required := 0
	switch word {
	case "versions":
		command.action, required = .Versions, 1
	case "show":
		command.action, required = .Version_Show, 2
	case "restore":
		command.action, required = .Version_Restore, 2
	case "diff":
		command.action, required = .Version_Diff, 3
	case:
		known = false
	}
	command.limit = VERSIONS_DEFAULT_LIMIT
	positionals := 0
	for i := 0; i < len(args); i += 1 {
		kind, text := classify(args[i])
		if kind == .Positional {
			if positionals < len(command.operands) {
				command.operands[positionals] = text
			}
			positionals += 1
			continue
		}
		if kind == .Invalid {
			return {}, "invalid version arguments"
		}
		if removed_flag(text) {
			return {}, removed_message(text, a)
		}
		if text == "yes" && word == "restore" {
			command.given += {.Yes}
			continue
		}
		if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "-") {
			return {}, joined(a, "--", text, " requires a value")
		}
		i += 1
		value := args[i]
		option, found := option_named(text)
		if !found || option == .Yes || !known || option not_in applicable(command.action) {
			return {}, joined(a, "unsupported option --", text)
		}
		command.given += {option}
		command.values[option] = value
		#partial switch option {
		case .Limit:
			limit, ok := parse_limit(value)
			if !ok {
				return {}, "invalid limit"
			}
			command.limit = limit
		case .Output:
			if !set_output(&command, value, false) {
				return {}, "invalid output format"
			}
		}
	}
	if !known {
		return {}, "invalid version command"
	}
	if positionals != required {
		digit := [1]u8{u8('0' + required)}
		return {}, joined(a, "expected ", string(digit[:]), " positional argument(s)")
	}
	command.operand_count = positionals
	return command, ""
}
