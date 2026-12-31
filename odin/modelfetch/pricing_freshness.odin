package modelfetch

import "core:strings"
import "core:time"
import http "../../vendor/odin-http-client/odin/http"

@(private)
decimal_header :: proc "contextless" (s: string) -> (v: i64, ok: bool) {
	if len(s) == 0 || len(s) > 19 {return 0, false}
	for b in transmute([]u8)s {
		if b < '0' || b > '9' {return 0, false}
		digit := i64(b - '0')
		if v > (max(i64) - digit) / 10 {return 0, false}
		v = v * 10 + digit
	}
	return v, true
}

// HTTP IMF-fixdate. Reject ambiguous dates, normalized overflow and a
// weekday inconsistent with the actual UTC date.
@(private)
http_date :: proc(s: string) -> (unix: i64, ok: bool) {
	if len(s) != 29 || s[3:5] != ", " || s[7] != ' ' || s[11] != ' ' ||
		s[16] != ' ' || s[19] != ':' || s[22] != ':' || s[25:] != " GMT" {return 0, false}
	day := decimal_header(s[5:7]) or_return
	year := decimal_header(s[12:16]) or_return
	hour := decimal_header(s[17:19]) or_return
	minute := decimal_header(s[20:22]) or_return
	second := decimal_header(s[23:25]) or_return
	month := 0
	for name, i in ([?]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}) {
		if s[8:11] == name {month = i + 1; break}
	}
	if year < 1970 || month == 0 || hour > 23 || minute > 59 || second > 59 || day < 1 {
		return 0, false
	}
	stamp := time.components_to_time(year, month, day, hour, minute, second) or_return
	days := [?]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
	if i64(time.day(stamp)) != day || days[time.weekday(stamp)] != s[:3] {return 0, false}
	return time.to_unix_seconds(stamp), true
}

@(private)
header_token :: proc "contextless" (c: u8) -> bool {
	switch c {
	case '0'..='9', 'A'..='Z', 'a'..='z', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	}
	return false
}

@(private)
cache_control :: proc(value: string, seen: ^bit_set[Cache_Age], max_age: ^i64) -> bool {
	rest := value
	for {
		rest = strings.trim_space(rest)
		n := 0
		for n < len(rest) && header_token(rest[n]) {n += 1}
		if n == 0 {return false}
		name := rest[:n]
		rest = strings.trim_space(rest[n:])
		arg: string
		if len(rest) > 0 && rest[0] == '=' {
			rest = strings.trim_space(rest[1:])
			if len(rest) > 0 && rest[0] == '"' {
				n = 1
				for n < len(rest) && rest[n] != '"' {
					if rest[n] == '\\' {n += 1}
					n += 1
				}
				if n >= len(rest) {return false}
				arg, rest = rest[1:n], rest[n+1:]
			} else {
				n = 0
				for n < len(rest) && header_token(rest[n]) {n += 1}
				if n == 0 {return false}
				arg, rest = rest[:n], rest[n:]
			}
		}
		if strings.equal_fold(name, "max-age") || strings.equal_fold(name, "s-maxage") {
			kind := Cache_Age.Shared if strings.equal_fold(name, "s-maxage") else Cache_Age.Private
			seconds, ok := decimal_header(arg)
			if !ok || kind in seen^ {return false}
			seen^ += {kind}
			max_age^ = min(max_age^, seconds)
		}
		rest = strings.trim_space(rest)
		if rest == "" {return true}
		if rest[0] != ',' {return false}
		rest = rest[1:]
	}
}

@(private)
Cache_Age :: enum {Private, Shared}

@(private)
pricing_freshness :: proc(head: ^http.Head, now: i64) -> (i64, Reason) {
	age, ages := header_value(head, "age")
	date, dates := header_value(head, "date")
	expires, expiries := header_value(head, "expires")
	if ages > 1 || dates > 1 || expiries > 1 {return 0, .Stale}
	if ages == 1 {
		n, ok := decimal_header(age)
		if !ok || n != 0 {return 0, .Stale}
	}
	issued := now
	if dates == 1 {
		stamp, ok := http_date(date)
		if !ok || stamp > now {return 0, .Stale}
		issued = stamp
	}
	expiry: i64
	if expiries == 1 {
		stamp, ok := http_date(expires)
		if !ok || stamp <= now {return 0, .Stale}
		expiry = stamp
	}
	seen: bit_set[Cache_Age]
	max_age := max(i64)
	for field in head.fields {
		switch {
		case strings.equal_fold(field.name, "cache-control"):
			if !cache_control(field.value, &seen, &max_age) {return 0, .Stale}
		case strings.equal_fold(field.name, "warning"):
			// Warning metadata is obsolete. Treat a response carrying it as
			// requiring revalidation rather than guessing which hop sent it.
			return 0, .Stale
		case strings.equal_fold(field.name, "trailer"):
			// The framing layer discards trailers, so freshness must be
			// established entirely by the final response head.
			names := field.value
			for name in strings.split_iterator(&names, ",") {
				n := strings.trim_space(name)
				if strings.equal_fold(n, "age") || strings.equal_fold(n, "date") ||
					strings.equal_fold(n, "expires") || strings.equal_fold(n, "cache-control") ||
					strings.equal_fold(n, "warning") {return 0, .Stale}
			}
		}
	}
	if seen != {} {
		if max_age > max(i64) - issued {return 0, .Stale}
		limit := issued + max_age
		if limit <= now {return 0, .Stale}
		expiry = limit if expiry == 0 else min(expiry, limit)
	}
	return expiry, .None
}

@(private)
pricing_head :: proc(p: ^Pricing_Transfer, head: ^http.Head) -> Reason {
	if pricing_stop(p) {
		return .Cancelled if p.refusal == .Cancelled else .Timeout
	}
	now := time.now()
	if time.diff(p.wall, now) < 0 {return .Stale}
	expiry, why := pricing_freshness(head, time.to_unix_seconds(now))
	if why != .None {return why}
	p.wall, p.expires_at = now, expiry
	return .None
}
