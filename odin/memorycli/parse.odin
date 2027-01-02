// The noko memory command over the private versioned store.
//
// parse turns borrowed argv into a typed Request or a usage refusal without
// any effect. run (run_darwin.odin) then reads bounded stdin when the verb
// takes a value, performs exactly one store call and writes the verified
// result. Nothing here reads a path other than the named store.
package memorycli

import memory "../memory"

Command :: enum u8 {
	Get,
	Put,
	Update,
	Delete,
	History,
	Diff,
	Restore,
	Snapshot, // retention capture by options, also the group for help
	Snapshot_Capture,
	Snapshot_List,
	Snapshot_Inspect,
	Snapshot_Get,
	Pin,
	Unpin,
	Stage,
	Release,
	Rebuild,
	Query,
	Gc,
}

// Names of the top level verbs. The snapshot group has its own sub-verbs.
@(rodata)
COMMAND_NAMES := [Command]string {
	.Get              = "get",
	.Put              = "put",
	.Update           = "update",
	.Delete           = "delete",
	.History          = "history",
	.Diff             = "diff",
	.Restore          = "restore",
	.Snapshot         = "snapshot",
	.Snapshot_Capture = "",
	.Snapshot_List    = "",
	.Snapshot_Inspect = "",
	.Snapshot_Get     = "snapshot-get",
	.Pin              = "pin",
	.Unpin            = "unpin",
	.Stage            = "stage",
	.Release          = "release",
	.Rebuild          = "rebuild",
	.Query            = "query",
	.Gc               = "gc",
}

@(rodata)
SNAPSHOT_NAMES := [3]struct {
	name: string,
	cmd:  Command,
} {
	{"capture", .Snapshot_Capture},
	{"list", .Snapshot_List},
	{"inspect", .Snapshot_Inspect},
}

Flag :: enum u8 {
	Store,
	Scope,
	Key,
	Expected,
	Delivery,
	Version,
	Before,
	Limit,
	From,
	To,
	Id,
	Expires_At,
	After,
	Dry_Run, // takes no value
	Apply,
}
Flags :: bit_set[Flag;u16]

@(rodata)
FLAG_NAMES := [Flag]string {
	.Store      = "--store",
	.Scope      = "--scope",
	.Key        = "--key",
	.Expected   = "--expected",
	.Delivery   = "--delivery",
	.Version    = "--version",
	.Before     = "--before",
	.Limit      = "--limit",
	.From       = "--from",
	.To         = "--to",
	.Id         = "--id",
	.Expires_At = "--expires-at",
	.After      = "--after",
	.Dry_Run    = "--dry-run",
	.Apply      = "--apply",
}

// Flags a verb accepts and the subset it requires.
allowed :: proc(c: Command) -> (all, required: Flags) {
	common := Flags{.Store, .Scope, .Key}
	switch c {
	case .Snapshot_Capture:
		w := Flags{.Store, .Scope, .Id, .Expected, .Delivery, .Expires_At}
		return w, w
	case .Snapshot_List:
		return {.Store, .Scope, .After, .Limit}, {.Store, .Scope}
	case .Restore:
		w := Flags{.Store, .Scope, .Id, .Expected, .Delivery}
		return w, w
	case .Snapshot, .Snapshot_Inspect, .Pin, .Unpin, .Stage, .Release:
		w := Flags{.Store, .Scope, .Id}
		return w, w
	case .Snapshot_Get:
		w := Flags{.Store, .Scope, .Id, .Key}
		return w, w
	case .Rebuild:
		return {.Store}, {.Store}
	case .Query:
		return {.Store, .Scope, .Limit, .After}, {.Store, .Scope, .Limit}
	case .Gc:
		return {.Store, .Limit, .After, .Dry_Run, .Apply}, {.Store, .Limit}
	case .Get:
		return common + {.Version}, common
	case .Put, .Update, .Delete:
		w := common + {.Expected, .Delivery}
		return w, w
	case .History:
		return common + {.Before, .Limit}, common
	case .Diff:
		return common + {.From, .To}, common + {.From, .To}
	}
	return {}, {}
}

takes_value :: proc(c: Command) -> bool {
	return c == .Put || c == .Update || c == .Stage
}

// Lowercase hexadecimal of exactly 32 bytes.
parse_hex_digest :: proc(s: string) -> (d: memory.Digest, ok: bool) {
	if len(s) != 64 {
		return {}, false
	}
	for i in 0 ..< 32 {
		hi, lo: u8
		for c, j in transmute([]u8)s[2 * i:2 * i + 2] {
			v: u8
			switch {
			case c >= '0' && c <= '9':
				v = c - '0'
			case c >= 'a' && c <= 'f':
				v = c - 'a' + 10
			case:
				return {}, false
			}
			if j == 0 {
				hi = v
			} else {
				lo = v
			}
		}
		d[i] = hi << 4 | lo
	}
	return d, true
}

