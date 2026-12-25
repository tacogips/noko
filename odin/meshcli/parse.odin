// `noko mesh` local administration. The parser borrows argv and admits the whole
// request before any storage is opened.
package meshcli

import rules "../meshrules"
import "core:strings"

Action :: enum u8 {
	Init,
	Peer_Add,
	Peer_Remove,
	Peer_List,
	Policy_Set,
	Policy_Show,
	Nodes,
	Telemetry,
	Serve,
}

Option :: enum u8 {
	Env_Id,
	Role,
	Listen,
	Tailscale_Socket,
	Peer_Id,
	Addr,
	Allow_Tags,
	Output,
}

OPTION_NAMES := [Option]string {
	.Env_Id           = "env-id",
	.Role             = "role",
	.Listen           = "listen",
	.Tailscale_Socket = "tailscale-socket",
	.Peer_Id          = "peer-id",
	.Addr             = "addr",
	.Allow_Tags       = "allow-tags",
	.Output           = "output",
}

Request :: struct {
	action:     Action,
	given:      bit_set[Option],
	values:     [Option]string,
	reset:      bool,
	has_target: bool,
	target:     string,
	role:       rules.Role,
	json:       bool,
	tags:       [rules.TAGS_MAX]string,
	n_tags:     int,
}

USAGE :: `Usage: noko mesh <init|peer|serve|nodes|telemetry|delegate-policy> [arguments]
  init --env-id ID --role main|sub [--listen IP:PORT] --tailscale-socket PATH [--reset]
  peer add ENV --peer-id ID --role main|sub [--addr IP:PORT]
  peer remove ENV | peer list [--output text|json]
  serve | nodes [--output text|json] | telemetry [NODE] [--output text|json]
  serve --authorize-launch --agent PROFILE --executable EXE [--home DIR] [--model MODEL] [--access LEVEL]
        [--working-dir DIR] [--deadline-ms N] [--max-drones N]  (needs NOKO_MESH_LOCAL_TOKEN)
  delegate-policy set NODE --allow-tags TAGS | show NODE
The root is NOKO_MESH_ROOT when set, else HOME/.noko/nokoapp.
`

BAD_SHAPE :: "invalid mesh arguments"

@(private)
option_of :: proc(name: string) -> (Option, bool) {
	for text, option in OPTION_NAMES {
		if text == name {
			return option, true
		}
	}
	return .Output, false
}

// An empty problem means the request is admitted. Problems are fixed text and
// never repeat caller data.
parse :: proc(args: []string) -> (req: Request, problem: string) {
	if len(args) == 0 {
		return req, "missing mesh action"
	}
	words: [2]string
	n := 0
	i := 1
	for i < len(args) {
		arg := args[i]
		i += 1
		if arg == "--reset" {
			if req.reset {
				return req, "duplicate --reset"
			}
			req.reset = true
			continue
		}
		if strings.has_prefix(arg, "--") {
			name := arg[2:]
			value: string
			if eq := strings.index_byte(name, '='); eq >= 0 {
				value = name[eq + 1:]
				name = name[:eq]
			} else {
				if i >= len(args) {
					return req, "missing option value"
				}
				value = args[i]
				i += 1
			}
			option, known := option_of(name)
			if !known {
				return req, "invalid mesh option"
			}
			if len(value) == 0 || strings.has_prefix(value, "--") {
				return req, "invalid option value"
			}
			if option in req.given {
				return req, "duplicate option"
			}
			req.given += {option}
			req.values[option] = value
			continue
		}
		if n == len(words) {
			return req, BAD_SHAPE
		}
		words[n] = arg
		n += 1
	}
	problem = shape(&req, args[0], words[0], words[1], n)
	if problem != "" {
		return
	}
	problem = admit(&req)
	return
}

