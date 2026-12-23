// Host of `noko events validate`: arguments, historical configuration, the
// private event file, catalog lookup and the report. It writes nothing, starts
// nothing and follows no configured resource.
package eventvalidationcli

import "core:strings"
import ev "../eventvalidation"

Options :: struct {
	scope: ev.Scope,
	help:  bool,
}

@(private)
Name :: enum u8 {
	Scope,
	Output,
	Event_File,
	File,
	Mock_Scenario,
	Runtime_Environment_Channel,
	Limit,
	Status,
}

@(private)
NAMES := [Name]string {
	.Scope                       = "scope",
	.Output                      = "output",
	.Event_File                  = "event-file",
	.File                        = "file",
	.Mock_Scenario               = "mock-scenario",
	.Runtime_Environment_Channel = "runtime-environment-channel",
	.Limit                       = "limit",
	.Status                      = "status",
}

@(private)
is_long :: proc(arg: string) -> bool {
	return strings.has_prefix(arg, "--")
}

// True when the first operand of an events tail is validate. Option values are
// consumed first, so another verb whose argument says validate is not claimed.
claims :: proc(args: []string) -> bool {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if is_long(arg) {
			switch arg[2:] {
			case "help", "read-only", "dry-run":
			case:
				if strings.index_byte(arg, '=') < 0 && i + 1 < len(args) && !is_long(args[i + 1]) {
					i += 1
				}
			}
			continue
		}
		if arg == "-h" {
			continue
		}
		return arg == "validate"
	}
	return false
}

@(private)
name_of :: proc(text: string) -> (Name, bool) {
	for known, each in NAMES {
		if known == text {
			return each, true
		}
	}
	return .Scope, false
}

@(private)
limit_ok :: proc(value: string) -> bool {
	n := 0
	for i in 0 ..< len(value) {
		c := value[i]
		if c < '0' || c > '9' {
			return false
		}
		n = n * 10 + int(c - '0')
		if n > 1000 {
			return false
		}
	}
	return n >= 1
}

// reason is static and empty on success. No value is opened or dereferenced.
parse_args :: proc(args: []string) -> (out: Options, reason: string) {
	seen: bit_set[Name]
	operands := 0
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			out.help = true
			continue
		}
		if arg == "--dry-run" || arg == "--read-only" {
			continue
		}
		if !is_long(arg) {
			if operands == 0 && arg != "validate" {
				return out, "unknown operation"
			}
			operands += 1
			continue
		}
		text := arg[2:]
		value := ""
		attached := strings.index_byte(text, '=')
		if attached >= 0 {
			text, value = text[:attached], text[attached + 1:]
		}
		name, known := name_of(text)
		if !known {
			return out, "unknown option"
		}
		if attached < 0 {
			if i + 1 >= len(args) || is_long(args[i + 1]) {
				return out, "missing option value"
			}
			i += 1
			value = args[i]
		}
		if value == "" {
			return out, "missing option value"
		}
		if name in seen {
			return out, "duplicate option"
		}
		seen += {name}
		#partial switch name {
		case .Scope:
			switch value {
			case "user":
				out.scope = .User
			case "project":
				out.scope = .Project
			case "auto", "all":
				out.scope = .Auto
			case:
				return out, "invalid scope"
			}
		case .Output:
			if value != "json" && value != "jsonl" && value != "text" && value != "table" {
				return out, "invalid output format"
			}
		case .Limit:
			if !limit_ok(value) {
				return out, "limit must be between 1 and 1000"
			}
		case .Status:
			if value != "dispatched" && value != "skipped" && value != "failed" {
				return out, "invalid event status"
			}
		}
	}
	if !out.help && operands != 1 {
		return out, "unexpected operand"
	}
	return out, ""
}