MAX_STORE :: 1024

Usage :: enum u8 {
	None,
	Help_Root,
	Help_Verb,
	Bad,
}

// A parsed invocation. Every string borrows argv.
Request :: struct {
	cmd:      Command,
	store:    string,
	scope:    string,
	key:      string,
	delivery: string,
	expected: u64,
	version:  u64, // zero selects the head for get
	before:   u64, // zero means no bound
	limit:    int,
	from:     u64,
	to:       u64,
	id:       string,
	after:    string, // list or query cursor, empty means from the start
	expires:  u64,
	cursor:   memory.Digest, // gc cursor
	has_cursor: bool,
	apply:    bool, // gc --apply, otherwise a dry run
	token:    memory.Digest,
}

// Canonical decimal through 2^63 minus 1. No sign, no leading zero, no space.
parse_u63 :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) < 1 || len(s) > 19 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (memory.MAX_VERSION - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}

parse :: proc(input: []string) -> (req: Request, usage: Usage) {
	if len(input) == 0 {
		return {}, .Bad
	}
	if len(input) == 1 && (input[0] == "--help" || input[0] == "-h") {
		return {}, .Help_Root
	}
	found := false
	for name, c in COMMAND_NAMES {
		if len(name) > 0 && input[0] == name {
			req.cmd = c
			found = true
		}
	}
	if !found {
		return {}, .Bad
	}
	args := input
	if req.cmd == .Snapshot {
		// `snapshot capture|list|inspect` by exact sub-command, otherwise the
		// option form `snapshot --id`. A sub-command is re-based so flags start
		// at 1. Anything mixing the two fails the flag checks below.
		if len(args) < 2 {
			return {}, .Bad
		}
		for entry in SNAPSHOT_NAMES {
			if args[1] == entry.name {
				req.cmd = entry.cmd
				args = input[1:]
				// args is re-based, so a second look would read past the name.
				break
			}
		}
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		return req, .Help_Verb
	}
	all, required := allowed(req.cmd)
	seen: Flags
	for i := 1; i < len(args); i += 2 {
		flag: Flag
		known := false
		for name, f in FLAG_NAMES {
			if args[i] == name {
				flag = f
				known = true
			}
		}
		if !known || flag not_in all || flag in seen {
			return {}, .Bad
		}
		seen += {flag}
		if flag == .Dry_Run {
			// The only flag without a value.
			i -= 1
			continue
		}
		if i + 1 >= len(args) {
			return {}, .Bad
		}
		value := args[i + 1]
		ok := true
		n: u64
		switch flag {
		case .Store:
			req.store = value
			ok = len(value) >= 1 && len(value) <= MAX_STORE
		case .Scope:
			req.scope = value
			ok = memory.valid_name(value)
		case .Key:
			req.key = value
			ok = memory.valid_name(value)
		case .Delivery:
			req.delivery = value
			ok = memory.valid_name(value)
		case .Expected:
			req.expected, ok = parse_u63(value)
		case .Version:
			req.version, ok = parse_u63(value)
			ok = ok && req.version >= 1
		case .Before:
			req.before, ok = parse_u63(value)
			ok = ok && req.before >= 1
		case .Limit:
			n, ok = parse_u63(value)
			ok = ok && n >= 1 && n <= memory.MAX_LIMIT
			req.limit = int(n)
		case .From:
			req.from, ok = parse_u63(value)
			ok = ok && req.from >= 1
		case .To:
			req.to, ok = parse_u63(value)
			ok = ok && req.to >= 1
		case .Id:
			req.id = value
			ok = memory.valid_name(value)
		case .After:
			// The collection cursor is a digest, the other cursors are names.
			if req.cmd == .Gc {
				req.cursor, ok = parse_hex_digest(value)
				req.has_cursor = ok
			} else {
				req.after = value
				ok = memory.valid_name(value)
			}
		case .Expires_At:
			req.expires, ok = parse_u63(value)
			ok = ok && req.expires >= 1
		case .Dry_Run:
			ok = false
		case .Apply:
			req.token, ok = parse_hex_digest(value)
			req.apply = ok
		}
		if !ok {
			return {}, .Bad
		}
	}
	if required - seen != {} {
		return {}, .Bad
	}
	// Collection is either a dry run or an apply, never both and never neither.
	if req.cmd == .Gc && (.Dry_Run in seen) == (.Apply in seen) {
		return {}, .Bad
	}
	if (req.cmd == .History || req.cmd == .Snapshot_List) && .Limit not_in seen {
		req.limit = memory.DEFAULT_LIMIT
	}
	return req, .None
}
