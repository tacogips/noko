// Pure redirect, retry, Retry-After, authority and Location rules. No IO.
// hop_next and retry_next are modelled in proofs/Hop.lean, and the two print
// the same decision table (tests/connector_base/vectors).
package connector_transport

Code :: enum u8 {
	None,
	Unsupported,
	Invalid_Request,
	Host_Refused,
	Address_Refused,
	Resolution,
	Connect,
	Tls_Validation,
	Tls_Protocol,
	Timeout,
	Cancelled,
	Io,
	Protocol,
	Too_Large,
	Redirect_Refused,
	Redirect_Limit,
	Encoding,
	Rate_Limited,
	Stopped,
	File,
	Memory,
}

// Fixed text. Never carries request or response data.
code_text :: proc(c: Code) -> string {
	switch c {
	case .None:             return "ok"
	case .Unsupported:      return "unsupported"
	case .Invalid_Request:  return "invalid request"
	case .Host_Refused:     return "host refused"
	case .Address_Refused:  return "address refused"
	case .Resolution:       return "name resolution failed"
	case .Connect:          return "connection failed"
	case .Tls_Validation:   return "certificate validation failed"
	case .Tls_Protocol:     return "TLS protocol failure"
	case .Timeout:          return "timeout"
	case .Cancelled:        return "cancelled"
	case .Io:               return "connection lost"
	case .Protocol:         return "protocol violation"
	case .Too_Large:        return "too large"
	case .Redirect_Refused: return "redirect refused"
	case .Redirect_Limit:   return "too many redirects"
	case .Encoding:         return "content encoding refused"
	case .Rate_Limited:     return "rate limited"
	case .Stopped:          return "stopped by the caller"
	case .File:             return "file failure"
	case .Memory:           return "out of memory"
	}
	return "failure"
}

Hop_Facts :: struct {
	status:                                                            int,
	has_body, target_https, target_allowed, same_authority, live:     bool,
	hop, max_hops:                                                     int,
}

Hop :: struct {
	refuse:                  Code,
	to_get, keep_credential: bool,
}

// One redirect decision. live says the credential has not been dropped yet;
// same_authority compares the target with the credential's stated authority.
hop_next :: proc "contextless" (f: Hop_Facts) -> Hop {
	if !f.target_https {return {refuse = .Redirect_Refused}}
	if !f.target_allowed {return {refuse = .Host_Refused}}
	if f.hop >= f.max_hops {return {refuse = .Redirect_Limit}}
	if (f.status == 307 || f.status == 308) && f.has_body {return {refuse = .Redirect_Refused}}
	keep := f.live && f.same_authority
	when MUTANT == "credential_follows" {
		keep = f.live
	}
	return {to_get = f.status == 301 || f.status == 302 || f.status == 303, keep_credential = keep}
}

Retry_Facts :: struct {
	repeatable, delivered:                     bool,
	code:                                      Code,
	status, attempt, attempts:                 int,
	retry_after, max_wait_ms, remaining_ms:    i64, // retry_after in seconds, -1 if absent
}

Retry :: struct {
	again:   bool,
	wait_ms: i64,
	limited: bool,
}

retry_next :: proc "contextless" (f: Retry_Facts) -> Retry {
	repeatable := f.repeatable
	when MUTANT == "retry_unsafe" {
		repeatable = true
	}
	if !repeatable || f.delivered || f.attempt >= f.attempts {return {}}
	retried := false
	if f.code == .None {
		retried = f.status == 429 || f.status == 502 || f.status == 503 || f.status == 504
	} else {
		#partial switch f.code {
		case .Resolution, .Connect, .Io:
			retried = true
		case .Timeout:
			retried = f.remaining_ms > 0
		}
	}
	if !retried {return {}}
	wait: i64
	if f.retry_after >= 0 {
		wait = f.retry_after > max(i64) / 1000 ? max(i64) : f.retry_after * 1000
	} else {
		wait = 500
		for _ in 1 ..< f.attempt {
			if wait >= 10_000 {break}
			wait *= 2
		}
		wait = min(wait, 10_000)
	}
	if wait > f.max_wait_ms || wait > f.remaining_ms {
		limited := f.code == .None && (f.status == 429 || f.status == 503) && f.retry_after >= 0
		return {limited = limited}
	}
	return {again = true, wait_ms = wait}
}

@(private)
MONTHS := [?]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
@(private)
WEEKDAYS := [?]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}

@(private)
digits :: proc "contextless" (s: string) -> (int, bool) {
	v := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + int(s[i] - '0')
	}
	return v, len(s) > 0
}

// Seconds to wait: decimal seconds or an IMF-fixdate compared with wall_now
// (Unix seconds). A past date is 0, any other form is absent (-1), and a number
// too large for i64 is max(i64).
parse_retry_after :: proc "contextless" (value: string, wall_now: i64) -> i64 {
	if len(value) == 0 {return -1}
	if value[0] >= '0' && value[0] <= '9' {
		n: i64
		for i in 0 ..< len(value) {
			c := value[i]
			if c < '0' || c > '9' {return -1}
			d := i64(c - '0')
			if n > (max(i64) - d) / 10 {
				n = max(i64)
				continue
			}
			n = n * 10 + d
		}
		return n
	}
	at, ok := parse_fixdate(value)
	if !ok {return -1}
	if at <= wall_now {return 0}
	return wall_now < 0 && at > max(i64) + wall_now ? max(i64) : at - wall_now
}

