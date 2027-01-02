package taskreconcile

// RFC 3339 instants in UTC seconds and nanoseconds. Years 0000 to 9999.

SECONDS_PER_DAY :: i64(86400)
NANOS_PER_SECOND :: i64(1_000_000_000)
TIMESTAMP_BYTES :: 40

Instant :: struct {
	seconds: i64,
	nanos:   u32,
}

Precision :: enum u8 {
	Auto,   // 0, 3, 6 or 9 fraction digits, as stored session timestamps
	Millis, // exactly three, as evidence timestamps
}

before :: proc(a, b: Instant) -> bool {
	return a.seconds < b.seconds || a.seconds == b.seconds && a.nanos < b.nanos
}

from_unix_nanos :: proc(nanos: i64) -> Instant {
	seconds := nanos / NANOS_PER_SECOND
	rest := nanos % NANOS_PER_SECOND
	if rest < 0 {
		seconds -= 1
		rest += NANOS_PER_SECOND
	}
	return {seconds, u32(rest)}
}

// Howard Hinnant's civil calendar conversions.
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
number :: proc(s: string, at, count: int) -> (value: i64, ok: bool) {
	if at + count > len(s) {return 0, false}
	for i in at ..< at + count {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		value = value * 10 + i64(s[i] - '0')
	}
	return value, true
}

@(private)
separator :: proc(s: string, at: int, want: u8) -> bool {
	return at < len(s) && s[at] == want
}

parse_rfc3339 :: proc(s: string) -> (out: Instant, ok: bool) {
	year := number(s, 0, 4) or_return
	month := number(s, 5, 2) or_return
	day := number(s, 8, 2) or_return
	hour := number(s, 11, 2) or_return
	minute := number(s, 14, 2) or_return
	second := number(s, 17, 2) or_return
	if !separator(s, 4, '-') || !separator(s, 7, '-') || !separator(s, 13, ':') || !separator(s, 16, ':') {return}
	if s[10] != 'T' && s[10] != 't' && s[10] != ' ' {return}
	if month < 1 || month > 12 || day < 1 || hour > 23 || minute > 59 || second > 60 {return}
	days := days_from_civil(year, month, day)
	y, m, d := civil_from_days(days)
	if y != year || m != month || d != day {return}
	at := 19
	nanos := i64(0)
	if separator(s, at, '.') {
		at += 1
		start := at
		scale := NANOS_PER_SECOND / 10
		for at < len(s) && s[at] >= '0' && s[at] <= '9' {
			nanos += i64(s[at] - '0') * scale
			scale /= 10
			at += 1
		}
		if at == start {return}
	}
	offset := i64(0)
	if at >= len(s) {return}
	switch s[at] {
	case 'Z', 'z':
		at += 1
	case '+', '-':
		sign := i64(-1) if s[at] == '-' else i64(1)
		oh := number(s, at + 1, 2) or_return
		om := number(s, at + 4, 2) or_return
		if !separator(s, at + 3, ':') || oh > 23 || om > 59 {return}
		offset = sign * (oh * 3600 + om * 60)
		at += 6
	case:
		return
	}
	if at != len(s) {return}
	out = {days * SECONDS_PER_DAY + hour * 3600 + minute * 60 + second - offset, u32(nanos)}
	return out, true
}

@(private)
put_decimal :: proc(dst: []u8, value: i64) {
	v := value
	for i := len(dst) - 1; i >= 0; i -= 1 {
		dst[i] = u8('0') + u8(v % 10)
		v /= 10
	}
}

// The result borrows buf.
format_rfc3339 :: proc(t: Instant, precision: Precision, buf: ^[TIMESTAMP_BYTES]u8) -> string {
	days := t.seconds / SECONDS_PER_DAY
	rest := t.seconds % SECONDS_PER_DAY
	if rest < 0 {
		days -= 1
		rest += SECONDS_PER_DAY
	}
	year, month, day := civil_from_days(days)
	put_decimal(buf[0:4], year)
	buf[4] = '-'
	put_decimal(buf[5:7], month)
	buf[7] = '-'
	put_decimal(buf[8:10], day)
	buf[10] = 'T'
	put_decimal(buf[11:13], rest / 3600)
	buf[13] = ':'
	put_decimal(buf[14:16], rest / 60 % 60)
	buf[16] = ':'
	put_decimal(buf[17:19], rest % 60)
	n := 19
	digits := 3
	if precision == .Auto {
		switch {
		case t.nanos == 0: digits = 0
		case t.nanos % 1_000_000 == 0: digits = 3
		case t.nanos % 1_000 == 0: digits = 6
		case: digits = 9
		}
	}
	if digits > 0 {
		fraction := i64(t.nanos)
		for _ in digits ..< 9 {fraction /= 10}
		buf[n] = '.'
		put_decimal(buf[n + 1:n + 1 + digits], fraction)
		n += 1 + digits
	}
	buf[n] = 'Z'
	return string(buf[:n + 1])
}
