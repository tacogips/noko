// Typed plugin execution policy decisions. No files, transport or processes.
// Contracts: docs/migration/noko-plugin-owner-policy.md and
// docs/migration/noko-durable-local-plugin-config.md
package pluginpolicy

import "base:runtime"

// Seeded defects for negative controls only. Production builds leave it empty.
MUTANT :: #config(PLUGINPOLICY_MUTANT, "")

Scope :: enum u8 {
	User,
	Project,
}

Op :: enum u8 {
	Config_Dir,
	Show,
	Deny,
	Allow,
	Set_Auto_Install,
	Set_Sandbox,
	Set_Egress,
}

// One parsed operation. All strings and slices are borrowed for one call.
Request :: struct {
	op:          Op,
	scope:       Scope,
	operand:     string, // rule, plugin ID or release ID
	enabled:     bool, // auto-install on, or sandbox true
	has_release: bool,
	clear:       bool,
	hosts:       []string,
}

Refusal :: enum u8 {
	None,
	Usage,
	Project_Relax,
	Bad_Plugin_ID,
	Bad_Host,
	Project_Shadow,
	Release_Changed,
	Release_Conflict,
	Bad_Rule,
	Bad_Release,
	Sandbox_Approval,
	Egress_Approval,
	Sandbox_Revocation,
	Egress_Revocation,
}

refusal_text :: proc(r: Refusal) -> string {
	switch r {
	case .None:
		return ""
	case .Usage:
		return "invalid plugin config operation"
	case .Project_Relax:
		return "project configuration cannot relax execution policy"
	case .Bad_Plugin_ID:
		return "invalid plugin ID"
	case .Bad_Host:
		return "invalid egress host"
	case .Project_Shadow:
		return "project plugin cannot receive execution approval"
	case .Release_Changed:
		return "installed release changed since verification"
	case .Release_Conflict:
		return "release approval conflicts with a stored approval"
	case .Bad_Rule:
		return "invalid denied command rule"
	case .Bad_Release:
		return "invalid release ID"
	case .Sandbox_Approval:
		return "sandbox opt-out requires an approved immutable release"
	case .Egress_Approval:
		return "egress approval requires an approved immutable release"
	case .Sandbox_Revocation:
		return "no matching sandbox approval to revoke"
	case .Egress_Revocation:
		return "no matching egress approval to revoke"
	}
	return "invalid plugin config operation"
}

@(private)
lower_digit_hyphen :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '-'
}

// [a-z0-9-]+( [a-z0-9-]+)* matched in full.
valid_rule :: proc(rule: string) -> bool {
	part := 0
	for i in 0 ..< len(rule) {
		if rule[i] == ' ' {
			if part == 0 {return false}
			part = 0
			continue
		}
		if !lower_digit_hyphen(rule[i]) {return false}
		part += 1
	}
	return part > 0
}

valid_plugin_id :: proc(id: string) -> bool {
	if len(id) < 1 || len(id) > 64 {return false}
	for i in 0 ..< len(id) {
		if !lower_digit_hyphen(id[i]) {return false}
	}
	return id[0] != '-' && id[len(id) - 1] != '-'
}

// The historical manifest grammar intersected with the current one. It bounds
// IDs that select a config directory or name an approved release.
MAX_OWNED_ID_BYTES :: 63

@(private, rodata)
RESERVED_ID_PREFIXES := [?]string{"apple", "kaiba", "monja"}
@(private, rodata)
RESERVED_IDS := [?]string{"noko", "all", "local"}

valid_owned_id :: proc(id: string) -> bool {
	if !valid_plugin_id(id) || len(id) > MAX_OWNED_ID_BYTES {return false}
	for prefix in RESERVED_ID_PREFIXES {
		if len(id) >= len(prefix) && id[:len(prefix)] == prefix {return false}
	}
	for reserved in RESERVED_IDS {
		if id == reserved {return false}
	}
	return true
}

MAX_HOST_BYTES :: 253
MAX_LABEL_BYTES :: 63

// An exact ASCII DNS name of at least two labels with an alphabetic final one.
// Wildcards, ports, addresses, URLs, trailing dots and spaces all fail.
valid_host :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > MAX_HOST_BYTES {return false}
	start, labels := 0, 0
	final_alphabetic := false
	for i in 0 ..= len(host) {
		if i < len(host) && host[i] != '.' {continue}
		label := host[start:i]
		start = i + 1
		if len(label) == 0 || len(label) > MAX_LABEL_BYTES {return false}
		if label[0] == '-' || label[len(label) - 1] == '-' {return false}
		final_alphabetic = true
		for j in 0 ..< len(label) {
			switch label[j] {
			case 'a' ..= 'z', 'A' ..= 'Z':
			case '0' ..= '9', '-':
				final_alphabetic = false
			case:
				return false
			}
		}
		labels += 1
	}
	return labels >= 2 && final_alphabetic
}

// Dot separated identifiers of a prerelease or build suffix.
@(private)
valid_identifiers :: proc(text: string, strict_numeric: bool) -> bool {
	start := 0
	for i in 0 ..= len(text) {
		if i < len(text) && text[i] != '.' {
			c := text[i]
			if !(lower_digit_hyphen(c) || (c >= 'A' && c <= 'Z')) {return false}
			continue
		}
		part := text[start:i]
		start = i + 1
		if len(part) == 0 {return false}
		numeric := true
		for j in 0 ..< len(part) {
			if part[j] < '0' || part[j] > '9' {numeric = false}
		}
		if strict_numeric && numeric && len(part) > 1 && part[0] == '0' {return false}
	}
	return true
}

