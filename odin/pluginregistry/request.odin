// Typed decisions over the local plugin registry. This package performs no IO.
package pluginregistry

import "core:strings"

MAX_DOCUMENT_BYTES :: 4 * 1024 * 1024
MAX_MANIFEST_BYTES :: 16 * 1024 * 1024
MAX_RECORDS :: 4096
MAX_PATH_BYTES :: 4096
MAX_ID_BYTES :: 64

// Targeted mutants exist only for the replay controls. Production builds keep
// the empty default.
MUTANT :: #config(PLUGINREGISTRY_MUTANT, "")

Scope :: enum u8 {
	User,
	Project,
}

Op :: enum u8 {
	List,
	Enable,
	Disable,
	Log,
	Install,
	Link,
	Unlink,
	Uninstall,
	Update,
	Trust,
	Search,
}

// The operation words this package decodes, and their spellings.
OP_WORDS := [Op]string {
	.List      = "list",
	.Enable    = "enable",
	.Disable   = "disable",
	.Log       = "log",
	.Install   = "install",
	.Link      = "link",
	.Unlink    = "unlink",
	.Uninstall = "uninstall",
	.Update    = "update",
	.Trust     = "trust",
	.Search    = "search",
}

op_of :: proc(word: string) -> (op: Op, ok: bool) {
	for name, candidate in OP_WORDS {
		if name == word {return candidate, true}
	}
	return
}

// Verbs that add, remove or re-approve a registration. They name their scope.
is_lifecycle :: proc(op: Op) -> bool {
	switch op {
	case .Install, .Link, .Unlink, .Uninstall, .Update, .Trust:
		return true
	case .List, .Enable, .Disable, .Log, .Search:
		return false
	}
	return false
}

Format :: enum u8 {
	Text,
	Json,
}

// Strings borrow the argument vector.
Request :: struct {
	op:          Op,
	scope:       Scope,
	format:      Format,
	id:          string,
	working_dir: string,
	// The source directory of install, link and update.
	source:      string,
	query:       string,
	tier:        Tier,
	explicit:    bool,
	confirmed:   bool,
}

Status :: enum u8 {
	Ok,
	Usage,
	Invalid_ID,
	Invalid_Directory,
	Invalid_Document,
	Unsupported_Version,
	Limit,
	Not_Registered,
	Mismatch,
	Unsupported,
	Stale_Clock,
	Journal,
	Invalid_Log,
	Unsafe,
	IO,
	Busy,
	Stale,
	Uncertain,
	Memory,
	Already_Registered,
	Wrong_Kind,
	Unconfirmed,
	Not_Local,
	Invalid_Source,
}

// Bounded diagnostics. None of them carries an input, a path or an identifier.
status_text :: proc(s: Status) -> string {
	switch s {
	case .Ok:
		return ""
	case .Usage:
		return "usage: noko plugin {list [--output text|json]|enable <id>|disable <id>|log <id>|install <dir>|link <dir>|unlink <id>|uninstall <id>|update <id> <dir>|trust <id> --tier read|write|emit|search [query]} [--trust write|emit] [--yes] [--scope user|project] [--working-dir DIR]"
	case .Invalid_ID:
		return "invalid plugin ID"
	case .Invalid_Directory:
		return "invalid caller directory"
	case .Invalid_Document:
		return "invalid plugin registry document"
	case .Unsupported_Version:
		return "unsupported plugin registry version"
	case .Limit:
		return "plugin data exceeds its size limit"
	case .Not_Registered:
		return "plugin is not registered"
	case .Mismatch:
		return "plugin registration changed"
	case .Unsupported:
		return "plugin requires unsupported checks"
	case .Stale_Clock:
		return "system clock is older than the registration"
	case .Journal:
		return "plugin installation recovery is required"
	case .Invalid_Log:
		return "invalid plugin log"
	case .Unsafe:
		return "unsafe plugin storage"
	case .IO:
		return "plugin storage access failed"
	case .Busy:
		return "plugin registry lock is busy"
	case .Stale:
		return "plugin storage changed during the operation"
	case .Uncertain:
		return "plugin registry publication could not be confirmed"
	case .Memory:
		return "out of memory"
	case .Already_Registered:
		return "plugin is already registered"
	case .Wrong_Kind:
		return "plugin source kind does not support this operation"
	case .Unconfirmed:
		return "trust requires --yes"
	case .Not_Local:
		return "plugin was not registered locally"
	case .Invalid_Source:
		return "plugin source is not eligible for admission"
	}
	return "plugin operation failed"
}

