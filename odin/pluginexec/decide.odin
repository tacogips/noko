// Pure launch and acquisition admission for legacy plugin commands.
// Contract: docs/migration/noko-legacy-plugin-exec-acquire.md
// This package performs no file, network or process effect.
package pluginexec

import reg "../pluginregistry"

// Seeded defects for negative controls only. Production builds leave it empty.
MUTANT :: #config(PLUGINEXEC_MUTANT, "")

// Facts the adapter established about one command or action before launch.
Launch_Facts :: struct {
	denied:             bool,
	disabled:           bool,
	ambiguous:          bool,
	manifest_digest_ok: bool,
	manifest_id_ok:     bool,
	binary_ok:          bool,
	tiered:             bool,
	tier:               reg.Tier,
	required:           reg.Tier,
}

Launch_Refusal :: enum u8 {
	None,
	Denied,
	Disabled,
	Ambiguous,
	Manifest_Drift,
	Identity_Drift,
	Binary_Drift,
	Untiered,
	Under_Tier,
}

decide_launch :: proc(f: Launch_Facts) -> Launch_Refusal {
	if f.denied && MUTANT != "allow_denied" {return .Denied}
	if f.disabled {return .Disabled}
	if f.ambiguous {return .Ambiguous}
	if MUTANT != "skip_drift" {
		if !f.manifest_digest_ok {return .Manifest_Drift}
		if !f.manifest_id_ok {return .Identity_Drift}
		if !f.binary_ok {return .Binary_Drift}
	}
	if MUTANT != "skip_trust" {
		if !f.tiered {return .Untiered}
		if f.tier < f.required {return .Under_Tier}
	}
	return .None
}

launch_refusal_text :: proc(r: Launch_Refusal) -> string {
	switch r {
	case .None:
		return ""
	case .Denied:
		return "plugin command denied by policy"
	case .Disabled:
		return "plugin is disabled"
	case .Ambiguous:
		return "ambiguous plugin command or action"
	case .Manifest_Drift:
		return "plugin manifest changed since registration"
	case .Identity_Drift:
		return "plugin manifest identity changed since registration"
	case .Binary_Drift:
		return "plugin executable changed since registration"
	case .Untiered:
		return "plugin has no recorded trust tier"
	case .Under_Tier:
		return "plugin trust tier is below the required tier"
	}
	return "plugin launch refused"
}

Acquire_Facts :: struct {
	installed:     bool,
	build_hooks:   bool,
	signature_ok:  bool,
	serial:        u64,
	stored_serial: u64,
}

Acquire_Refusal :: enum u8 {
	None,
	Installed,
	Signature,
	Serial_Rollback,
	Build_Hooks,
}

decide_acquire :: proc(f: Acquire_Facts) -> Acquire_Refusal {
	if f.installed {return .Installed}
	if !f.signature_ok {return .Signature}
	if f.serial < f.stored_serial && MUTANT != "allow_serial_rollback" {return .Serial_Rollback}
	if f.build_hooks && MUTANT != "allow_build_hook" {return .Build_Hooks}
	return .None
}

acquire_refusal_text :: proc(r: Acquire_Refusal) -> string {
	switch r {
	case .None:
		return ""
	case .Installed:
		return "plugin is already installed or linked"
	case .Signature:
		return "no trusted signature"
	case .Serial_Rollback:
		return "catalog serial is older than the last accepted serial"
	case .Build_Hooks:
		return "catalog plugin declares build hooks"
	}
	return "plugin acquisition refused"
}

@(private)
slug :: proc(s: string) -> bool {
	if len(s) == 0 {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case:
			return false
		}
	}
	return true
}

@(private)
MAX_RULE_PARTS :: 32

// Split a denial rule on single spaces. A malformed rule yields ok = false.
@(private)
rule_parts :: proc(rule: string, out: ^[MAX_RULE_PARTS]string) -> (n: int, ok: bool) {
	start := 0
	for i in 0 ..= len(rule) {
		if i < len(rule) && rule[i] != ' ' {continue}
		part := rule[start:i]
		start = i + 1
		if !slug(part) || n == MAX_RULE_PARTS {return 0, false}
		out[n] = part
		n += 1
	}
	return n, true
}

