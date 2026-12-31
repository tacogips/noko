package flowrun

// Argv for `noko workflow run` (design.md "CLI contract"). Pure. Any option
// order, separate nonempty values, each flag once. Unknown options, extra
// operands, NUL, a leading dash on the file or a value, stdin ("-"), equals
// forms and terminators are all usage errors. Nothing here opens a file.
//
// Two entries share one scan. `decide` is the strict entry used by --file,
// review and every other consumer and knows only the Claude grant.
// `decide_standalone` is the positional standalone entry and also accepts the
// Codex, Antigravity and protocol grants. A selector of the wider entry is an
// unknown option to the strict one.

import pm "../profilemodels"
import "core:unicode/utf8"
import "../adapter"

Request :: struct {
	help:        bool,
	path:        string, // borrowed from argv
	max_steps:   u32,
	deadline_ms: u64,
	has_grant:   bool,
	grant:       Grant, // borrowed from argv
}

@(private)
no_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	return true
}

// Unsigned ASCII decimal in lo..=hi. The multiply is guarded before it runs.
@(private)
parse_decimal :: proc(s: string, lo, hi: u64) -> (v: u64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (hi - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, v >= lo
}

@(private)
abs_path_ok :: proc(s: string, limit: int) -> bool {
	return len(s) >= 1 && len(s) <= limit && s[0] == '/' && no_nul(s) && utf8.valid_string(s)
}

// The route's own rule for a grant's concrete model. Antigravity and the
// protocol routes take what their drivers take.
@(private)
grant_model_ok :: proc(g: ^Grant) -> bool {
	if g.route == .Antigravity {
		return adapter.antigravity_model_valid(g.model)
	}
	if route, protocol := grant_adapter_route(g.route); protocol {
		return adapter.protocol_model_valid(route, g.model)
	}
	return model_ok(g.model)
}

@(private)
model_ok :: proc(s: string) -> bool {
	return pm.valid(s, .Open)
}

// `args` is argv after `workflow run`. Strict entry: Claude grant only.
decide :: proc(args: []string) -> (req: Request, code: Code) {
	return scan(args, false)
}

// Positional standalone entry: every grant route.
decide_standalone :: proc(args: []string) -> (req: Request, code: Code) {
	return scan(args, true)
}

// Presence and value of every grant option. Presence is tracked apart from the
// value so an empty or repeated option can never look absent.
@(private)
Opts :: struct {
	auth, claude, codex, agy, protocol, launcher, exe, workdir, home, scratch: bool,
	node, model, grant_model, trust:                                           bool,
	exe_value, protocol_value, launcher_value, workdir_value, home_value:      string,
	scratch_value, node_value, model_value, grant_model_value:                 string,
}

@(private)
b2i :: proc "contextless" (b: bool) -> int {
	return 1 if b else 0
}

@(private)
scan :: proc(args: []string, standalone: bool) -> (req: Request, code: Code) {
	if len(args) == 1 && args[0] == "--help" {
		return Request{help = true}, .None
	}
	req.max_steps = MAX_BUDGET
	req.deadline_ms = DEFAULT_DEADLINE_MS
	have_file, have_steps, have_deadline := false, false, false
	o: Opts
	i := 0
	for i < len(args) {
		a := args[i]
		// Options precede exactly one file: nothing may follow it.
		if have_file || len(a) == 0 || !no_nul(a) {
			return {}, .Usage
		}
		if a[0] != '-' {
			have_file = true
			req.path = a
			i += 1
			continue
		}
		if a == "--authorize-launch" {
			if o.auth {
				return {}, .Usage
			}
			o.auth = true
			i += 1
			continue
		}
		if standalone && a == "--trusted-profile" {
			if o.trust {
				return {}, .Usage
			}
			o.trust = true
			i += 1
			continue
		}
		switch a {
		case "--max-steps", "--deadline-ms", "--claude", "--workdir", "--home", "--model":
		case "--codex", "--antigravity", "--protocol", "--grant-launcher", "--executable",
		     "--scratch-root", "--node", "--grant-model":
			if !standalone {
				return {}, .Usage
			}
		case:
			return {}, .Usage
		}
		i += 1
		if i >= len(args) {
			return {}, .Usage
		}
		v := args[i]
		if len(v) == 0 || v[0] == '-' || !no_nul(v) {
			return {}, .Usage
		}
		ok := true
		switch a {
		case "--max-steps":
			if have_steps { return {}, .Usage }
			have_steps = true
			n: u64
			n, ok = parse_decimal(v, 1, MAX_BUDGET)
			req.max_steps = u32(n)
		case "--deadline-ms":
			if have_deadline { return {}, .Usage }
			have_deadline = true
			req.deadline_ms, ok = parse_decimal(v, 1, MAX_DEADLINE_MS)
		case "--claude":
			if o.claude { return {}, .Usage }
			o.claude = true
			o.exe_value = v
			ok = abs_path_ok(v, MAX_PATH_BYTES)
		case "--codex":
			if o.codex { return {}, .Usage }
			o.codex = true
			o.exe_value = v
			ok = abs_path_ok(v, MAX_PATH_BYTES)
		case "--antigravity":
			if o.agy { return {}, .Usage }
			o.agy = true
			o.exe_value = v
			ok = abs_path_ok(v, MAX_PATH_BYTES)
		case "--executable":
			if o.exe { return {}, .Usage }
			o.exe = true
			o.exe_value = v
			ok = abs_path_ok(v, MAX_PATH_BYTES)
		case "--workdir":
			if o.workdir { return {}, .Usage }
			o.workdir = true
			o.workdir_value = v
			ok = abs_path_ok(v, MAX_WORKDIR_BYTES)
		case "--home":
			if o.home { return {}, .Usage }
			o.home = true
			o.home_value = v
			ok = abs_path_ok(v, MAX_HOME_BYTES)
		case "--scratch-root":
			if o.scratch { return {}, .Usage }
			o.scratch = true
			o.scratch_value = v
			ok = abs_path_ok(v, MAX_HOME_BYTES)
		case "--protocol":
			if o.protocol { return {}, .Usage }
			o.protocol = true
			o.protocol_value = v
		case "--grant-launcher":
			if o.launcher { return {}, .Usage }
			o.launcher = true
			o.launcher_value = v
		case "--node":
			if o.node { return {}, .Usage }
			o.node = true
			o.node_value = v
			ok = node_ok(v)
		case "--model":
			if o.model { return {}, .Usage }
			o.model = true
			o.model_value = v
			// Protocol models carry slashes and are judged by the route rule.
			ok = len(v) <= MAX_MODEL_BYTES
		case "--grant-model":
			if o.grant_model { return {}, .Usage }
			o.grant_model = true
			o.grant_model_value = v
			ok = len(v) <= MAX_MODEL_BYTES
		}
		if !ok {
			return {}, .Usage
		}
		i += 1
	}
	if !have_file {
		return {}, .Usage
	}
	any_option := o.auth || o.claude || o.codex || o.agy || o.protocol || o.launcher || o.exe ||
	              o.workdir || o.home || o.scratch || o.node || o.model || o.grant_model || o.trust
	if !any_option {
		return req, .None
	}
	selectors := b2i(o.claude) + b2i(o.codex) + b2i(o.agy) + b2i(o.protocol)
	// Exactly one grant row. Missing, mixed or partial selection is usage.
	if !o.auth || selectors != 1 || !o.workdir {
		return {}, .Usage
	}
	if o.claude {
		// The legacy row and nothing else.
		extra := o.trust || o.scratch || o.node || o.grant_model || o.launcher || o.exe
		if extra ||!o.home || (o.model && !model_ok(o.model_value)) {
			return {}, .Usage
		}
		req.has_grant = true
		req.grant = Grant {
			executable  = o.exe_value,
			working_dir = o.workdir_value,
			home        = o.home_value,
			model       = o.model_value,
		}
		return req, .None
	}
	if !o.node || !o.model {
		return {}, .Usage
	}
	g := Grant {
		executable         = o.exe_value,
		working_dir        = o.workdir_value,
		child_per_dispatch = true,
		standalone         = Standalone{active = true, node_id = o.node_value},
	}
	offer := Offer{node_id = o.node_value, model = o.model_value}
	switch {
	case o.codex:
		complete := o.trust && o.home && !o.scratch && !o.launcher && !o.exe && !o.grant_model
		offer.route, offer.complete = .Codex, complete
		g.route, g.home, g.model, g.effort_medium = .Codex, o.home_value, o.model_value, true
	case o.agy:
		complete := o.scratch && !o.trust && !o.home && !o.launcher && !o.exe && !o.grant_model &&
		            agy_name_ok(o.exe_value)
		offer.route, offer.complete = .Antigravity, complete
		g.route, g.home, g.model = .Antigravity, o.scratch_value, o.model_value
	case:
		route, known := parse_grant_profile(o.protocol_value)
		if !known {
			return {}, .Usage
		}
		complete := o.launcher && o.exe && o.scratch && o.grant_model && !o.trust && !o.home
		offer.route, offer.complete = route, complete
		offer.launcher, offer.grant_model = o.launcher_value, o.grant_model_value
		g.route, g.home = route, o.scratch_value
		g.standalone.model = o.model_value
	}
	if !offer_static_ok(offer) {
		return {}, .Usage
	}
	// Clean, disjoint scratch and a launcher outside both directories. Codex
	// placement is a filesystem rule checked by the host before arm.
	if g.route != .Codex && !adapter.protocol_paths_clean(g.executable, g.working_dir, g.home) {
		return {}, .Usage
	}
	if !grant_valid(&g) {
		return {}, .Usage
	}
	req.has_grant = true
	req.grant = g
	return req, .None
}

// An Antigravity launcher is an executable file named exactly agy.
@(private)
agy_name_ok :: proc "contextless" (s: string) -> bool {
	return len(s) >= 5 && s[len(s) - 4:] == "/agy"
}

// Construct the explicit durable Codex watch grant without entering the
// standalone grammar. Filesystem placement and plan access are checked at
// admission and at the fresh child boundary.
watch_codex_grant :: proc(executable, workdir, home, model: string, authorized, trusted: bool) -> (Grant, bool) {
	if !authorized || !trusted {return {}, false}
	grant := Grant{
		executable = executable,
		working_dir = workdir,
		home = home,
		model = model,
		route = .Codex,
		effort_medium = true,
		child_per_dispatch = true,
	}
	if !grant_valid(&grant) {return {}, false}
	return grant, true
}
