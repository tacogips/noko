// Command line grammar of `noko cache`. Pure over borrowed argv.
package cachecli

import policy "../cachepolicy"
import "core:strings"

Operation :: enum u8 {
	None,
	Configure,
	Put,
	Get,
	Keys,
	Protect,
	Reconcile,
	Maintain,
	Delete,
	Prune,
}

GROUP_HELP :: "Usage: noko cache {configure|put|get|keys|protect|reconcile|maintain|delete|prune} [arguments]\n"

@(rodata)
NAMES := [Operation]string {
	.None      = "",
	.Configure = "configure",
	.Put       = "put",
	.Get       = "get",
	.Keys      = "keys",
	.Protect   = "protect",
	.Reconcile = "reconcile",
	.Maintain  = "maintain",
	.Delete    = "delete",
	.Prune     = "prune",
}

// The historical catalog, including switches that dispatch later refuses.
@(rodata)
OPTIONS := [Operation]string {
	.None      = "",
	.Configure = "--cache-root --output --ttl-seconds --max-bytes",
	.Put       = "--cache-root --output --scope --entries-file --key --fetched-at --payload-file --references-file --request-file",
	.Get       = "--cache-root --output --scope --keys-file --key --max-output-bytes",
	.Keys      = "--cache-root --output --scope --entries-file --references-file --key --expected-revision",
	.Protect   = "--cache-root --output --scope --entries-file --references-file --key --expected-revision",
	.Reconcile = "--cache-root --output --scope --references-file --entries-file --key --expected-revision",
	.Maintain  = "--cache-root --output --cache-ids-file --max-duration-seconds",
	.Delete    = "--cache-root --output --scope --entries-file --key --expected-revision --references-file",
	.Prune     = "--cache-root --output --scope --entries-file --references-file --key --expected-revision",
}

// Strings borrow argv. options holds the last value of each name without dashes.
Command :: struct {
	operation:   Operation,
	help:        bool,
	positionals: int,
	id:          string,
	options:     map[string]string,
}

@(private)
allowed :: proc(operation: Operation, name: string) -> bool {
	rest := OPTIONS[operation]
	for word in strings.split_iterator(&rest, " ") {
		if word[2:] == name {
			return true
		}
	}
	return false
}

@(private)
positional :: proc(token: string) -> bool {
	return token == "-" || !strings.has_prefix(token, "-")
}

// An empty message means success. options belongs to the current allocator.
parse :: proc(args: []string) -> (command: Command, message: string) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		command.help = true
		return
	}
	for operation in Operation {
		if operation != .None && NAMES[operation] == args[0] {
			command.operation = operation
		}
	}
	if command.operation == .None {
		return command, "unknown cache operation"
	}
	for i := 1; i < len(args); i += 1 {
		token := args[i]
		switch {
		case positional(token):
			command.positionals += 1
			command.id = token
		case token == "-h" || token == "--help":
			command.help = true
		case strings.has_prefix(token, "--") && len(token) > 2:
			name := token[2:]
			value := ""
			attached := strings.index_byte(name, '=')
			if attached >= 0 {
				value = name[attached + 1:]
				name = name[:attached]
			}
			if !allowed(command.operation, name) {
				return command, "unknown option"
			}
			if attached >= 0 {
				if value == "" {
					return command, "invalid option"
				}
			} else {
				if i + 1 >= len(args) || !positional(args[i + 1]) {
					return command, "missing option value"
				}
				i += 1
				value = args[i]
			}
			command.options[name] = value
		case:
			return command, "unknown option"
		}
	}
	if command.help {
		return
	}
	if output, ok := command.options["output"]; ok {
		if output == "text" {
			return command, "--output text is not supported for this command"
		}
		if output != "json" {
			return command, "output must be text or json"
		}
	}
	return command, check_forms(command)
}

@(private)
present :: proc(command: Command, names: string) -> bool {
	rest := names
	for name in strings.split_iterator(&rest, " ") {
		if name in command.options {
			return true
		}
	}
	return false
}

@(private)
check_forms :: proc(command: Command) -> string {
	unsupported := ""
	#partial switch command.operation {
	case .Put:
		unsupported = "request-file"
	case .Keys:
		unsupported = "entries-file references-file key expected-revision"
	case .Protect, .Delete:
		unsupported = "references-file"
	case .Reconcile:
		unsupported = "entries-file key expected-revision"
	case .Prune:
		unsupported = "scope entries-file references-file key expected-revision"
	}
	if present(command, unsupported) {
		return "option is not supported by this cache operation"
	}
	if "entries-file" in command.options && present(command, "key expected-revision fetched-at payload-file") {
		return "--entries-file cannot be combined with individual entry options"
	}
	if "keys-file" in command.options && "key" in command.options {
		return "--keys-file and --key are mutually exclusive"
	}
	if command.operation == .Maintain {
		if command.positionals != 0 {
			return "maintain takes no cache ID"
		}
		if !("cache-ids-file" in command.options) {
			return "--cache-ids-file is required"
		}
		return ""
	}
	if command.positionals != 1 {
		return "expected one cache ID"
	}
	if !policy.valid_id(command.id, command.operation == .Keys) {
		return "invalid cache id"
	}
	#partial switch command.operation {
	case .Put, .Get, .Keys, .Protect, .Delete, .Reconcile:
		if !("scope" in command.options) {
			return "--scope is required"
		}
	}
	single := !("entries-file" in command.options)
	#partial switch command.operation {
	case .Put:
		if single && !("key" in command.options && "fetched-at" in command.options && "payload-file" in command.options) {
			return "--entries-file or --key, --fetched-at and --payload-file are required"
		}
	case .Get:
		if !("key" in command.options || "keys-file" in command.options) {
			return "--key or --keys-file is required"
		}
	case .Protect, .Delete:
		if single && !("key" in command.options && "expected-revision" in command.options) {
			return "--entries-file or --key and --expected-revision are required"
		}
	case .Reconcile:
		if !("references-file" in command.options) {
			return "--references-file is required"
		}
	}
	return ""
}

// A decimal with an optional sign that fits signed 64 bits.
number :: proc(text: string) -> (value: i64, ok: bool) {
	digits := text
	negative := false
	if len(digits) > 0 && (digits[0] == '+' || digits[0] == '-') {
		negative = digits[0] == '-'
		digits = digits[1:]
	}
	if len(digits) == 0 {
		return
	}
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := i64(c - '0')
		if value > (max(i64) - d) / 10 {
			return 0, false
		}
		value = value * 10 + d
	}
	return -value if negative else value, true
}
