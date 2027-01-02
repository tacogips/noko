// Argument parsing and help for `noko storage`.
// See docs/migration/noko-storage-soko.md. Pure text in and out. Nothing here opens a
// descriptor, reads the environment or starts a process. Parsed text borrows argv.
package storagecli

import storage "../storage"

Usage :: enum u8 {
	None,
	Bad,
	Help_Root,
	Help_Verb,
}

// A descriptor number must name an inherited descriptor above the three standard ones.
FD_MIN :: 3
FD_MAX :: 255

LIMIT_DEFAULT :: storage.MAX_PAGE

Flag :: enum u8 {
	Dir_Fd,
	Grant_Fd,
	Attempt,
	Owner,
	Generation,
	Bucket,
	Key,
	Prefix,
	Limit,
	Cursor,
}

Flags :: bit_set[Flag;u16]

FLAG_NAMES :: [Flag]string {
	.Dir_Fd     = "--dir-fd",
	.Grant_Fd   = "--grant-fd",
	.Attempt    = "--attempt",
	.Owner      = "--owner",
	.Generation = "--generation",
	.Bucket     = "--bucket",
	.Key        = "--key",
	.Prefix     = "--prefix",
	.Limit      = "--limit",
	.Cursor     = "--cursor",
}

VERB_NAMES :: [storage.Verb]string {
	.Put    = "put",
	.Get    = "get",
	.Head   = "head",
	.List   = "list",
	.Delete = "delete",
}

// Flags every verb needs. Key belongs to all verbs but list. Prefix, limit and cursor
// belong to list alone.
COMMON_FLAGS :: Flags{.Dir_Fd, .Grant_Fd, .Attempt, .Owner, .Generation, .Bucket}
LIST_ONLY :: Flags{.Prefix, .Limit, .Cursor}

Args :: struct {
	verb:       storage.Verb,
	dir_fd:     i32,
	grant_fd:   i32,
	attempt:    u64,
	owner:      u64,
	generation: u64,
	bucket:     string,
	name:       string, // the key, or the listing prefix for list
	cursor:     string,
	limit:      int, // zero except for list
}

ROOT_HELP :: `Usage: noko storage <command> [options]
One local object operation per process on a private directory, through Soko.
For a bucket on an S3 service see noko storage s3 --help. The caller must hand over two open descriptors.
Commands
  put      noko storage put --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K < BODY
  get      noko storage get --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
  head     noko storage head --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
  list     noko storage list --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --prefix P [--limit N] [--cursor C]
  delete   noko storage delete --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
Use --help after a command for its notes.
`

COMMON_HELP :: `The directory descriptor is a private directory owned by the caller.
The grant descriptor is a pipe or socket that carries one grant frame and then stays
open and silent. End of stream, any further byte or expiry revokes the grant.
Descriptors are 3 to 255. Numbers are plain decimal. Names use lowercase letters, digits,
dot, underscore and hyphen. Keys and prefixes stay inside the grant prefix.
Exit 0 is success, 1 is any failure and 2 is a usage error. Failures print one stable slug.
`

PUT_HELP :: `Usage: noko storage put --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K < BODY
Store stdin as the object. The body is at most 1 MiB and at most the grant ceiling.
Prints the size and the etag separated by a tab.
`

GET_HELP :: `Usage: noko storage get --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
Write the exact object bytes to stdout. Nothing is written on failure.
`

HEAD_HELP :: `Usage: noko storage head --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
Prints the size and the etag separated by a tab.
`

LIST_HELP :: `Usage: noko storage list --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --prefix P [--limit N] [--cursor C]
The prefix ends in one slash. The limit is 1 to 100 and defaults to 100.
Prints one row per object with key, size and etag separated by tabs.
A truncated page ends with a next row and the cursor. Pass the cursor with the same
prefix and limit. A cursor from another grant, directory or prefix is refused.
`

DELETE_HELP :: `Usage: noko storage delete --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
Removes the object. An absent object is success. Prints ok.
`

