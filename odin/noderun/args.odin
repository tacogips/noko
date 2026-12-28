// Pure core of `noko node run` and its alias `noko rrun`. No IO, no storage,
// no provider and no CLI import. The contract is
// docs/migration/noko-single-node-execution.md.
package noderun

MAX_TOKENS :: 256
MAX_TAIL_BYTES :: 1 << 20

Spelling :: enum u8 {Node_Run, Rrun}

Failure :: enum u8 {
	None,
	Invalid_Arguments,
	Invalid_Option,
	Missing_Value,
	Duplicate_Option,
	Missing_Id,
	Read_Input,
	Invalid_Input,
	Variables_Not_Object,
	Env_Shape,
	Sandbox_Options,
	Invalid_Config,
	Unsupported,
	Plugin_Denied,
	Plugin_Tier,
	Storage,
	Out_Of_Memory,
	Cancelled,
	Execution,
	Write,
}

Option :: enum u8 {
	Variables,
	Mock_Scenario,
	Config,
	Env,
	Sandbox,
	Sandbox_Options,
	Allow_Bin,
	Deny_Bin,
	Max_Tier,
	Output,
	Plugins,
	Authorize_Launch,
}

NODE_HELP :: "Usage: noko node run [arguments]\nOptions: --variables --mock-scenario --config --env --sandbox --sandbox-options --sandbox-allow-plugin-bin --sandbox-deny-plugin-bin --sandbox-plugin-max-tier --output\n"
RRUN_USAGE :: "Usage: noko rrun <node-id> [options]\nOptions: --variables JSON|@FILE --mock-scenario FILE --config JSON --env JSON --sandbox MODE --sandbox-options JSON --sandbox-allow-plugin-bin EXE --sandbox-deny-plugin-bin EXE --sandbox-plugin-max-tier read|write|admin --output json|text"
RRUN_HELP :: RRUN_USAGE + "\n"

// All strings borrow argv. The bin lists keep occurrence order.
Request :: struct {
	id:      string,
	has_id:  bool,
	values:  [Option]string,
	present: bit_set[Option; u16],
	allow:   [MAX_TOKENS]string,
	allow_n: int,
	deny:    [MAX_TOKENS]string,
	deny_n:  int,
}

// `name` borrows argv and is set only when it is safe to print.
Parsed :: struct {
	failure: Failure,
	name:    string,
	help:    bool,
}

option_name :: proc "contextless" (o: Option) -> string {
	switch o {
	case .Variables: return "variables"
	case .Mock_Scenario: return "mock-scenario"
	case .Config: return "config"
	case .Env: return "env"
	case .Sandbox: return "sandbox"
	case .Sandbox_Options: return "sandbox-options"
	case .Allow_Bin: return "sandbox-allow-plugin-bin"
	case .Deny_Bin: return "sandbox-deny-plugin-bin"
	case .Max_Tier: return "sandbox-plugin-max-tier"
	case .Output: return "output"
	case .Plugins: return "plugins"
	case .Authorize_Launch: return "authorize-launch"
	}
	return ""
}

@(private)
option_of :: proc "contextless" (name: string) -> (Option, bool) {
	for o in Option {
		if option_name(o) == name {
			return o, true
		}
	}
	return .Variables, false
}

// Only short lowercase names are echoed. Anything else is user data.
@(private)
printable_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if !(c >= 'a' && c <= 'z' || c == '-') {
			return false
		}
	}
	return true
}

@(private)
named_failure :: proc "contextless" (failure: Failure, name: string) -> Parsed {
	if !printable_name(name) {
		return {failure = .Invalid_Arguments}
	}
	return {failure = failure, name = name}
}

@(private)
value_allowed :: proc "contextless" (o: Option, v: string) -> bool {
	#partial switch o {
	case .Max_Tier: return v == "read" || v == "write" || v == "admin"
	case .Sandbox: return v == "auto" || v == "seatbelt" || v == "bubblewrap"
	case .Output: return v == "json" || v == "text"
	}
	return true
}

help_text :: proc "contextless" (spelling: Spelling) -> string {
	return NODE_HELP if spelling == .Node_Run else RRUN_HELP
}