// Lowercase letters, digits and internal hyphens. The historical parser is not
// available, so this is deliberately narrow.
valid_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_ID_BYTES {return false}
	if id[0] == '-' || id[len(id) - 1] == '-' {return false}
	for i in 0 ..< len(id) {
		switch id[i] {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case:
			return false
		}
	}
	return true
}

@(private)
parse_format :: proc(word: string) -> (format: Format, ok: bool) {
	switch word {
	case "text":
		return .Text, true
	case "json":
		return .Json, true
	}
	return
}

// `--flag value` or `--flag=value`. next is the index after what was consumed.
@(private)
flag_value :: proc(argv: []string, i: int, flag: string) -> (value: string, next: int, matched: bool) {
	a := argv[i]
	if a == flag {
		if i + 1 >= len(argv) {return "", i + 1, true}
		return argv[i + 1], i + 2, true
	}
	if len(a) > len(flag) && strings.has_prefix(a, flag) && a[len(flag)] == '=' {
		return a[len(flag) + 1:], i + 1, true
	}
	return "", i, false
}

// Only trust may name the read baseline.
@(private)
parse_tier :: proc(op: Op, word: string) -> (tier: Tier, ok: bool) {
	switch word {
	case "read":
		return .Read, op == .Trust
	case "write":
		return .Write, true
	case "emit":
		return .Emit, true
	}
	return
}

// argv starts at the operation word. A false result is a usage error.
parse_args :: proc(argv: []string) -> (r: Request, ok: bool) {
	if len(argv) == 0 {return}
	r.op = op_of(argv[0]) or_return
	tier_flag := ""
	#partial switch r.op {
	case .Install, .Link, .Update:
		tier_flag = "--trust"
	case .Trust:
		tier_flag = "--tier"
	}
	rest: [2]string
	n := 0
	scoped, formatted := false, false
	i := 1
	for i < len(argv) {
		a := argv[i]
		if a == "--scope" || a == "--working-dir" {
			if i + 1 >= len(argv) {return}
			v := argv[i + 1]
			if v == "" || strings.has_prefix(v, "-") {return}
			if a == "--scope" {
				scope: Scope
				switch v {
				case "user":
					scope = .User
				case "project":
					scope = .Project
				case:
					return
				}
				if scoped && scope != r.scope {return}
				r.scope, scoped = scope, true
			} else {
				if r.working_dir != "" && r.working_dir != v {return}
				r.working_dir = v
			}
			i += 2
			continue
		}
		if tier_flag != "" {
			if word, next, matched := flag_value(argv, i, tier_flag); matched {
				if r.explicit {return}
				r.tier = parse_tier(r.op, word) or_return
				r.explicit = true
				i = next
				continue
			}
			if a == "--yes" {
				if r.confirmed {return}
				r.confirmed = true
				i += 1
				continue
			}
		}
		if (r.op == .List || r.op == .Search) && a == "--output" {
			if formatted || i + 1 >= len(argv) {return}
			r.format = parse_format(argv[i + 1]) or_return
			formatted = true
			i += 2
			continue
		}
		if n == len(rest) || strings.has_prefix(a, "-") {return}
		rest[n] = a
		n += 1
		i += 1
	}
	switch r.op {
	case .List:
		return r, n == 0
	case .Search:
		if n > 1 {return}
		r.query = rest[0]
	case .Install, .Link:
		if n != 1 || rest[0] == "" {return}
		r.source = rest[0]
	case .Update:
		// The ID leads. Options may flank only what follows it.
		if n != 2 || argv[1] != rest[0] || rest[1] == "" {return}
		r.id, r.source = rest[0], rest[1]
	case .Trust:
		if n != 1 || !r.explicit {return}
		r.id = rest[0]
	case .Enable, .Disable, .Log, .Unlink, .Uninstall:
		if n != 1 {return}
		r.id = rest[0]
	}
	// Mutations of these verbs never default to a store.
	if is_lifecycle(r.op) && !scoped {return}
	return r, true
}

// The one caller directory that owns the selected store. No merging or
// fallback between scopes.
base_dir :: proc(scope: Scope, home, work: string) -> string {
	user := scope == .User
	when MUTANT == "cross_scope" {
		user = !user
	}
	return user ? home : work
}
