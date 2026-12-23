package connector_host

// `noko connector` argument model. Everything here is a function of argv, so every
// refusal before IO is checkable. Closed verbs, closed fields per verb, no aliases, no
// joined options, no positional tails, no repeats.

Verb :: enum u8 {
	None,
	List,
	Create,
	Install,
	Inspect,
	Activate,
	Resolve,
	Invoke,
	Revoke,
	Upgrade,
	Remove,
}

Flag :: enum u8 {
	Store,
	Store_Id,
	Operation,
	Release,
	Generation,
	Pin,
	New_Pin,
	Authorize_Read,
	Directory,
	File,
	Content_Digest,
	Expires,
	Max_Input,
	Max_Output,
}
Flags :: bit_set[Flag;u32]

@(private, rodata)
FLAG_NAMES := [Flag]string {
	.Store          = "--store",
	.Store_Id       = "--store-id",
	.Operation      = "--operation",
	.Release        = "--release",
	.Generation     = "--generation",
	.Pin            = "--pin",
	.New_Pin        = "--new-pin",
	.Authorize_Read = "--authorize-read",
	.Directory      = "--directory",
	.File           = "--file",
	.Content_Digest = "--content-digest",
	.Expires        = "--expires",
	.Max_Input      = "--max-input-bytes",
	.Max_Output     = "--max-output-bytes",
}

@(private, rodata)
VERB_NAMES := [Verb]string {
	.None     = "",
	.List     = "list",
	.Create   = "create",
	.Install  = "install",
	.Inspect  = "inspect",
	.Activate = "activate",
	.Resolve  = "resolve",
	.Invoke   = "invoke",
	.Revoke   = "revoke",
	.Upgrade  = "upgrade",
	.Remove   = "remove",
}

COMMON :: Flags{.Store, .Store_Id, .Operation}
CHANGE :: COMMON + {.Generation, .Pin}

// Exact fields a verb requires and the optional ones it may add.
required_flags :: proc(v: Verb) -> Flags {
	switch v {
	case .None, .List: return {}
	case .Create: return {.Store}
	case .Inspect: return COMMON
	case .Install: return CHANGE + {.Release}
	case .Activate: return CHANGE + {.Authorize_Read, .Directory, .File, .Content_Digest, .Expires}
	case .Resolve, .Invoke: return CHANGE + {.Directory, .File}
	case .Revoke, .Remove: return CHANGE
	case .Upgrade: return CHANGE + {.Release, .New_Pin}
	}
	return {}
}

optional_flags :: proc(v: Verb) -> Flags {
	#partial switch v {
	case .Activate, .Resolve, .Invoke: return {.Max_Input, .Max_Output}
	}
	return {}
}

Parsed :: struct {
	help:       bool,
	verb:       Verb,
	seen:       Flags,
	store:      string,
	store_id:   Digest,
	operation:  string,
	release:    u32,
	generation: u64,
	pin:        Digest,
	new_pin:    Digest,
	directory:  string,
	file:       string,
	content:    Digest,
	expires:    u64,
	max_input:  u64,
	max_output: u64,
}

// Canonical decimal. Zero is allowed only where the caller says so.
parse_decimal :: proc(s: string, allow_zero: bool) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	if s[0] == '0' {return 0, allow_zero && len(s) == 1}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
digits :: proc(s: string, n: int) -> (v: i64, ok: bool) {
	if len(s) != n {return 0, false}
	for i in 0 ..< n {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + i64(s[i] - '0')
	}
	return v, true
}