// Parse the tail after `node run` or `rrun`. `req` is reset first.
parse :: proc(spelling: Spelling, tail: []string, req: ^Request) -> Parsed {
	req^ = {}
	if spelling == .Node_Run {
		for arg in tail {
			if arg == "-h" || arg == "--help" {
				return {help = true}
			}
		}
	} else if len(tail) == 1 && (tail[0] == "-h" || tail[0] == "--help") {
		return {help = true}
	}
	if len(tail) > MAX_TOKENS {
		return {failure = .Invalid_Arguments}
	}
	total := 0
	for arg in tail {
		if len(arg) > MAX_TAIL_BYTES - total {
			return {failure = .Invalid_Arguments}
		}
		total += len(arg)
	}
	i := 0
	for i < len(tail) {
		arg := tail[i]
		if len(arg) < 2 || arg[0] != '-' {
			if req.has_id {
				return {failure = .Invalid_Arguments}
			}
			req.id, req.has_id = arg, true
			i += 1
			continue
		}
		if arg[1] != '-' || len(arg) == 2 {
			return {failure = .Invalid_Arguments}
		}
		body := arg[2:]
		name, value := body, ""
		attached := false
		for k in 0 ..< len(body) {
			if body[k] == '=' {
				name, value, attached = body[:k], body[k + 1:], true
				break
			}
		}
		if name == "authorize-launch" {
			if attached {
				return named_failure(.Invalid_Option, name)
			}
			if .Authorize_Launch in req.present {
				return named_failure(.Duplicate_Option, name)
			}
			req.present += {.Authorize_Launch}
			i += 1
			continue
		}
		if attached {
			if len(value) == 0 {
				return {failure = .Invalid_Arguments}
			}
			i += 1
		} else {
			// The value is consumed before the name is judged.
			if i + 1 >= len(tail) || (len(tail[i + 1]) >= 2 && tail[i + 1][0] == '-') {
				return named_failure(.Missing_Value, name)
			}
			value = tail[i + 1]
			i += 2
		}
		option, known := option_of(name)
		if !known {
			return named_failure(.Invalid_Option, name)
		}
		if option == .Allow_Bin {
			req.allow[req.allow_n] = value
			req.allow_n += 1
			req.present += {option}
			continue
		}
		if option == .Deny_Bin {
			req.deny[req.deny_n] = value
			req.deny_n += 1
			req.present += {option}
			continue
		}
		if !value_allowed(option, value) {
			return named_failure(.Invalid_Option, name)
		}
		if option in req.present {
			return named_failure(.Duplicate_Option, name)
		}
		req.values[option] = value
		req.present += {option}
	}
	if !req.has_id {
		return {failure = .Missing_Id}
	}
	if (.Plugins in req.present) != (.Authorize_Launch in req.present) {
		return {failure = .Unsupported}
	}
	return {}
}

json_output :: proc "contextless" (req: ^Request) -> bool {
	return .Output in req.present && req.values[.Output] == "json"
}

// Usage and unsupported admission exit 2. Every other failure exits 1.
exit_code :: proc "contextless" (f: Failure) -> int {
	switch f {
	case .None: return 0
	case .Invalid_Arguments, .Invalid_Option, .Missing_Value, .Duplicate_Option, .Missing_Id: return 2
	case .Env_Shape, .Sandbox_Options, .Invalid_Config, .Unsupported, .Plugin_Denied, .Plugin_Tier: return 2
	case .Read_Input, .Invalid_Input, .Variables_Not_Object: return 1
	case .Storage, .Out_Of_Memory, .Cancelled, .Execution, .Write: return 1
	}
	return 1
}

// The fixed diagnostic text. A name is appended by the caller for the three
// option failures. It never carries a path, a value or input data.
message :: proc "contextless" (f: Failure, spelling: Spelling) -> string {
	switch f {
	case .None: return ""
	case .Invalid_Arguments: return "invalid node run arguments"
	case .Invalid_Option: return "invalid option --"
	case .Missing_Value: return "missing value for --"
	case .Duplicate_Option: return "duplicate --"
	case .Missing_Id: return RRUN_USAGE
	case .Read_Input: return "cannot read input JSON"
	case .Invalid_Input: return "invalid input JSON"
	case .Variables_Not_Object: return "variables must be an object"
	case .Env_Shape: return "INVALID_EXECUTION: env must be an object of strings"
	case .Sandbox_Options: return "INVALID_EXECUTION: invalid sandbox options"
	case .Invalid_Config: return "INVALID_EXECUTION: invalid config"
	case .Unsupported: return "INVALID_EXECUTION: unsupported execution request"
	case .Plugin_Denied: return "INVALID_EXECUTION: plugin executable is denied by policy"
	case .Plugin_Tier: return "INVALID_EXECUTION: plugin executable exceeds maximum tier"
	case .Storage: return "node storage unavailable"
	case .Out_Of_Memory: return "out of memory"
	case .Cancelled: return "node execution cancelled"
	case .Execution: return "node execution failed"
	case .Write: return "writing the result failed"
	}
	return "node execution failed"
}