@(private)
shape :: proc(req: ^Request, action, first, second: string, n: int) -> string {
	allowed: bit_set[Option]
	switch action {
	case "init":
		if n != 0 {
			return BAD_SHAPE
		}
		req.action = .Init
		allowed = {.Env_Id, .Role, .Listen, .Tailscale_Socket}
	case "peer":
		switch {
		case n == 2 && first == "add":
			req.action = .Peer_Add
			allowed = {.Peer_Id, .Role, .Addr}
			req.target, req.has_target = second, true
		case n == 2 && first == "remove":
			req.action = .Peer_Remove
			req.target, req.has_target = second, true
		case n == 1 && first == "list":
			req.action = .Peer_List
			allowed = {.Output}
		case:
			return BAD_SHAPE
		}
	case "serve":
		if n != 0 {
			return BAD_SHAPE
		}
		req.action = .Serve
	case "nodes":
		if n != 0 {
			return BAD_SHAPE
		}
		req.action = .Nodes
		allowed = {.Output}
	case "telemetry":
		if n > 1 {
			return BAD_SHAPE
		}
		req.action = .Telemetry
		allowed = {.Output}
		req.target, req.has_target = first, n == 1
	case "delegate-policy":
		switch {
		case n == 2 && first == "set":
			req.action = .Policy_Set
			allowed = {.Allow_Tags}
		case n == 2 && first == "show":
			req.action = .Policy_Show
		case:
			return BAD_SHAPE
		}
		req.target, req.has_target = second, true
	case:
		return BAD_SHAPE
	}
	if req.given - allowed != {} || (req.reset && req.action != .Init) {
		return "invalid mesh option"
	}
	return ""
}

@(private)
admit_role :: proc(req: ^Request) -> string {
	if .Role not_in req.given {
		return "missing --role"
	}
	role, ok := rules.role_parse(req.values[.Role])
	if !ok {
		return "role must be main or sub"
	}
	req.role = role
	return ""
}

@(private)
admit :: proc(req: ^Request) -> string {
	if .Output in req.given {
		switch req.values[.Output] {
		case "text":
		case "json":
			req.json = true
		case:
			return "output must be text or json"
		}
	}
	if req.has_target && !rules.env_valid(req.target) {
		return "invalid environment name"
	}
	#partial switch req.action {
	case .Init:
		if .Env_Id not_in req.given {
			return "missing --env-id"
		}
		if !rules.env_valid(req.values[.Env_Id]) {
			return "invalid environment name"
		}
		if problem := admit_role(req); problem != "" {
			return problem
		}
		if .Tailscale_Socket not_in req.given {
			return "missing --tailscale-socket"
		}
		if !rules.socket_valid(req.values[.Tailscale_Socket]) {
			return "tailscale socket path must be absolute"
		}
		if req.role == .Sub && .Listen not_in req.given {
			return "sub requires --listen"
		}
		if .Listen in req.given {
			address, ok := rules.parse_socket_addr(req.values[.Listen])
			if !ok {
				return "invalid listen address"
			}
			if !rules.is_tailnet(address) {
				return "listen address must be on the tailnet"
			}
		}
	case .Peer_Add:
		if .Peer_Id not_in req.given {
			return "missing --peer-id"
		}
		if !rules.peer_valid(req.values[.Peer_Id]) {
			return "invalid peer id"
		}
		if problem := admit_role(req); problem != "" {
			return problem
		}
		if .Addr in req.given {
			if _, ok := rules.parse_socket_addr(req.values[.Addr]); !ok {
				return "invalid peer address"
			}
		}
	case .Policy_Set:
		if .Allow_Tags not_in req.given {
			return "missing --allow-tags"
		}
		rest := req.values[.Allow_Tags]
		for {
			if req.n_tags == len(req.tags) {
				return "invalid or excessive capability tags"
			}
			comma := strings.index_byte(rest, ',')
			req.tags[req.n_tags] = comma < 0 ? rest : rest[:comma]
			req.n_tags += 1
			if comma < 0 {
				break
			}
			rest = rest[comma + 1:]
		}
		if !rules.tags_valid(req.tags[:req.n_tags]) {
			return "invalid or excessive capability tags"
		}
	}
	return ""
}
