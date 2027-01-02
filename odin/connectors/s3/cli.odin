// The arguments of `noko storage s3` and the text it prints. Success is one JSON
// line on standard output (`get` writes the object itself), a failure one JSON
// line on standard error.
package connector_s3

import "core:strconv"
import "core:strings"
import auth "../auth"
import sigv4 "../../../vendor/soko/odin/sigv4"

USAGE :: `usage:
  noko storage s3 login    --account NAME --endpoint URL --region REGION --bucket BUCKET
                           [--prefix PREFIX/] [--allow read,write,delete] [--max-bytes N] [--replace] < KEY.json
  noko storage s3 accounts
  noko storage s3 logout   --account NAME
  noko storage s3 check    --account NAME
  noko storage s3 put      --account NAME --key KEY [--if-match ETAG] [--if-none-match ETAG] < BODY
  noko storage s3 get      --account NAME --key KEY [--range FIRST-LAST] [--if-match ETAG] [--if-none-match ETAG]
  noko storage s3 head     --account NAME --key KEY
  noko storage s3 list     --account NAME [--prefix PREFIX] [--delimiter TEXT] [--limit N] [--cursor CURSOR]
  noko storage s3 delete   --account NAME --key KEY

KEY.json is a file that only you can read (chmod 600 KEY.json):
  {"version":1,"active":{"accessKeyId":"...","secretAccessKey":"..."}}

URL is https://host with an optional base path. An account may read unless
--allow says otherwise, and only keys under its --prefix.
Objects are at most 67108864 bytes, or --max-bytes of the account. A listing
has at most 1000 rows (100 by default); pass nextCursor back with --cursor.

exit: 0 ok; 1 NOT_FOUND, NO_BUCKET, PRECONDITION, NOT_MODIFIED, RANGE, LIMIT,
REJECTED, BAD_RESPONSE, INPUT, STORE, OUTPUT; 2 USAGE; 3 CONFIG; 4 ACCESS;
5 TEMPORARY; 6 UNKNOWN_RESULT (a write or an account change may have happened);
130 CANCELLED.
`

@(private)
Option :: enum u8 {
	Account,
	Endpoint,
	Region,
	Bucket,
	Prefix,
	Allow,
	Max_Bytes,
	Replace,
	Key,
	If_Match,
	If_None_Match,
	Range_Bytes,
	Delimiter,
	Limit,
	Cursor,
}

@(private)
OPTION_NAMES := [Option]string {
	.Account       = "--account",
	.Endpoint      = "--endpoint",
	.Region        = "--region",
	.Bucket        = "--bucket",
	.Prefix        = "--prefix",
	.Allow         = "--allow",
	.Max_Bytes     = "--max-bytes",
	.Replace       = "--replace",
	.Key           = "--key",
	.If_Match      = "--if-match",
	.If_None_Match = "--if-none-match",
	.Range_Bytes   = "--range",
	.Delimiter     = "--delimiter",
	.Limit         = "--limit",
	.Cursor        = "--cursor",
}

@(private)
allowed_options :: proc "contextless" (v: Verb) -> bit_set[Option] {
	switch v {
	case .Login:
		return {.Account, .Endpoint, .Region, .Bucket, .Prefix, .Allow, .Max_Bytes, .Replace}
	case .Logout, .Check:
		return {.Account}
	case .Put:
		return {.Account, .Key, .If_Match, .If_None_Match}
	case .Get:
		return {.Account, .Key, .Range_Bytes, .If_Match, .If_None_Match}
	case .Head, .Delete:
		return {.Account, .Key}
	case .List:
		return {.Account, .Prefix, .Delimiter, .Limit, .Cursor}
	case .Help, .Accounts:
	}
	return {}
}

@(private)
required_options :: proc "contextless" (v: Verb) -> bit_set[Option] {
	switch v {
	case .Login:
		return {.Account, .Endpoint, .Region, .Bucket}
	case .Logout, .Check, .List:
		return {.Account}
	case .Put, .Get, .Head, .Delete:
		return {.Account, .Key}
	case .Help, .Accounts:
	}
	return {}
}

@(private)
rights_parse :: proc(text: string) -> (rights: Rights, ok: bool) {
	rest := text
	for {
		comma := strings.index_byte(rest, ',')
		item := comma < 0 ? rest : rest[:comma]
		right: Right
		switch item {
		case "read":
			right = .Read
		case "write":
			right = .Write
		case "delete":
			right = .Delete
		case:
			return {}, false
		}
		if right in rights {return {}, false}
		rights += {right}
		if comma < 0 {return rights, true}
		rest = rest[comma + 1:]
	}
}

@(private)
range_parse :: proc "contextless" (text: string) -> (Range, bool) {
	dash := -1
	for i in 0 ..< len(text) {
		if text[i] == '-' {
			dash = i
			break
		}
	}
	if dash < 0 {return {}, false}
	first, first_ok := number(text[:dash], max(u64))
	last, last_ok := number(text[dash + 1:], max(u64))
	if !first_ok || !last_ok || first > last {return {}, false}
	return {first, last}, true
}

