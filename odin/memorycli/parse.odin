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
}

@(rodata)
COMMAND_NAMES := [Command]string {
	.Get     = "get",
	.Put     = "put",
	.Update  = "update",
	.Delete  = "delete",
	.History = "history",
	.Diff    = "diff",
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
}
Flags :: bit_set[Flag;u16]

@(rodata)
FLAG_NAMES := [Flag]string {
	.Store    = "--store",
	.Scope    = "--scope",
	.Key      = "--key",
	.Expected = "--expected",
	.Delivery = "--delivery",
	.Version  = "--version",
	.Before   = "--before",
	.Limit    = "--limit",
	.From     = "--from",
	.To       = "--to",
}

// Flags a verb accepts and the subset it requires.
allowed :: proc(c: Command) -> (all, required: Flags) {
	common := Flags{.Store, .Scope, .Key}
	switch c {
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
	return c == .Put || c == .Update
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

parse :: proc(args: []string) -> (req: Request, usage: Usage) {
	if len(args) == 0 {
		return {}, .Bad
	}
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return {}, .Help_Root
	}
	found := false
	for name, c in COMMAND_NAMES {
		if args[0] == name {
			req.cmd = c
			found = true
		}
	}
	if !found {
		return {}, .Bad
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		return req, .Help_Verb
	}
	all, required := allowed(req.cmd)
	seen: Flags
	if len(args) % 2 != 1 {
		return {}, .Bad
	}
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
		}
		if !ok {
			return {}, .Bad
		}
	}
	if required - seen != {} {
		return {}, .Bad
	}
	if req.cmd == .History && .Limit not_in seen {
		req.limit = memory.DEFAULT_LIMIT
	}
	return req, .None
}