USAGE_ERROR :: "noko: error: invalid storage arguments, see noko storage --help\n"

verb_help :: proc(v: storage.Verb) -> string {
	switch v {
	case .Put:
		return PUT_HELP
	case .Get:
		return GET_HELP
	case .Head:
		return HEAD_HELP
	case .List:
		return LIST_HELP
	case .Delete:
		return DELETE_HELP
	}
	return ROOT_HELP
}

// Plain decimal with no sign, no leading zero and no overflow.
parse_u64 :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	for ch in transmute([]u8)s {
		if ch < '0' || ch > '9' {
			return 0, false
		}
		d := u64(ch - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}

@(private)
parse_fd :: proc(s: string) -> (fd: i32, ok: bool) {
	v, good := parse_u64(s)
	if !good || v < FD_MIN || v > FD_MAX {
		return 0, false
	}
	return i32(v), true
}

@(private)
flag_of :: proc(s: string) -> (f: Flag, ok: bool) {
	for name, flag in FLAG_NAMES {
		if s == name {
			return flag, true
		}
	}
	return {}, false
}

// Text must fit its frame field and be printable ASCII. Names are checked again
// by the pure decisions before anything starts.
@(private)
text_ok :: proc(s: string, ceiling: int) -> bool {
	if len(s) == 0 || len(s) > ceiling {
		return false
	}
	for ch in transmute([]u8)s {
		if ch < 0x21 || ch > 0x7e {
			return false
		}
	}
	return true
}

// Every unknown flag, duplicate, missing value or extra word is a usage error. That
// includes endpoint, credential and transport overrides, which have no flag.
parse :: proc(args: []string) -> (a: Args, usage: Usage) {
	if len(args) == 0 {
		return {}, .Bad
	}
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return {}, .Help_Root
	}
	found := false
	for name, verb in VERB_NAMES {
		if args[0] == name {
			a.verb = verb
			found = true
		}
	}
	if !found {
		return {}, .Bad
	}
	rest := args[1:]
	if len(rest) == 1 && (rest[0] == "--help" || rest[0] == "-h") {
		return a, .Help_Verb
	}
	if len(rest) % 2 != 0 || len(rest) > 2 * len(Flag) {
		return {}, .Bad
	}
	seen: Flags
	for i := 0; i < len(rest); i += 2 {
		flag, known := flag_of(rest[i])
		if !known || flag in seen {
			return {}, .Bad
		}
		seen += {flag}
		val := rest[i + 1]
		ok := true
		switch flag {
		case .Dir_Fd:
			a.dir_fd, ok = parse_fd(val)
		case .Grant_Fd:
			a.grant_fd, ok = parse_fd(val)
		case .Attempt:
			a.attempt, ok = parse_u64(val)
		case .Owner:
			a.owner, ok = parse_u64(val)
		case .Generation:
			a.generation, ok = parse_u64(val)
		case .Bucket:
			ok = text_ok(val, storage.NAME_FIELD_MAX)
			a.bucket = val
		case .Key, .Prefix:
			ok = text_ok(val, storage.NAME_FIELD_MAX)
			a.name = val
		case .Limit:
			n: u64
			n, ok = parse_u64(val)
			ok = ok && n >= 1 && n <= storage.MAX_PAGE
			a.limit = int(n)
		case .Cursor:
			ok = text_ok(val, storage.CURSOR_MAX)
			a.cursor = val
		}
		if !ok {
			return {}, .Bad
		}
	}
	if a.dir_fd == a.grant_fd && .Dir_Fd in seen && .Grant_Fd in seen {
		return {}, .Bad
	}
	if COMMON_FLAGS - seen != {} {
		return {}, .Bad
	}
	if a.verb == .List {
		if .Prefix not_in seen || .Key in seen {
			return {}, .Bad
		}
		if .Limit not_in seen {
			a.limit = LIMIT_DEFAULT
		}
	} else if .Key not_in seen || seen & LIST_ONLY != {} {
		return {}, .Bad
	}
	return a, .None
}