@(private)
help_word :: proc "contextless" (s: string) -> bool {
	return s == "--help" || s == "-h"
}

// args are the words after "noko storage s3". The strings of the result borrow
// them.
parse :: proc(args: []string) -> (r: Request, ok: bool) {
	r = {verb = .Help, limit = DEFAULT_LIST}
	if len(args) == 0 || (len(args) == 1 && help_word(args[0])) {return r, true}
	switch args[0] {
	case "login":
		r.verb = .Login
	case "accounts":
		r.verb = .Accounts
	case "logout":
		r.verb = .Logout
	case "check":
		r.verb = .Check
	case "put":
		r.verb = .Put
	case "get":
		r.verb = .Get
	case "head":
		r.verb = .Head
	case "list":
		r.verb = .List
	case "delete":
		r.verb = .Delete
	case:
		return r, false
	}
	if len(args) == 2 && help_word(args[1]) {
		r.verb = .Help
		return r, true
	}
	r.account.rights = {.Read}
	r.account.max_bytes = MAX_OBJECT
	seen: bit_set[Option]
	for i := 1; i < len(args); i += 1 {
		name, value := args[i], ""
		inline := false
		if equals := strings.index_byte(name, '='); equals >= 0 {
			name, value, inline = name[:equals], name[equals + 1:], true
		}
		option: Option
		found := false
		for text, o in OPTION_NAMES {
			if text == name {option, found = o, true}
		}
		if !found || option not_in allowed_options(r.verb) || option in seen {return r, false}
		seen += {option}
		if option == .Replace {
			if inline {return r, false}
			r.replace = true
			continue
		}
		if !inline {
			i += 1
			if i >= len(args) || strings.has_prefix(args[i], "--") {return r, false}
			value = args[i]
		}
		if value == "" && option != .Prefix {return r, false}
		switch option {
		case .Account:
			if !auth.valid_name(value) {return r, false}
			r.name = value
		case .Endpoint:
			clean, _, fine := endpoint_parse(value)
			if !fine {return r, false}
			r.account.endpoint = clean
		case .Region:
			if !region_ok(value) {return r, false}
			r.account.region = value
		case .Bucket:
			if !sigv4.valid_bucket(value) {return r, false}
			r.account.bucket = value
		case .Prefix:
			if r.verb == .Login {
				if !account_prefix_ok(value) {return r, false}
				r.account.prefix = value
			} else {
				if !list_prefix_ok(value) {return r, false}
				r.prefix = value
			}
		case .Allow:
			rights, fine := rights_parse(value)
			if !fine {return r, false}
			r.account.rights = rights
		case .Max_Bytes:
			n, fine := number(value, MAX_OBJECT)
			if !fine || n < 1 {return r, false}
			r.account.max_bytes = int(n)
		case .Key:
			if !key_ok(value) {return r, false}
			r.key = value
		case .If_Match:
			if !etag_ok(value) {return r, false}
			r.if_match = value
		case .If_None_Match:
			if !etag_ok(value) {return r, false}
			r.if_none_match = value
		case .Range_Bytes:
			wanted, fine := range_parse(value)
			if !fine {return r, false}
			r.range = wanted
		case .Delimiter:
			if !delimiter_ok(value) {return r, false}
			r.delimiter = value
		case .Limit:
			n, fine := number(value, MAX_LIST)
			if !fine || n < 1 {return r, false}
			r.limit = int(n)
		case .Cursor:
			r.cursor = value
		case .Replace:
		}
	}
	if required_options(r.verb) - seen != {} {return r, false}
	return r, true
}

// The output line. A failed append is remembered and checked once.
@(private)
Text :: struct {
	buf: [dynamic]u8,
	bad: bool,
}

@(private)
text_put :: proc(t: ^Text, parts: ..string) {
	for p in parts {
		if t.bad {return}
		n, err := append(&t.buf, p)
		if err != nil || n != len(p) {t.bad = true}
	}
}

@(private)
text_json :: proc(t: ^Text, value: string) {
	digits := "0123456789abcdef"
	text_put(t, `"`)
	start := 0
	for i in 0 ..< len(value) {
		c := value[i]
		if c != '"' && c != '\\' && c >= 0x20 && c != 0x7f {continue}
		text_put(t, value[start:i])
		start = i + 1
		switch c {
		case '"':
			text_put(t, `\"`)
		case '\\':
			text_put(t, `\\`)
		case '\n':
			text_put(t, `\n`)
		case:
			escape := [6]u8{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
			text_put(t, string(escape[:]))
		}
	}
	text_put(t, value[start:], `"`)
}

@(private)
text_u64 :: proc(t: ^Text, v: u64) {
	digits: [24]u8
	text_put(t, strconv.write_uint(digits[:], v, 10))
}

// The same error line for run and for the command. It needs no memory.
write_error :: proc(env: ^Env, st: Status) -> int {
	code, name := exit_of(st)
	line: [512]u8
	l := Line{buf = line[:]}
	line_put(&l, `{"error":{"code":"`, name, `","message":"`, message(st), "\"}}\n")
	// Nothing is left to say when the error stream itself fails.
	_ = env.write(env.ctx, .Err, line[:l.n])
	return code
}