// "Sun, 06 Nov 1994 08:49:37 GMT" as Unix seconds.
@(private)
parse_fixdate :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) != 29 || s[3:5] != ", " || s[7] != ' ' || s[11] != ' ' || s[16] != ' ' ||
	   s[19] != ':' || s[22] != ':' || s[25:] != " GMT" {
		return 0, false
	}
	named := false
	for w in WEEKDAYS {
		if s[:3] == w {named = true}
	}
	month := 0
	for m, i in MONTHS {
		if s[8:11] == m {month = i + 1}
	}
	day, dok := digits(s[5:7])
	year, yok := digits(s[12:16])
	hour, hok := digits(s[17:19])
	minute, mok := digits(s[20:22])
	second, sok := digits(s[23:25])
	if !named || month == 0 || !dok || !yok || !hok || !mok || !sok || year < 1970 || day < 1 ||
	   day > month_days(year, month) || hour > 23 || minute > 59 || second > 60 {
		return 0, false
	}
	// Days since 1970-01-01 (Howard Hinnant's days_from_civil).
	y := year - (month <= 2 ? 1 : 0)
	era := y / 400
	yoe := y - era * 400
	doy := (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	days := era * 146097 + doe - 719468
	return i64(days) * 86400 + i64(hour) * 3600 + i64(minute) * 60 + i64(second), true
}

@(private)
month_days :: proc "contextless" (year, month: int) -> int {
	switch month {
	case 2:
		return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
	case 4, 6, 9, 11:
		return 30
	}
	return 31
}

MAX_LOCATION :: 8 * 1024
MAX_HOST :: 253

// Scheme, lower-cased host and port of one URL.
Authority :: struct {
	https: bool,
	port:  u16,
	n:     int,
	name:  [MAX_HOST]u8,
}

authority_host :: proc "contextless" (a: ^Authority) -> string {
	return string(a.name[:a.n])
}

same_authority :: proc "contextless" (a, b: ^Authority) -> bool {
	return a.https == b.https && a.port == b.port && authority_host(a) == authority_host(b)
}

authority_of :: proc "contextless" (https: bool, host: string, port: u16) -> (a: Authority, ok: bool) {
	if len(host) == 0 || len(host) > MAX_HOST {return {}, false}
	a.https, a.port, a.n = https, port, len(host)
	for i in 0 ..< len(host) {
		c := host[i]
		if c >= 'A' && c <= 'Z' {c += 32}
		a.name[i] = c
	}
	return a, true
}

// A caller's "host" or "host:port" spelling names authority a: case is ignored
// and an explicit default port is the same authority.
authority_named :: proc "contextless" (text: string, a: ^Authority) -> bool {
	host, port := text, a.https ? u16(443) : u16(80)
	for i := len(text) - 1; i >= 0; i -= 1 {
		if text[i] == ':' {
			v, ok := digits(text[i + 1:])
			if !ok || v < 1 || v > 65535 || len(text) - i - 1 > 5 {return false}
			host, port = text[:i], u16(v)
			break
		}
		if text[i] == ']' {break}
	}
	b, ok := authority_of(a.https, host, port)
	return ok && same_authority(&b, a)
}

// The next URL for one Location value, or false when its form is refused:
// "https://…", "http://…", "//host/…", "/path" or "?query". The fragment is
// removed and an empty path becomes "/". base is the current absolute URL.
resolve_location :: proc(base, location: string, allocator := context.allocator) -> (string, bool) {
	if len(location) == 0 || len(location) > MAX_LOCATION {return "", false}
	loc := location
	for i in 0 ..< len(loc) {
		c := loc[i]
		if c <= 0x20 || c >= 0x7f || c == '\\' {return "", false}
		if c == '#' {
			loc = loc[:i]
			break
		}
	}
	scheme_end := 0
	switch {
	case len(base) > 8 && base[:8] == "https://":
		scheme_end = 8
	case len(base) > 7 && base[:7] == "http://":
		scheme_end = 7
	case:
		return "", false
	}
	path_at := len(base)
	for i in scheme_end ..< len(base) {
		if base[i] == '/' || base[i] == '?' {
			path_at = i
			break
		}
	}
	prefix, authority, tail: string
	switch {
	case len(loc) >= 8 && loc[:8] == "https://":
		prefix, tail = "https://", loc[8:]
	case len(loc) >= 7 && loc[:7] == "http://":
		prefix, tail = "http://", loc[7:]
	case len(loc) >= 2 && loc[:2] == "//":
		prefix, tail = base[:scheme_end], loc[2:]
	case len(loc) >= 1 && loc[0] == '/':
		return join(allocator, base[:path_at], loc)
	case len(loc) >= 1 && loc[0] == '?':
		path_end := len(base)
		for i in path_at ..< len(base) {
			if base[i] == '?' {
				path_end = i
				break
			}
		}
		if path_end == path_at {return join(allocator, base[:path_at], "/", loc)}
		return join(allocator, base[:path_end], loc)
	case:
		return "", false
	}
	cut := len(tail)
	for i in 0 ..< len(tail) {
		if tail[i] == '/' || tail[i] == '?' {
			cut = i
			break
		}
	}
	authority = tail[:cut]
	if len(authority) == 0 {return "", false}
	for i in 0 ..< len(authority) {
		if authority[i] == '@' {return "", false}
	}
	rest := tail[cut:]
	if len(rest) == 0 || rest[0] == '?' {return join(allocator, prefix, authority, "/", rest)}
	return join(allocator, prefix, authority, rest)
}

@(private)
join :: proc(allocator := context.allocator, parts: ..string) -> (string, bool) {
	n := 0
	for p in parts {n += len(p)}
	out, err := make([]u8, n, allocator)
	if err != nil {return "", false}
	at := 0
	for p in parts {at += copy(out[at:], p)}
	return string(out), true
}
