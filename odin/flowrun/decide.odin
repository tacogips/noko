package flowrun

// Argv for `noko workflow run` (design.md "CLI contract"). Pure. Any option
// order, separate nonempty values, each flag once. Unknown options, extra
// operands, NUL, a leading dash on the file or a value, stdin ("-"), equals
// forms and terminators are all usage errors. Nothing here opens a file.

import "core:unicode/utf8"

Request :: struct {
	help:        bool,
	path:        string, // borrowed from argv
	max_steps:   u32,
	deadline_ms: u64,
	has_grant:   bool,
	grant:       Grant, // borrowed from argv
	// Codex route (selector is the first tail word `--codex`).
	codex:       bool,
	codex_help:  bool,
	usage_flag:  bool,
	codex_exe:   string, // borrowed from argv
	codex_home:  string,
	codex_model: string,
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

@(private)
model_ok :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_MODEL_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		alnum := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		if i == 0 {
			if !alnum {
				return false
			}
		} else if !(alnum || ch == '.' || ch == '_' || ch == ':' || ch == '-') {
			return false
		}
	}
	return true
}

// `args` is argv after `workflow run`.
decide :: proc(args: []string) -> (req: Request, code: Code) {
	if len(args) == 1 && args[0] == "--help" {
		return Request{help = true}, .None
	}
	if len(args) == 1 && args[0] == "--codex-help" {
		return Request{help = true, codex_help = true}, .None
	}
	if len(args) >= 1 && len(args[0]) >= 8 && args[0][:8] == "--codex=" {
		// Equals form of the selector is Codex-grammar usage (fixed line).
		return {}, .Usage
	}
	if len(args) >= 1 && args[0] == "--codex" {
		return decide_codex(args)
	}
	req.max_steps = MAX_BUDGET
	req.deadline_ms = DEFAULT_DEADLINE_MS
	have_file, have_steps, have_deadline := false, false, false
	have_auth, have_claude, have_workdir, have_home, have_model, have_usage := false, false, false, false, false, false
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
			if have_auth {
				return {}, .Usage
			}
			have_auth = true
			i += 1
			continue
		}
		if a == "--usage" {
			if have_usage {
				return {}, .Usage
			}
			have_usage = true
			req.usage_flag = true
			i += 1
			continue
		}
		switch a {
		case "--max-steps", "--deadline-ms", "--claude", "--workdir", "--home", "--model":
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
			if have_claude { return {}, .Usage }
			have_claude = true
			req.grant.executable = v
			ok = abs_path_ok(v, MAX_PATH_BYTES)
		case "--workdir":
			if have_workdir { return {}, .Usage }
			have_workdir = true
			req.grant.working_dir = v
			ok = abs_path_ok(v, MAX_WORKDIR_BYTES)
		case "--home":
			if have_home { return {}, .Usage }
			have_home = true
			req.grant.home = v
			ok = abs_path_ok(v, MAX_HOME_BYTES)
		case "--model":
			if have_model { return {}, .Usage }
			have_model = true
			req.grant.model = v
			ok = model_ok(v)
		}
		if !ok {
			return {}, .Usage
		}
		i += 1
	}
	if !have_file {
		return {}, .Usage
	}
	// The launcher group is all or none. A model needs the group.
	group := have_auth && have_claude && have_workdir && have_home
	if (have_auth || have_claude || have_workdir || have_home || have_model) && !group {
		return {}, .Usage
	}
	req.has_grant = group
	return req, .None
}

// Codex grammar: --codex PATH, then any-order options, then exactly one FILE.
// Deadline is capped at 300000 ms on this route (design-review note 5).
decide_codex :: proc(args: []string) -> (req: Request, code: Code) {
	if len(args) < 2 {
		return {}, .Usage
	}
	req.codex = true
	req.max_steps = MAX_BUDGET
	req.deadline_ms = DEFAULT_DEADLINE_MS
	exe := args[1]
	if len(exe) == 0 || exe[0] == '-' || !no_nul(exe) || !abs_path_ok(exe, 1023) {
		return {}, .Usage
	}
	req.codex_exe = exe
	have_file, have_steps, have_deadline := false, false, false
	have_auth, have_restr, have_workdir, have_home, have_chome, have_model, have_usage := false, false, false, false, false, false, false
	workdir, home: string
	i := 2
	for i < len(args) {
		a := args[i]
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
			if have_auth { return {}, .Usage }
			have_auth = true
			i += 1
			continue
		}
		if a == "--restricted-profile" {
			if have_restr { return {}, .Usage }
			have_restr = true
			i += 1
			continue
		}
		if a == "--usage" {
			if have_usage { return {}, .Usage }
			have_usage = true
			req.usage_flag = true
			i += 1
			continue
		}
		switch a {
		case "--max-steps", "--deadline-ms", "--workdir", "--home", "--codex-home", "--model":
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
			req.deadline_ms, ok = parse_decimal(v, 1, 300_000)
		case "--workdir":
			if have_workdir { return {}, .Usage }
			have_workdir = true
			workdir = v
			ok = abs_path_ok(v, MAX_WORKDIR_BYTES)
		case "--home":
			if have_home { return {}, .Usage }
			have_home = true
			home = v
			ok = abs_path_ok(v, 1023)
		case "--codex-home":
			if have_chome { return {}, .Usage }
			have_chome = true
			req.codex_home = v
			ok = abs_path_ok(v, 1023)
		case "--model":
			if have_model { return {}, .Usage }
			have_model = true
			req.codex_model = v
			ok = len(v) >= 1 && len(v) <= MAX_MODEL_BYTES
		}
		if !ok {
			return {}, .Usage
		}
		i += 1
	}
	if !have_file || !have_auth || !have_restr || !have_workdir || !have_home || !have_chome || !have_model {
		return {}, .Usage
	}
	req.grant.working_dir = workdir
	req.grant.home = home
	req.grant.model = req.codex_model
	return req, .None
}
