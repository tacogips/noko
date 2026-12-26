// RFC3339 to epoch milliseconds and back, proleptic Gregorian.
package cachepolicy

import "core:strings"

// 9999-12-31T23:59:59.999Z, the last time the four digit year form can carry.
MAXIMUM_TIME_MS :: 253_402_300_799_999

// The expiry time of a row, refused when the row or its expiry has no four
// digit year. The bound is tested before the addition. ttl_seconds is a valid
// policy value, so the subtraction cannot overflow.
expiry_ms :: proc(fetched_ms, ttl_seconds: i64) -> (ms: i64, ok: bool) {
	if fetched_ms < 0 || fetched_ms > MAXIMUM_TIME_MS - ttl_seconds * 1000 {
		return 0, false
	}
	return fetched_ms + ttl_seconds * 1000, true
}

@(private)
days_from_civil :: proc(year, month, day: i64) -> i64 {
	y := year - 1 if month <= 2 else year
	era := (y if y >= 0 else y - 399) / 400
	yoe := y - era * 400
	doy := (153 * (month - 3 if month > 2 else month + 9) + 2) / 5 + day - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

@(private)
civil_from_days :: proc(days: i64) -> (year, month, day: i64) {
	z := days + 719468
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day = doy - (153 * mp + 2) / 5 + 1
	month = mp + 3 if mp < 10 else mp - 9
	year = yoe + era * 400 + (1 if month <= 2 else 0)
	return
}

@(private)
field :: proc(s: string, at, width: int) -> (v: i64, ok: bool) {
	if at + width > len(s) {
		return
	}
	for i in at ..< at + width {
		if s[i] < '0' || s[i] > '9' {
			return
		}
		v = v * 10 + i64(s[i] - '0')
	}
	return v, true
}

@(private)
separator :: proc(s: string, at: int, c: u8) -> bool {
	return at < len(s) && s[at] == c
}

parse_rfc3339 :: proc(s: string) -> (ms: i64, ok: bool) {
	year := field(s, 0, 4) or_return
	month := field(s, 5, 2) or_return
	day := field(s, 8, 2) or_return
	hour := field(s, 11, 2) or_return
	minute := field(s, 14, 2) or_return
	second := field(s, 17, 2) or_return
	if !separator(s, 4, '-') || !separator(s, 7, '-') || !separator(s, 13, ':') || !separator(s, 16, ':') {
		return
	}
	if s[10] != 'T' && s[10] != 't' && s[10] != ' ' {
		return
	}
	if month < 1 || month > 12 || day < 1 || hour > 23 || minute > 59 || second > 59 {
		return
	}
	start := days_from_civil(year, month, 1)
	next := days_from_civil(year + 1, 1, 1) if month == 12 else days_from_civil(year, month + 1, 1)
	if day > next - start {
		return
	}
	at := 19
	millis: i64
	if separator(s, at, '.') {
		at += 1
		scale: i64 = 100
		count := 0
		for at < len(s) && s[at] >= '0' && s[at] <= '9' {
			millis += i64(s[at] - '0') * scale
			scale /= 10
			at += 1
			count += 1
		}
		if count == 0 {
			return
		}
	}
	offset: i64
	if at >= len(s) {
		return
	}
	switch s[at] {
	case 'Z', 'z':
		at += 1
	case '+', '-':
		oh := field(s, at + 1, 2) or_return
		om := field(s, at + 4, 2) or_return
		if !separator(s, at + 3, ':') || oh > 23 || om > 59 {
			return
		}
		offset = (oh * 60 + om) * 60
		if s[at] == '-' {
			offset = -offset
		}
		at += 6
	case:
		return
	}
	if at != len(s) {
		return
	}
	seconds := (start + day - 1) * 86400 + hour * 3600 + minute * 60 + second - offset
	return seconds * 1000 + millis, true
}

@(private)
pad :: proc(b: ^strings.Builder, v: i64, width: int) {
	scale: i64 = 1
	for _ in 1 ..< width {
		scale *= 10
	}
	n := v
	for scale > 0 {
		strings.write_byte(b, u8('0' + (n / scale) % 10))
		scale /= 10
	}
}

// UTC with exactly three fractional digits. The caller owns the result, whose
// builder capacity is not part of it: release it with the allocator's arena.
format_ms :: proc(ms: i64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_ms(&b, ms)
	return strings.to_string(b)
}

// ms is from 0 to MAXIMUM_TIME_MS: a later year would be cut to four digits.
write_ms :: proc(b: ^strings.Builder, ms: i64) {
	seconds := ms / 1000
	year, month, day := civil_from_days(seconds / 86400)
	rest := seconds % 86400
	pad(b, year, 4)
	strings.write_byte(b, '-')
	pad(b, month, 2)
	strings.write_byte(b, '-')
	pad(b, day, 2)
	strings.write_byte(b, 'T')
	pad(b, rest / 3600, 2)
	strings.write_byte(b, ':')
	pad(b, rest / 60 % 60, 2)
	strings.write_byte(b, ':')
	pad(b, rest % 60, 2)
	strings.write_byte(b, '.')
	pad(b, ms % 1000, 3)
	strings.write_byte(b, 'Z')
}