@(private)
find_flag :: proc(flags: []Flag, name: string) -> (int, bool) {
	for flag, i in flags {
		if flag.name == name {return i, true}
	}
	return 0, false
}

// A rule naming the whole command refuses it before any argument is known.
command_denied_by_name :: proc(name: string, denials: []string) -> bool {
	for rule in denials {
		if rule == name {return true}
	}
	return false
}

// Whether the final child arguments pass the configured denials. argv includes
// the manifest's fixed prefix. Unknown or malformed leading flags fail closed.
command_allowed :: proc(command: Command, argv: []string, denials: []string) -> bool {
	paths := false
	parts: [MAX_RULE_PARTS]string
	for rule in denials {
		n, ok := rule_parts(rule, &parts)
		if !ok {return false}
		if parts[0] == command.name {
			if n == 1 {return false}
			paths = true
		}
	}
	if !paths {return true}
	if !command.has_flags || len(command.flags) > 128 {return false}
	seen: [128]bool
	index := 0
	for index < len(argv) {
		arg := argv[index]
		if len(arg) == 0 || arg[0] != '-' {break}
		if len(arg) < 2 || arg[1] != '-' {return false}
		raw := arg[2:]
		name, inline := raw, ""
		has_inline := false
		for i in 0 ..< len(raw) {
			if raw[i] == '=' {
				name, inline, has_inline = raw[:i], raw[i + 1:], true
				break
			}
		}
		at, found := find_flag(command.flags, name)
		if !found {return false}
		flag := command.flags[at]
		if !flag.repeatable && seen[at] {return false}
		seen[at] = true
		if !flag.takes_value && has_inline {return false}
		if flag.takes_value {
			if has_inline && inline == "" {return false}
			if !has_inline {
				index += 1
				if index >= len(argv) || len(argv[index]) == 0 || argv[index][0] == '-' {return false}
			}
		}
		index += 1
	}
	operation := argv[min(index, len(argv)):]
	for rule in denials {
		n, _ := rule_parts(rule, &parts)
		if parts[0] != command.name || n < 2 || len(operation) < n - 1 {continue}
		matched := true
		for k in 1 ..< n {
			if operation[k - 1] != parts[k] {
				matched = false
				break
			}
		}
		if matched {return false}
	}
	return true
}

// Minimum tier for declared host scopes and working directory access.
required_tier :: proc(scopes: []string, write_cwd: bool) -> (tier: reg.Tier, ok: bool) {
	tier = write_cwd ? .Write : .Read
	for scope in scopes {
		first := -1
		second := -1
		for i in 0 ..< len(scope) {
			if scope[i] != ':' {continue}
			if first < 0 {first = i} else if second < 0 {second = i} else {return tier, false}
		}
		if first < 1 {return tier, false}
		action := second < 0 ? scope[first + 1:] : scope[first + 1:second]
		needed: reg.Tier
		switch {
		case second < 0 && action == "read":
			needed = .Read
		case second < 0 && action == "write":
			needed = .Write
		case second >= 0 && action == "emit" && second + 1 < len(scope):
			needed = .Emit
		case:
			return tier, false
		}
		if needed > tier {tier = needed}
	}
	return tier, true
}

@(private)
SYSTEM_PROTECTED := [?]string{"/usr/bin", "/bin", "/usr/sbin", "/sbin"}

@(private)
overlaps :: proc(a, b: string) -> bool {
	return reg.within(a, b) || reg.within(b, a)
}

// All paths are canonical. project_plugins is empty when cwd has no store.
protected_cwd :: proc(cwd, home_dir, home_plugins, project_plugins, executable_dir: string) -> bool {
	if cwd == "/" || cwd == home_dir {return true}
	for i in 0 ..< len(cwd) {
		MARK :: "/.noko/plugins"
		if i + len(MARK) <= len(cwd) && cwd[i:i + len(MARK)] == MARK && (i + len(MARK) == len(cwd) || cwd[i + len(MARK)] == '/') {
			return true
		}
	}
	for path in SYSTEM_PROTECTED {
		if overlaps(cwd, path) {return true}
	}
	if overlaps(cwd, home_plugins) {return true}
	if project_plugins != "" && overlaps(cwd, project_plugins) {return true}
	return executable_dir != "" && overlaps(cwd, executable_dir)
}
