// Package sandbox_cli is `noko sandbox run`: options, environment, PATH
// search, messages and signals. The confinement itself is odin/sandbox.
package sandbox_cli

USAGE :: "Usage: noko sandbox run [--backend auto|seatbelt|bubblewrap|container] [--working-dir PATH] [--read-path PATH]... [--write-path PATH]... [--credential-path PATH]... [--env NAME]... [--allow-network] [--timeout-ms N] [--container-image IMAGE] [--options TEXT] -- <executable> [arguments...]"

DEFAULT_TIMEOUT_MS :: u64(120_000)
MAX_OPTIONS :: 4096

Backend :: enum u8 {
	Auto,
	Seatbelt,
	Bubblewrap,
	Container,
}

Option :: enum u8 {
	Backend,
	Working_Dir,
	Read_Path,
	Write_Path,
	Credential_Path,
	Env,
	Allow_Network,
	Timeout_Ms,
	Container_Image,
	Options,
}

// Every string borrows argv. The lists are owned: destroy releases them.
Options :: struct {
	backend:     Backend,
	working_dir: string,
	reads:       [dynamic]string,
	writes:      [dynamic]string,
	credentials: [dynamic]string,
	env:         [dynamic]string,
	network:     bool,
	timeout_ms:  u64,
	image:       Maybe(string),
	options:     Maybe(string),
	command:     []string, // the words after "--"
	help:        bool,
}

// text is a literal; detail borrows argv and is printed right after it. A zero
// Problem is no problem.
Problem :: struct {
	text, detail: string,
}

destroy :: proc(o: ^Options) {
	delete(o.reads)
	delete(o.writes)
	delete(o.credentials)
	delete(o.env)
	o^ = {}
}

@(private)
option_of :: proc "contextless" (name: string) -> (Option, bool) {
	switch name {
	case "backend": return .Backend, true
	case "working-dir": return .Working_Dir, true
	case "read-path": return .Read_Path, true
	case "write-path": return .Write_Path, true
	case "credential-path": return .Credential_Path, true
	case "env": return .Env, true
	case "allow-network": return .Allow_Network, true
	case "timeout-ms": return .Timeout_Ms, true
	case "container-image": return .Container_Image, true
	case "options": return .Options, true
	}
	return nil, false
}

// Decimal u64 above 0, without overflow. One leading "+" is accepted.
@(private)
timeout_of :: proc "contextless" (text: string) -> (u64, bool) {
	digits := text
	if len(digits) > 1 && digits[0] == '+' {digits = digits[1:]}
	if digits == "" {return 0, false}
	value: u64
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > '9' {return 0, false}
		d := u64(digits[i] - '0')
		if value > (max(u64) - d) / 10 {return 0, false}
		value = value * 10 + d
	}
	return value, value > 0
}

@(private)
append_path :: proc(list: ^[dynamic]string, value: string) -> bool {
	_, err := append(list, value)
	return err == nil
}

// The words before "--". No effect besides allocating the lists of o, which the
// caller destroys whatever the outcome. help ends the scan.
parse :: proc(args: []string, o: ^Options, allocator := context.allocator) -> Problem {
	o^ = {timeout_ms = DEFAULT_TIMEOUT_MS}
	o.reads.allocator = allocator
	o.writes.allocator = allocator
	o.credentials.allocator = allocator
	o.env.allocator = allocator

	BEFORE :: "sandbox run requires -- before the executable"
	NO_COMMAND :: "sandbox run requires an executable after --"
	seen: bit_set[Option]
	for i := 0; i < len(args); i += 1 {
		word := args[i]
		if word == "--" {
			o.command = args[i + 1:]
			break
		}
		if word == "-h" {
			o.help = true
			return {}
		}
		if len(word) < 3 || word[0] != '-' || word[1] != '-' {return {text = BEFORE}}

		name := word[2:]
		value: string
		attached := false
		for j in 0 ..< len(name) {
			if name[j] != '=' {continue}
			name, value, attached = name[:j], name[j + 1:], true
			break
		}
		if name == "help" && !attached {
			o.help = true
			return {}
		}
		option, known := option_of(name)
		// --allow-network takes no value: with one it is another option.
		if !known || (option == .Allow_Network && attached) {
			return {"unknown sandbox option: --", name}
		}
		repeatable := option == .Read_Path || option == .Write_Path || option == .Credential_Path || option == .Env
		if !repeatable && option in seen {return {text = "duplicate option"}}
		seen += {option}
		if option == .Allow_Network {
			o.network = true
			continue
		}
		if attached {
			if value == "" {return {text = "empty option value"}}
		} else {
			if i + 1 >= len(args) {return {text = "missing value"}}
			i += 1
			value = args[i]
			if len(value) > 0 && value[0] == '-' {return {"value begins with a dash: ", value}}
		}
		stored := true
		switch option {
		case .Backend:
			switch value {
			case "auto": o.backend = .Auto
			case "seatbelt": o.backend = .Seatbelt
			case "bubblewrap": o.backend = .Bubblewrap
			case "container": o.backend = .Container
			case: return {text = "invalid sandbox backend"}
			}
		case .Working_Dir: o.working_dir = value
		case .Read_Path: stored = append_path(&o.reads, value)
		case .Write_Path: stored = append_path(&o.writes, value)
		case .Credential_Path: stored = append_path(&o.credentials, value)
		case .Env:
			for j in 0 ..< len(value) {
				if value[j] == '=' {return {text = "--env requires a variable name"}}
			}
			stored = append_path(&o.env, value)
		case .Timeout_Ms:
			ok: bool
			o.timeout_ms, ok = timeout_of(value)
			if !ok {return {text = "invalid timeout"}}
		case .Container_Image: o.image = value
		case .Options: o.options = value
		case .Allow_Network:
		}
		if !stored {return {text = "out of memory"}}
	}
	if len(o.command) == 0 {return {text = NO_COMMAND}}
	return {}
}

@(private)
json_space :: proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

// Only an empty JSON object, with JSON white space, of at most MAX_OPTIONS
// bytes. No parser is needed for that one value.
options_empty :: proc "contextless" (text: string) -> bool {
	if len(text) > MAX_OPTIONS {return false}
	seen := 0 // 0 before "{", 1 inside, 2 after "}"
	for i in 0 ..< len(text) {
		switch {
		case json_space(text[i]):
		case text[i] == '{' && seen == 0: seen = 1
		case text[i] == '}' && seen == 1: seen = 2
		case: return false
		}
	}
	return seen == 2
}

// The refusal of a backend, image or options before anything is touched, or "".
refusal_before_start :: proc(o: ^Options) -> string {
	if text, given := o.options.?; given && !options_empty(text) {
		return "sandbox options are not supported by this backend"
	}
	_, image := o.image.?
	if o.backend == .Container || image {return "container sandbox run is unavailable"}
	if o.backend == .Bubblewrap {return "sandbox policy blocked: Bubblewrap requires Linux"}
	return ""
}

USAGE_LINE :: "usage: noko <command> [options] (run `noko --help` for commands)"
