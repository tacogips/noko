// RFC 3339 and RFC 822 dates as Unix seconds.
package connector_web

@(private)
number :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 9 {return 0, false}
	v := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + int(s[i] - '0')
	}
	return v, true
}

@(private)
days_in :: proc "contextless" (year, month: int) -> int {
	switch month {
	case 2:
		return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
	case 4, 6, 9, 11:
		return 30
	}
	return 31
}

// Days since 1970-01-01 (Howard Hinnant's days_from_civil).
@(private)
days_from_civil :: proc "contextless" (year, month, day: int) -> i64 {
	y := i64(year - (month <= 2 ? 1 : 0))
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400
	doy := i64((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1)
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

@(private)
seconds_of :: proc "contextless" (year, month, day, hour, minute, second, offset: int) -> (i64, bool) {
	if year < 1 || year > 9999 || month < 1 || month > 12 || day < 1 || day > days_in(year, month) ||
	   hour < 0 || hour > 23 || minute < 0 || minute > 59 || second < 0 || second > 60 {
		return 0, false
	}
	t := days_from_civil(year, month, day) * 86400 + i64(hour) * 3600 + i64(minute) * 60 + i64(min(second, 59)) - i64(offset)
	// Year 1 to 9999 after the zone is applied.
	if t < -62135596800 || t > 253402300799 {return 0, false}
	return t, true
}

// "Z" or "+hhmm", with a colon when colon is set.
@(private)
numeric_zone :: proc "contextless" (s: string, colon: bool) -> (int, bool) {
	if len(s) != (colon ? 6 : 5) || (s[0] != '+' && s[0] != '-') || (colon && s[3] != ':') {return 0, false}
	h, hok := number(s[1:3])
	m, mok := number(s[len(s) - 2:])
	if !hok || !mok || h > 23 || m > 59 {return 0, false}
	offset := h * 3600 + m * 60
	return s[0] == '-' ? -offset : offset, true
}

@(private)
parse_rfc3339 :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) < 20 || s[4] != '-' || s[7] != '-' || (s[10] != 'T' && s[10] != 't' && s[10] != ' ') ||
	   s[13] != ':' || s[16] != ':' {
		return 0, false
	}
	year, yok := number(s[0:4])
	month, mok := number(s[5:7])
	day, dok := number(s[8:10])
	hour, hok := number(s[11:13])
	minute, iok := number(s[14:16])
	second, sok := number(s[17:19])
	if !yok || !mok || !dok || !hok || !iok || !sok {return 0, false}
	rest := s[19:]
	if rest[0] == '.' {
		i := 1
		for i < len(rest) && rest[i] >= '0' && rest[i] <= '9' {i += 1}
		if i == 1 {return 0, false}
		rest = rest[i:]
	}
	offset := 0
	if rest != "Z" && rest != "z" {
		ok: bool
		offset, ok = numeric_zone(rest, true)
		if !ok {return 0, false}
	}
	return seconds_of(year, month, day, hour, minute, second, offset)
}

@(private)
Zone :: struct {
	name:  string,
	hours: int,
}

@(private)
ZONES := [?]Zone {
	{"GMT", 0}, {"UT", 0}, {"UTC", 0}, {"Z", 0}, {"EST", -5}, {"EDT", -4}, {"CST", -6}, {"CDT", -5},
	{"MST", -7}, {"MDT", -6}, {"PST", -8}, {"PDT", -7},
}

@(private)
MONTH_NAMES := [?]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

@(private)
parse_rfc822 :: proc "contextless" (s: string) -> (i64, bool) {
	parts: [6]string
	n := 0
	for i := 0; i < len(s); {
		if is_space(s[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && !is_space(s[i]) {i += 1}
		if n == len(parts) {return 0, false}
		parts[n] = s[start:i]
		n += 1
	}
	first := 0
	if n > 0 && parts[0][len(parts[0]) - 1] == ',' {first = 1}
	if n - first != 5 {return 0, false}
	day, dok := number(parts[first])
	month := 0
	for m, i in MONTH_NAMES {
		if parts[first + 1] == m {month = i + 1}
	}
	year_text := parts[first + 2]
	year, yok := number(year_text)
	if len(year_text) == 2 {
		year += year < 50 ? 2000 : 1900
	} else if len(year_text) != 4 {
		return 0, false
	}
	clock := parts[first + 3]
	if len(clock) != 5 && len(clock) != 8 {return 0, false}
	if clock[2] != ':' || (len(clock) == 8 && clock[5] != ':') {return 0, false}
	hour, hok := number(clock[0:2])
	minute, mok := number(clock[3:5])
	second, sok := 0, true
	if len(clock) == 8 {second, sok = number(clock[6:8])}
	if !dok || !yok || !hok || !mok || !sok {return 0, false}
	zone := parts[first + 4]
	for z in ZONES {
		if zone == z.name {return seconds_of(year, month, day, hour, minute, second, z.hours * 3600)}
	}
	offset, ok := numeric_zone(zone, false)
	if !ok {return 0, false}
	return seconds_of(year, month, day, hour, minute, second, offset)
}

@(private)
parse_date :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) > 64 {return 0, false}
	if t, ok := parse_rfc3339(s); ok {return t, true}
	return parse_rfc822(s)
}

// "2026-01-02T03:04:05Z". t is within the years 1 to 9999.
@(private)
format_time :: proc(t: i64, allocator := context.allocator) -> string {
	days := t / 86400
	rest := t % 86400
	if rest < 0 {days, rest = days - 1, rest + 86400}
	// Hinnant's civil_from_days.
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	month := mp < 10 ? mp + 3 : mp - 9
	year := yoe + era * 400 + (month <= 2 ? 1 : 0)
	out, err := make([]u8, 20, allocator)
	if err != nil {return ""}
	pair :: proc(out: []u8, at: int, v: i64) {
		out[at], out[at + 1] = u8('0' + v / 10 % 10), u8('0' + v % 10)
	}
	pair(out, 0, year / 100)
	pair(out, 2, year)
	pair(out, 5, month)
	pair(out, 8, day)
	pair(out, 11, rest / 3600)
	pair(out, 14, rest / 60 % 60)
	pair(out, 17, rest % 60)
	out[4], out[7], out[10], out[13], out[16], out[19] = '-', '-', 'T', ':', ':', 'Z'
	return string(out)
}
