// Argument grammars of node install and plugin download, action and exec.
// Every result borrows from argv.
package pluginexec

import reg "../pluginregistry"

MAX_ARGS :: 256

Scope :: enum u8 {
	Auto,
	User,
	Project,
}

Cwd_Grant :: enum u8 {
	None,
	Read,
	Write,
}

Node_Install :: struct {
	help:     bool,
	plugin:   string,
	scope:    Scope,
	registry: string,
	source:   string,
}

// `--flag value` or `--flag=value`. next is the index after the value.
@(private)
option_value :: proc(argv: []string, i: int, flag: string) -> (value: string, next: int, matched, ok: bool) {
	arg := argv[i]
	if arg == flag {
		if i + 1 >= len(argv) || argv[i + 1] == "" || argv[i + 1][0] == '-' {return "", i, true, false}
		return argv[i + 1], i + 2, true, true
	}
	if len(arg) > len(flag) && arg[:len(flag)] == flag && arg[len(flag)] == '=' {
		value = arg[len(flag) + 1:]
		return value, i + 1, true, value != ""
	}
	return "", i, false, true
}

// argv follows `node install`.
parse_node_install :: proc(argv: []string) -> (r: Node_Install, ok: bool) {
	if len(argv) > MAX_ARGS {return}
	for arg in argv {
		if arg == "--help" || arg == "-h" {
			r.help = true
			return r, true
		}
	}
	scoped := false
	for i := 0; i < len(argv); {
		matched := false
		for flag in ([3]string{"--scope", "--registry", "--source"}) {
			value, next, hit, valid := option_value(argv, i, flag)
			if !hit {continue}
			if !valid {return}
			switch flag {
			case "--scope":
				if scoped {return}
				scoped = true
				switch value {
				case "auto":
					r.scope = .Auto
				case "user":
					r.scope = .User
				case "project":
					r.scope = .Project
				case:
					return
				}
			case "--registry":
				if r.registry != "" {return}
				r.registry = value
			case "--source":
				if r.source != "" {return}
				r.source = value
			}
			i = next
			matched = true
			break
		}
		if matched {continue}
		if argv[i] == "" || argv[i][0] == '-' || r.plugin != "" {return}
		r.plugin = argv[i]
		i += 1
	}
	return r, r.plugin != ""
}

Plugin_Op :: enum u8 {
	Download,
	Action,
	Exec,
}

// Strings borrow argv. options hold the tail before `--`.
Plugin_Request :: struct {
	op:       Plugin_Op,
	scope:    Scope, // Auto when --scope is absent
	work_dir: string,
	plugin:   string,
	name:     string, // action or command
	dry_run:  bool,
	offline:  bool,
	list:     bool,
	grant:    Cwd_Grant,
	options:  [MAX_ARGS]string, // action arguments before `--`
	n_options: int,
	trailing: []string, // verbatim tokens after `--`
}

// argv starts at the operation word.
parse_plugin :: proc(argv: []string, r: ^Plugin_Request) -> bool {
	r^ = {}
	if len(argv) == 0 || len(argv) > MAX_ARGS {return false}
	switch argv[0] {
	case "download":
		r.op = .Download
	case "action":
		r.op = .Action
	case "exec":
		r.op = .Exec
	case:
		return false
	}
	end := len(argv)
	for arg, i in argv {
		if arg == "--" {
			end = i
			break
		}
	}
	if end < len(argv) {r.trailing = argv[end + 1:]}
	rest: [MAX_ARGS]string
	n := 0
	for i := 1; i < end; {
		value, next, hit, valid := option_value(argv[:end], i, "--scope")
		if hit {
			if !valid {return false}
			switch value {
			case "user":
				r.scope = .User
			case "project":
				r.scope = .Project
			case:
				return false
			}
			i = next
			continue
		}
		value, next, hit, valid = option_value(argv[:end], i, "--working-dir")
		if hit {
			if !valid {return false}
			r.work_dir = value
			i = next
			continue
		}
		rest[n] = argv[i]
		n += 1
		i += 1
	}
	tail := rest[:n]
	switch r.op {
	case .Download:
		if end < len(argv) {return false}
		for arg in tail {
			if arg == "--dry-run" && !r.dry_run {
				r.dry_run = true
				continue
			}
			if arg == "" || arg[0] == '-' || r.plugin != "" {return false}
			r.plugin = arg
		}
		return reg.valid_id(r.plugin)
	case .Action:
		if len(tail) < 2 || !reg.valid_id(tail[0]) || tail[1] == "" || tail[1][0] == '-' {return false}
		r.plugin, r.name = tail[0], tail[1]
		for arg in tail[2:] {
			if arg == "--offline" {
				r.offline = true
				continue
			}
			r.options[r.n_options] = arg
			r.n_options += 1
		}
		return true
	case .Exec:
		sandboxed := false
		for i := 0; i < len(tail); i += 1 {
			arg := tail[i]
			switch arg {
			case "--list":
				if r.list {return false}
				r.list = true
			case "--offline":
				if r.offline {return false}
				r.offline = true
			case "--sandbox":
				if sandboxed || i + 1 >= len(tail) || tail[i + 1] != "auto" {return false}
				sandboxed = true
				i += 1
			case "--grant-cwd":
				if r.grant != .None || i + 1 >= len(tail) {return false}
				switch tail[i + 1] {
				case "read":
					r.grant = .Read
				case "write":
					r.grant = .Write
				case:
					return false
				}
				i += 1
			case:
				if arg == "" || arg[0] == '-' || r.name != "" {return false}
				r.name = arg
			}
		}
		if r.list {return r.name == "" && r.grant == .None && end == len(argv)}
		return r.name != ""
	}
	return false
}
