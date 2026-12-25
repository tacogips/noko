// The command line, the times in it and the JSON object `input` a script reads.
package connector_apple

import "core:mem"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

@(private)
Flag :: enum u8 {
	Domain,
	Source,
	Start,
	End,
	First,
	After,
	Account,
	Folder,
	Id,
	Query,
	Mailbox,
}

@(private, rodata)
FLAG_NAMES := [Flag]string {
	.Domain = "--domain", .Source = "--source", .Start = "--start", .End = "--end", .First = "--first",
	.After = "--after", .Account = "--account", .Folder = "--folder", .Id = "--id", .Query = "--query",
	.Mailbox = "--mailbox",
}

@(private)
Command_Row :: struct {
	area, verb, id:    string,
	allowed, required: bit_set[Flag],
	timeout:           time.Duration,
	output:            int,
}

// id is the registry identifier, in the order of Operation.
@(private, rodata)
COMMANDS := [Operation]Command_Row {
	.Permissions_Status = {"permissions", "status", "permissions_status", {}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Permissions_Request = {"permissions", "request", "permissions_request", {.Domain}, {.Domain}, REQUEST_TIMEOUT, MAX_OUTPUT},
	.Calendar_Sources = {"calendar", "sources", "calendar_sources", {}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Calendar_List = {"calendar", "list", "calendar_list", {}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Calendar_Events = {"calendar", "events", "calendar_events", {.Source, .Start, .End, .First, .After}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Reminders_List = {"reminders", "list", "reminders_list", {.Source, .Start, .End, .First, .After}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Notes_Accounts = {"notes", "accounts", "notes_accounts", {}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Notes_Folders = {"notes", "folders", "notes_folders", {.Account}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Notes_List = {"notes", "list", "notes_list", {.Folder, .First, .After}, {.Folder}, LIST_TIMEOUT, MAX_OUTPUT},
	.Notes_Get = {"notes", "get", "notes_get", {.Id}, {.Id}, LIST_TIMEOUT, MAX_CONTENT_OUTPUT},
	.Notes_Search = {"notes", "search", "notes_search", {.Query, .First, .After}, {.Query}, SEARCH_TIMEOUT, MAX_OUTPUT},
	.Mail_Accounts = {"mail", "accounts", "mail_accounts", {}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Mail_Mailboxes = {"mail", "mailboxes", "mail_mailboxes", {.Account}, {}, LIST_TIMEOUT, MAX_OUTPUT},
	.Mail_Messages = {"mail", "messages", "mail_messages", {.Mailbox, .First, .After}, {.Mailbox}, LIST_TIMEOUT, MAX_OUTPUT},
	.Mail_Get = {"mail", "get", "mail_get", {.Id}, {.Id}, SEARCH_TIMEOUT, MAX_CONTENT_OUTPUT},
}

// Strings borrow from the arguments, except account and mail_path of a mailbox
// identifier, which parse_arguments allocates.
@(private)
Request :: struct {
	op:                                   Operation,
	help:                                 bool,
	domain:                               string,
	source, start, end:                   Maybe(string), // as typed
	account, folder, id, query, mailbox:  Maybe(string),
	mail_path:                            []string,
	window:                               [2]Maybe(i64), // milliseconds
	first:                                int, // 1 to MAX_ITEMS
	offset:                               int,
}

@(private)
MEMORY_PROBLEM :: "Not enough memory."

@(private)
decimal :: proc(s: string, max_digits: int) -> (value: i64, ok: bool) {
	if len(s) == 0 || len(s) > max_digits || max_digits > 18 {return 0, false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
		value = value * 10 + i64(c - '0')
	}
	return value, true
}

// YYYY-MM-DDThh:mm:ss, an optional fraction of 1 to 9 digits, then Z or an
// offset; years 1900 to 2199. The result is in milliseconds.
@(private)
parse_time :: proc(s: string) -> (ms: i64, ok: bool) {
	if len(s) < 20 || len(s) > 35 {return}
	for c, i in transmute([]u8)s[:19] {
		switch i {
		case 4, 7:
			if c != '-' {return}
		case 10:
			if c != 'T' && c != 't' {return}
		case 13, 16:
			if c != ':' {return}
		case:
			if c < '0' || c > '9' {return}
		}
	}
	year := decimal(s[:4], 4) or_return
	if year < 1900 || year > 2199 {return}
	at, millis, scale := 19, i64(0), i64(100)
	if s[at] == '.' {
		at += 1
		digits := 0
		for at < len(s) && s[at] >= '0' && s[at] <= '9' {
			millis += i64(s[at] - '0') * scale
			scale /= 10
			at += 1
			digits += 1
		}
		if digits < 1 || digits > 9 {return}
	}
	zone := s[at:]
	buf: [25]u8
	copy(buf[:19], s[:19])
	buf[10] = 'T'
	n := 19
	if zone == "Z" || zone == "z" {
		buf[n] = 'Z'
		n += 1
	} else {
		if len(zone) != 6 || (zone[0] != '+' && zone[0] != '-') || zone[3] != ':' {return}
		hours := decimal(zone[1:3], 2) or_return
		minutes := decimal(zone[4:], 2) or_return
		if hours > 23 || minutes > 59 {return}
		copy(buf[19:], zone)
		n += 6
	}
	when_, offset, consumed := time.rfc3339_to_time_and_offset(string(buf[:n]))
	if consumed != n {return}
	return (time.to_unix_seconds(when_) - i64(offset) * 60) * 1000 + millis, true
}

// problem "" is success; allocator holds the parts of a mailbox identifier.
@(private)
parse_arguments :: proc(args: []string, now: i64, allocator: mem.Allocator) -> (r: Request, problem: string) {
	if len(args) == 1 && args[0] == "--help" {
		r.help = true
		return
	}
	if len(args) < 2 {return r, "Give an area and a command. See: noko apple --help"}
	found := false
	for row, op in COMMANDS {
		if row.area == args[0] && row.verb == args[1] {r.op, found = op, true}
	}
	if !found {return r, "Unknown command. See: noko apple --help"}
	row := COMMANDS[r.op]
	r.first = MAX_ITEMS
	seen: bit_set[Flag]
	after: string
	for i := 2; i < len(args); i += 2 {
		flag: Flag
		known := false
		for name, f in FLAG_NAMES {
			if args[i] == name {flag, known = f, true}
		}
		if !known {return r, "Unknown argument. See: noko apple --help"}
		if flag not_in row.allowed {return r, "This command does not take that flag."}
		if flag in seen {return r, "A flag appears once."}
		seen += {flag}
		if i + 1 >= len(args) {return r, "A flag needs a value."}
		value := args[i + 1]
		if len(value) == 0 || len(value) > MAX_TEXT || !utf8.valid_string(value) {
			return r, "A value is 1 to 4096 bytes of UTF-8."
		}
		switch flag {
		case .Domain:
			if value != "calendar" && value != "reminders" && value != "notes" && value != "mail" {
				return r, "Choose the domain calendar, reminders, notes or mail."
			}
			r.domain = value
		case .Source: r.source = value
		case .Start: r.start = value
		case .End: r.end = value
		case .First:
			n, ok := decimal(value, 9)
			if !ok || n == 0 {return r, "--first is a number from 1."}
			r.first = int(min(n, MAX_ITEMS))
		case .After: after = value
		case .Account: r.account = value
		case .Folder: r.folder = value
		case .Id: r.id = value
		case .Query: r.query = value
		case .Mailbox: r.mailbox = value
		}
	}
	if seen & row.required != row.required {return r, "A required flag is missing. See: noko apple --help"}
	if r.op == .Mail_Get {
		if _, ok := decimal(r.id.?, 15); !ok {return r, "A mail identifier is 1 to 15 digits."}
	}
	if r.op == .Calendar_Events || r.op == .Reminders_List {
		if text, ok := r.start.?; ok {
			ms, valid := parse_time(text)
			if !valid {return r, "--start is not an RFC 3339 time with an offset."}
			r.window[0] = ms
		}
		if text, ok := r.end.?; ok {
			ms, valid := parse_time(text)
			if !valid {return r, "--end is not an RFC 3339 time with an offset."}
			r.window[1] = ms
		}
		if r.op == .Calendar_Events {
			year := i64(365) * 86_400
			if _, ok := r.window[0].?; !ok {r.window[0] = (now - year) * 1000}
			if _, ok := r.window[1].?; !ok {r.window[1] = (now + year) * 1000}
		}
		low, has_low := r.window[0].?
		high, has_high := r.window[1].?
		if has_low && has_high && low > high {return r, "--start is after --end."}
		if r.op == .Calendar_Events && high - low > MAX_RANGE_MS {return r, "Choose at most 1460 days."}
	}
	if .After in seen && !cursor_apply(&r, after) {return r, "The cursor does not belong to this list."}
	if r.op == .Mail_Messages {
		account, path, st := mailbox_parse(r.mailbox.?, allocator)
		if st == .Memory {return r, MEMORY_PROBLEM}
		if st != .Ok {return r, "That is not a mailbox identifier. See: noko apple mail mailboxes"}
		r.account, r.mail_path = account, path
	}
	return
}

@(private = "file")
HEX := "0123456789abcdef"

@(private = "file")
put :: proc(b: ^strings.Builder, s: string) -> bool {
	return strings.write_string(b, s) == len(s)
}

@(private = "file")
put_escape :: proc(b: ^strings.Builder, unit: u32) -> bool {
	seq := [6]u8{'\\', 'u', HEX[(unit >> 12) & 15], HEX[(unit >> 8) & 15], HEX[(unit >> 4) & 15], HEX[unit & 15]}
	return put(b, string(seq[:]))
}

// A JSON string in ASCII: quotes, backslashes, controls and every non-ASCII
// character escaped, so that user text cannot end the literal (A3). s is valid
// UTF-8.
@(private)
write_ascii_json :: proc(b: ^strings.Builder, s: string) -> bool {
	ok := put(b, "\"")
	run := 0
	for i := 0; i < len(s); {
		r, size := rune(s[i]), 1
		if r >= utf8.RUNE_SELF {r, size = utf8.decode_rune_in_string(s[i:])}
		quote := r == '"' || r == '\\'
		when MUTANT == "raw_input" {quote = r == '\\'}
		if !quote && r >= 0x20 && r < 0x7f {
			i += size
			continue
		}
		ok = put(b, s[run:i]) && ok
		switch {
		case quote:
			pair := [2]u8{'\\', u8(r)}
			ok = put(b, string(pair[:])) && ok
		case r > 0xffff:
			v := u32(r) - 0x10000
			ok = put_escape(b, 0xd800 + (v >> 10)) && ok
			ok = put_escape(b, 0xdc00 + (v & 0x3ff)) && ok
		case:
			ok = put_escape(b, u32(r)) && ok
		}
		i += size
		run = i
	}
	ok = put(b, s[run:]) && ok
	return put(b, "\"") && ok
}

// Writes `const input = {...};` with the keys the operation's script reads.
@(private)
write_input :: proc(b: ^strings.Builder, r: ^Request) -> bool {
	Object :: struct {
		b:     ^strings.Builder,
		empty: bool,
		ok:    bool,
	}
	key :: proc(o: ^Object, name: string) {
		if !o.empty {o.ok = put(o.b, ",") && o.ok}
		o.empty = false
		o.ok = put(o.b, "\"") && put(o.b, name) && put(o.b, "\":") && o.ok
	}
	text :: proc(o: ^Object, name: string, value: Maybe(string)) {
		key(o, name)
		if s, ok := value.?; ok {
			o.ok = write_ascii_json(o.b, s) && o.ok
		} else {
			o.ok = put(o.b, "null") && o.ok
		}
	}
	// digits: s is 1 to 15 digits, written as a number.
	digits :: proc(o: ^Object, name, s: string) {
		key(o, name)
		trimmed := s
		for len(trimmed) > 1 && trimmed[0] == '0' {trimmed = trimmed[1:]}
		o.ok = put(o.b, trimmed) && o.ok
	}
	number :: proc(o: ^Object, name: string, value: Maybe(i64)) {
		key(o, name)
		v, ok := value.?
		if !ok {
			o.ok = put(o.b, "null") && o.ok
			return
		}
		buf: [24]u8
		n := len(buf)
		negative := v < 0
		u := u64(-v) if negative else u64(v)
		for {
			n -= 1
			buf[n] = u8('0' + u % 10)
			u /= 10
			if u == 0 {break}
		}
		if negative {
			n -= 1
			buf[n] = '-'
		}
		o.ok = put(o.b, string(buf[n:])) && o.ok
	}
	list :: proc(o: ^Object, name: string, values: []string) {
		key(o, name)
		o.ok = put(o.b, "[") && o.ok
		for v, i in values {
			if i > 0 {o.ok = put(o.b, ",") && o.ok}
			o.ok = write_ascii_json(o.b, v) && o.ok
		}
		o.ok = put(o.b, "]") && o.ok
	}

	o := Object{b, true, put(b, "const input = {")}
	switch r.op {
	case .Permissions_Status, .Calendar_Sources, .Calendar_List, .Notes_Accounts, .Mail_Accounts:
	case .Permissions_Request:
		switch r.domain {
		case "calendar": number(&o, "type", 0)
		case "reminders": number(&o, "type", 1)
		case "notes": text(&o, "app", "Notes")
		case "mail": text(&o, "app", "Mail")
		}
	case .Calendar_Events, .Reminders_List:
		text(&o, "source", r.source)
		number(&o, "start", r.window[0])
		number(&o, "end", r.window[1])
	case .Notes_Folders, .Mail_Mailboxes:
		text(&o, "account", r.account)
	case .Notes_List:
		text(&o, "folder", r.folder)
	case .Notes_Get:
		text(&o, "id", r.id)
		number(&o, "limit", MAX_CONTENT)
	case .Notes_Search:
		text(&o, "query", r.query)
	case .Mail_Messages:
		text(&o, "account", r.account)
		list(&o, "path", r.mail_path)
	case .Mail_Get:
		digits(&o, "id", r.id.?)
		number(&o, "limit", MAX_CONTENT)
	}
	#partial switch r.op {
	case .Calendar_Events, .Reminders_List, .Notes_List, .Notes_Search, .Mail_Messages:
		number(&o, "offset", i64(r.offset))
		number(&o, "first", i64(r.first))
	}
	return put(b, "};\n") && o.ok
}
