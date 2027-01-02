package workflowconvert

import "core:mem"
import "core:strings"

USAGE :: `usage: noko workflow convert PATH... [--base PATH]... [--dir DIR] [--output text|json]

Converts Rust workflow folders (JSON, straight chains of agent steps) into
noko-plan-1 definitions. Without --dir it only reports. PATH is a JSON file, a
folder with workflow.json, or a folder scanned one level deep. --base takes the
same forms and supplies parents only.
`

// Said when a diagnostic cannot be built.
USAGE_REFUSED :: "workflow convert: invalid command line"

// An empty diagnostic means success, so a failed join must not return one.
@(private = "file")
usage_error :: proc(a: mem.Allocator, parts: ..string) -> string {
	text, err := strings.concatenate(parts, a)
	return text if err == nil && text != "" else USAGE_REFUSED
}

// diagnostic is "" on success. a is an arena.
parse_args :: proc(args: []string, a: mem.Allocator) -> (command: Command, diagnostic: string) {
	if len(args) == 1 && args[0] == "--help" {
		return {help = true}, ""
	}
	paths := make([dynamic]string, a)
	bases := make([dynamic]string, a)
	dir_seen, output_seen, flags_done := false, false, false
	for i := 0; i < len(args); i += 1 {
		token := args[i]
		if flags_done || !strings.has_prefix(token, "--") {
			if _, err := append(&paths, token); err != nil {
				return {}, "workflow convert: not enough memory"
			}
			continue
		}
		if token == "--" {
			flags_done = true
			continue
		}
		name, value := token, ""
		has_value := false
		if equals := strings.index_byte(token, '='); equals >= 0 {
			name, value, has_value = token[:equals], token[equals + 1:], true
		}
		if name != "--base" && name != "--dir" && name != "--output" {
			return {}, usage_error(a, "workflow convert: unsupported option ", name)
		}
		if !has_value {
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {
				return {}, usage_error(a, "workflow convert: ", name, " needs a value")
			}
			i += 1
			value = args[i]
		}
		if value == "" {
			return {}, usage_error(a, "workflow convert: ", name, " needs a value")
		}
		switch name {
		case "--base":
			if _, err := append(&bases, value); err != nil {
				return {}, "workflow convert: not enough memory"
			}
		case "--dir":
			if dir_seen {
				return {}, "workflow convert: --dir is given twice"
			}
			dir_seen = true
			command.dir = value
		case "--output":
			if output_seen {
				return {}, "workflow convert: --output is given twice"
			}
			output_seen = true
			switch value {
			case "text":
			case "json":
				command.json = true
			case:
				return {}, "workflow convert: --output is text or json"
			}
		}
	}
	if len(paths) == 0 {
		return {}, "workflow convert: at least one PATH is required"
	}
	// lifetime: both arrays belong to the arena a.
	command.paths, command.bases = paths[:], bases[:]
	return command, ""
}
