#+build darwin
// `noko plugin config-dir` and `noko plugin config`: argument forms, root
// selection, streams and exit codes. Decisions live in pluginpolicy and file
// effects in pluginpolicy/local. Nothing is launched, installed or contacted.
package plugincli

import "base:runtime"
import "core:strings"
import "core:sys/posix"
import policy "../pluginpolicy"
import store "../pluginpolicy/local"
import reg "../pluginregistry"
import registry "../pluginregistry/local"

EXIT_OK :: 0
EXIT_DOMAIN :: 1
EXIT_USAGE :: 2

USAGE :: "usage: noko plugin config-dir ID | config show|deny RULE|allow RULE|set-auto-install on|off|set-sandbox true|false [--release ID]|set-egress --release ID --clear|--allow-host HOST... [--scope user|project] [--working-dir DIR]"

// Environment values the command selects its roots from. Borrowed.
Env :: struct {
	xdg_config_home: string,
	home:            string,
	cwd:             string,
}

// Streams and exit status. Release with destroy_result.
Result :: struct {
	code:        int,
	out:         string, // owned
	diagnostic:  string, // fixed text without the newline
	allocator:   runtime.Allocator,
}

destroy_result :: proc(r: ^Result) {
	delete(r.out, r.allocator)
	r^ = {}
}

@(private)
MAX_ARGS :: 256

@(private)
Parsed :: struct {
	request: policy.Request,
	work:    string,
	hosts:   [MAX_ARGS / 2]string,
}

@(private)
flag_shaped :: proc(text: string) -> bool {
	return len(text) > 0 && text[0] == '-'
}

// args starts at `config-dir` or `config`. Request strings borrow from args.
@(private)
parse :: proc(args: []string, p: ^Parsed) -> bool {
	if len(args) == 0 || len(args) > MAX_ARGS {return false}
	rest: [MAX_ARGS]string
	n := 0
	scoped, worked := false, false
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		switch arg {
		case "--scope", "--working-dir":
			if i + 1 >= len(args) {return false}
			i += 1
			value := args[i]
			if len(value) == 0 || flag_shaped(value) {return false}
			if arg == "--scope" {
				scope: policy.Scope
				switch value {
				case "user":
					scope = .User
				case "project":
					scope = .Project
				case:
					return false
				}
				if scoped && scope != p.request.scope {return false}
				scoped = true
				p.request.scope = scope
			} else {
				if worked && value != p.work {return false}
				worked = true
				p.work = value
			}
		case "--":
			return false
		case:
			rest[n] = arg
			n += 1
		}
	}
	tail := rest[:n]
	r := &p.request
	if args[0] == "config-dir" {
		if len(tail) != 1 || flag_shaped(tail[0]) {return false}
		r.op = .Config_Dir
		r.operand = tail[0]
		return true
	}
	if args[0] != "config" || len(tail) == 0 {return false}
	switch tail[0] {
	case "show":
		r.op = .Show
		return len(tail) == 1
	case "deny", "allow":
		r.op = tail[0] == "deny" ? .Deny : .Allow
		if len(tail) != 2 || flag_shaped(tail[1]) {return false}
		r.operand = tail[1]
		return true
	case "set-auto-install":
		r.op = .Set_Auto_Install
		if len(tail) != 2 || (tail[1] != "on" && tail[1] != "off") {return false}
		r.enabled = tail[1] == "on"
		return true
	case "set-sandbox":
		r.op = .Set_Sandbox
		if (len(tail) != 2 && len(tail) != 4) || (tail[1] != "true" && tail[1] != "false") {return false}
		r.enabled = tail[1] == "true"
		if len(tail) == 2 {return !r.enabled}
		if tail[2] != "--release" || flag_shaped(tail[3]) {return false}
		r.has_release = true
		r.operand = tail[3]
		return true
	case "set-egress":
		r.op = .Set_Egress
		if len(tail) < 4 || tail[1] != "--release" {return false}
		r.has_release = true
		r.operand = tail[2]
		grants := tail[3:]
		if len(grants) == 1 && grants[0] == "--clear" {
			r.clear = true
			return true
		}
		if len(grants) % 2 != 0 {return false}
		count := 0
		for i := 0; i < len(grants); i += 2 {
			host := grants[i + 1]
			if grants[i] != "--allow-host" || len(host) == 0 || flag_shaped(host) {return false}
			p.hosts[count] = host
			count += 1
		}
		r.hosts = p.hosts[:count]
		return true
	}
	return false
}