// Days since 1970-01-01 of a proleptic Gregorian date.
civil_days :: proc(y_in: i64, m: i64, d: i64) -> i64 {
	y := y_in
	if m <= 2 {y -= 1}
	era := y / 400 if y >= 0 else (y - 399) / 400
	yoe := y - era * 400
	mp := (m + 9) % 12
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

@(private)
days_in_month :: proc(y, m: i64) -> i64 {
	switch m {
	case 1, 3, 5, 7, 8, 10, 12: return 31
	case 4, 6, 9, 11: return 30
	}
	leap := (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
	return 29 if leap else 28
}

// Strict `YYYY-MM-DDTHH:MM:SSZ` in UTC to Unix seconds.
parse_utc :: proc(s: string) -> (u64, bool) {
	if len(s) != 20 || s[4] != '-' || s[7] != '-' || s[10] != 'T' || s[13] != ':' || s[16] != ':' || s[19] != 'Z' {return 0, false}
	y, a := digits(s[0:4], 4)
	mo, b := digits(s[5:7], 2)
	d, c := digits(s[8:10], 2)
	h, e := digits(s[11:13], 2)
	mi, f := digits(s[14:16], 2)
	sec, g := digits(s[17:19], 2)
	if !(a && b && c && e && f && g) {return 0, false}
	if y < 1970 || mo < 1 || mo > 12 || d < 1 || d > days_in_month(y, mo) || h > 23 || mi > 59 || sec > 59 {return 0, false}
	t := civil_days(y, mo, d) * 86400 + h * 3600 + mi * 60 + sec
	if t <= 0 {return 0, false}
	return u64(t), true
}

// Unix seconds to `YYYY-MM-DDTHH:MM:SSZ` into out, which holds 20 bytes.
format_utc :: proc(t: u64, out: []u8) -> string {
	days := i64(t / 86400)
	rem := i64(t % 86400)
	z := days + 719468
	era := z / 146097 if z >= 0 else (z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + 3 if mp < 10 else mp - 9
	if m <= 2 {y += 1}
	put :: proc(out: []u8, at: int, v: i64, n: int) {
		x := v
		for i := n - 1; i >= 0; i -= 1 {
			out[at + i] = u8('0' + x % 10)
			x /= 10
		}
	}
	put(out, 0, y, 4)
	out[4] = '-'
	put(out, 5, m, 2)
	out[7] = '-'
	put(out, 8, d, 2)
	out[10] = 'T'
	put(out, 11, rem / 3600, 2)
	out[13] = ':'
	put(out, 14, (rem % 3600) / 60, 2)
	out[16] = ':'
	put(out, 17, rem % 60, 2)
	out[19] = 'Z'
	return string(out[:20])
}

@(private)
value_ok :: proc(v: string) -> bool {
	return len(v) > 0 && v[0] != '-'
}

@(private)
flag_of :: proc(s: string) -> (Flag, bool) {
	for f in Flag {
		if FLAG_NAMES[f] == s {return f, true}
	}
	return .Store, false
}

// Parse the whole request. Returns false for any syntax or field error.
parse :: proc(argv: []string, p: ^Parsed) -> bool {
	p^ = {}
	if len(argv) == 0 {return false}
	if argv[0] == "-h" || argv[0] == "--help" {
		if len(argv) != 1 {return false}
		p.help = true
		return true
	}
	for v in Verb {
		if v != .None && VERB_NAMES[v] == argv[0] {p.verb = v}
	}
	if p.verb == .None {return false}
	rest := argv[1:]
	if len(rest) == 1 && (rest[0] == "-h" || rest[0] == "--help") {
		p.help = true
		return true
	}
	allowed := required_flags(p.verb) + optional_flags(p.verb)
	for i := 0; i < len(rest); i += 1 {
		f, known := flag_of(rest[i])
		if !known || f not_in allowed || f in p.seen {return false}
		p.seen += {f}
		if f == .Authorize_Read {continue}
		i += 1
		if i >= len(rest) || !value_ok(rest[i]) {return false}
		v := rest[i]
		ok := true
		switch f {
		case .Store:
			p.store = v
		case .Store_Id:
			p.store_id, ok = hex_decode(v)
		case .Operation:
			p.operation = v
		case .Release:
			n: u64
			n, ok = parse_decimal(v, false)
			ok = ok && n <= u64(max(u32))
			p.release = u32(n)
		case .Generation:
			p.generation, ok = parse_decimal(v, true)
		case .Pin:
			p.pin, ok = hex_decode(v)
		case .New_Pin:
			p.new_pin, ok = hex_decode(v)
		case .Directory:
			p.directory = v
		case .File:
			p.file = v
		case .Content_Digest:
			p.content, ok = hex_decode(v)
		case .Expires:
			p.expires, ok = parse_utc(v)
		case .Max_Input:
			p.max_input, ok = parse_decimal(v, false)
		case .Max_Output:
			p.max_output, ok = parse_decimal(v, false)
		case .Authorize_Read:
		}
		if !ok {return false}
	}
	return required_flags(p.verb) - p.seen == {}
}

reason_text :: proc(r: Reason) -> string {
	switch r {
	case .None: return "ok"
	case .Invalid_Request: return "invalid_request"
	case .Denied: return "denied"
	case .Stale: return "stale"
	case .Expired: return "expired"
	case .Busy: return "busy"
	case .Corrupt: return "corrupt"
	case .Limit: return "limit"
	case .Cancelled: return "cancelled"
	case .Allocation: return "allocation"
	case .Handler: return "handler"
	case .IO: return "io"
	case .Unknown_Write: return "unknown_write"
	case .Wrong_Owner: return "wrong_owner"
	case .Wrong_Store: return "wrong_store"
	case .Substituted: return "substituted"
	case .Target_Changed: return "target_changed"
	case .Not_Active: return "not_active"
	case .Bad_State: return "bad_state"
	case .Downgrade: return "downgrade"
	case .Exhausted: return "exhausted"
	case .Clock: return "clock"
	case .Unsafe: return "unsafe"
	case .Unsupported: return "unsupported"
	case .Missing: return "missing"
	case .Exists: return "exists"
	case .Unverified: return "unverified"
	}
	return "io"
}

// Nonzero for every failure. 2 usage or refusal before IO, 3 stale or existing,
// 4 unknown write, 130 cancelled, 1 everything else.
reason_exit :: proc(r: Reason) -> int {
	switch r {
	case .None: return 0
	case .Invalid_Request, .Denied: return 2
	case .Stale, .Exists: return 3
	case .Unknown_Write: return 4
	case .Cancelled: return 130
	case .Expired, .Busy, .Corrupt, .Limit, .Allocation, .Handler, .IO, .Wrong_Owner, .Wrong_Store, .Substituted,
	     .Target_Changed, .Not_Active, .Bad_State, .Downgrade, .Exhausted, .Clock, .Unsafe, .Unsupported, .Missing, .Unverified:
		return 1
	}
	return 1
}

state_text :: proc(s: Slot_State) -> string {
	switch s {
	case .Absent: return "absent"
	case .Inactive: return "inactive"
	case .Active: return "active"
	case .Revoked: return "revoked"
	}
	return "absent"
}