// A decimal u64 without leading zeros.
@(private)
valid_number :: proc(text: string) -> bool {
	if len(text) == 0 || (len(text) > 1 && text[0] == '0') {return false}
	value: u64
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {return false}
		digit := u64(text[i] - '0')
		if value > (max(u64) - digit) / 10 {return false}
		value = value * 10 + digit
	}
	return true
}

valid_semver :: proc(version: string) -> bool {
	core := version
	for i in 0 ..< len(core) {
		if core[i] == '+' {
			if !valid_identifiers(core[i + 1:], false) {return false}
			core = core[:i]
			break
		}
	}
	for i in 0 ..< len(core) {
		if core[i] == '-' {
			if !valid_identifiers(core[i + 1:], true) {return false}
			core = core[:i]
			break
		}
	}
	start, count := 0, 0
	for i in 0 ..= len(core) {
		if i < len(core) && core[i] != '.' {continue}
		if !valid_number(core[start:i]) {return false}
		start = i + 1
		count += 1
	}
	return count == 3
}

// PLUGIN@SEMVER+sha256:HEX
valid_release_id :: proc(release: string) -> bool {
	MARK :: "+sha256:"
	HEX :: 64
	cut := len(release) - len(MARK) - HEX
	if cut < 0 || release[cut:cut + len(MARK)] != MARK {return false}
	for i in cut + len(MARK) ..< len(release) {
		c := release[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {return false}
	}
	identity := release[:cut]
	for i in 0 ..< len(identity) {
		if identity[i] == '@' {
			return valid_owned_id(identity[:i]) && valid_semver(identity[i + 1:])
		}
	}
	return false
}

@(private)
valid_host_operands :: proc(hosts: []string) -> bool {
	if len(hosts) == 0 {return MUTANT == "open_hosts"}
	for host in hosts {
		if len(host) == 0 || host[0] == '-' {return false}
	}
	return true
}

// Grammar and scope only. It runs again at commit. An admitted release edit
// still needs decide_release over fresh evidence or a stored receipt.
admit :: proc(r: Request) -> Refusal {
	switch r.op {
	case .Config_Dir:
		return valid_owned_id(r.operand) ? .None : .Bad_Plugin_ID
	case .Show:
		return .None
	case .Deny:
		return valid_rule(r.operand) ? .None : .Bad_Rule
	case .Allow:
		if r.scope == .Project {return .Project_Relax}
		return valid_rule(r.operand) ? .None : .Bad_Rule
	case .Set_Auto_Install:
		if r.scope == .Project && r.enabled && MUTANT != "project_on" {return .Project_Relax}
		return .None
	case .Set_Sandbox:
		if r.scope == .Project {return .Project_Relax}
		if !r.has_release {return r.enabled ? .Usage : .Sandbox_Approval}
		return valid_release_id(r.operand) ? .None : .Bad_Release
	case .Set_Egress:
		if r.scope == .Project {return .Project_Relax}
		if !r.has_release {return .Usage}
		if !valid_release_id(r.operand) {return .Bad_Release}
		if r.clear {return len(r.hosts) == 0 ? .None : .Usage}
		if !valid_host_operands(r.hosts) {return .Usage}
		for host in r.hosts {
			if !valid_host(host) {return .Bad_Host}
		}
		return .None
	}
	return .Usage
}

// The two settings a layer may carry. Absence is distinct from false and empty.
Settings :: struct {
	has_rules:    bool,
	rules:        []string,
	auto_install: Maybe(bool),
}

@(private)
contains :: proc(rules: []string, rule: string) -> bool {
	for existing in rules {
		if existing == rule {return true}
	}
	return false
}

// Merged intent. User order is kept and each unseen project rule follows.
// Project false forces false. Project true never enables anything.
// The result owns its rules slice and borrows the rule strings.
merge :: proc(user, project: Settings, allocator: runtime.Allocator) -> (out: Settings, err: runtime.Allocator_Error) {
	rules := make([dynamic]string, 0, len(user.rules) + len(project.rules), allocator) or_return
	for rule in user.rules {append(&rules, rule)}
	if MUTANT != "drop_project_rules" {
		for rule in project.rules {
			if !contains(rules[:], rule) {append(&rules, rule)}
		}
	}
	out.has_rules = user.has_rules || project.has_rules
	out.rules = rules[:]
	out.auto_install = user.auto_install
	if enabled, present := project.auto_install.?; present && !enabled {out.auto_install = false}
	return
}

// Apply one admitted edit to one layer. A refused request changes nothing.
// The result owns its rules slice and borrows the rule strings.
apply :: proc(current: Settings, r: Request, allocator: runtime.Allocator) -> (out: Settings, err: runtime.Allocator_Error) {
	admitted := admit(r) == .None
	rules := make([dynamic]string, 0, len(current.rules) + 1, allocator) or_return
	for rule in current.rules {
		if admitted && r.op == .Allow && rule == r.operand {continue}
		append(&rules, rule)
	}
	out = current
	if admitted {
		#partial switch r.op {
		case .Deny:
			if !contains(rules[:], r.operand) {append(&rules, r.operand)}
			out.has_rules = true
		case .Allow:
			out.has_rules = true
		case .Set_Auto_Install:
			out.auto_install = r.enabled
		}
	}
	out.rules = rules[:]
	return
}

destroy_settings :: proc(s: ^Settings, allocator: runtime.Allocator) {
	delete(s.rules, allocator)
	s^ = {}
}

// Identity and exact bytes of one layer file, including its absence.
Stamp :: struct {
	present:       bool,
	device, inode: u64,
	content:       string,
}

stale :: proc(expected, current: Stamp) -> bool {
	if MUTANT == "accept_stale" {return false}
	if expected.present != current.present {return true}
	if !expected.present {return false}
	return expected.device != current.device || expected.inode != current.inode || expected.content != current.content
}