@(private)
failed :: proc(text: string, a: runtime.Allocator) -> Result {
	return Result{code = EXIT_DOMAIN, diagnostic = text, allocator = a}
}

// The path below the selected scope's store, followed by one newline.
@(private)
config_dir :: proc(r: policy.Request, env: Env, work: string, a: runtime.Allocator) -> Result {
	base := r.scope == .User ? env.home : work
	if base == "" || (r.scope == .User && base[0] != '/') {
		return failed(reg.status_text(.Invalid_Directory), a)
	}
	path, status := registry.config_dir(base, r.operand, a)
	if status != .Ok {return failed(reg.status_text(status), a)}
	defer delete(path, a)
	line, err := strings.concatenate({path, "\n"}, a)
	if err != nil {return failed(reg.status_text(.Memory), a)}
	return Result{code = EXIT_OK, out = line, allocator = a}
}

// Run one command. Success of a mutation prints nothing.
run :: proc(args: []string, env: Env, allocator: runtime.Allocator) -> Result {
	p: Parsed
	p.work = env.cwd
	if !parse(args, &p) {
		return Result{code = EXIT_USAGE, diagnostic = USAGE,allocator = allocator}
	}
	if e := store.check_work_dir(p.work); e != .None {return failed(store.error_text(e), allocator)}
	// Refusals are decided before any configuration file is opened.
	if refusal := policy.admit(p.request); refusal != .None {
		return failed(policy.refusal_text(refusal), allocator)
	}
	if p.request.op == .Config_Dir {
		return config_dir(p.request, env, p.work, allocator)
	}

	base := env.xdg_config_home
	joined: [2048]u8
	if base == "" {
		SUFFIX :: "/.config"
		if env.home == "" || len(env.home) + len(SUFFIX) > len(joined) {
			return failed(store.error_text(.Invalid_Root), allocator)
		}
		n := copy(joined[:], env.home)
		n += copy(joined[n:], SUFFIX)
		base = string(joined[:n])
	}
	roots := store.Roots{base, p.work, env.home}

	if p.request.op == .Show {
		text, e := store.show(roots, allocator)
		if e != .None {return failed(store.error_text(e), allocator)}
		return Result{code = EXIT_OK, out = text, allocator = allocator}
	}
	snapshot, e := store.prepare(roots, p.request.scope, allocator)
	if e != .None {return failed(store.error_text(e), allocator)}
	defer store.destroy_snapshot(&snapshot)
	refusal, commit_err := store.commit(roots, p.request, snapshot, allocator)
	if refusal != .None {return failed(policy.refusal_text(refusal), allocator)}
	if commit_err != .None {return failed(store.error_text(commit_err), allocator)}
	return Result{code = EXIT_OK, allocator = allocator}
}

@(private)
write_stream :: proc(fd: posix.FD, text: string) -> bool {
	done := 0
	for done < len(text) {
		rest := transmute([]u8)text[done:]
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

// Process entry. args starts at `config-dir` or `config`.
process_main :: proc(args: []string) -> int {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	cwd_buf: [posix.PATH_MAX + 1]u8
	env := Env {
		xdg_config_home = string(posix.getenv("XDG_CONFIG_HOME")),
		home            = string(posix.getenv("HOME")),
	}
	if got := posix.getcwd(raw_data(cwd_buf[:]), posix.PATH_MAX); got != nil {
		env.cwd = string(cstring(got))
	}
	result := run(args, env, context.allocator)
	defer destroy_result(&result)
	if result.diagnostic != "" {
		_ = write_stream(posix.STDERR_FILENO, result.diagnostic)
		_ = write_stream(posix.STDERR_FILENO, "\n")
	}
	if !write_stream(posix.STDOUT_FILENO, result.out) {
		_ = write_stream(posix.STDERR_FILENO, "writing the result failed\n")
		return EXIT_DOMAIN
	}
	return result.code
}
