package datastep

import "core:fmt"
import "core:strings"

@(private)
Zone_Rule :: struct {
	start, count: int,
	initial: i32,
	future: int,
}

@(private)
Zone_Date_Rule :: struct {
	month, week, weekday, seconds: int,
}

@(private)
Zone_Future :: struct {
	standard, daylight: i32,
	start, end: Zone_Date_Rule,
}

@(private)
Signal_Instant :: struct {
	stamp: i64,
	millis: int,
	leap: bool,
}

@(private)
Signal_Date :: struct {
	year, month, day, hour, minute, second: int,
}

@(private)
time_interval :: proc(w: ^Work, config: ^Value) -> (int, Reason) {
	v := control_get(config, "intervalMinutes")
	if v == nil {return 5, .None}
	n: i64
	if v.kind == .String {
		if len(v.text) == 0 || len(v.text) > 20 {return 0, .Config}
		for i in 0..<len(v.text) {
			d := v.text[i]
			if d < '0' || d > '9' || n > (i64(max(u32))-i64(d-'0'))/10 {return 0, .Config}
			n = n*10+i64(d-'0')
		}
	} else {
		exact: bool
		if v.kind != .Number {return 0, .Config}
		d, valid, reason := decimal_scan(w, v.text)
		if reason != .None {return 0, reason}
		if !valid {return 0, .Config}
		n, exact = decimal_int(d)
		if !exact {return 0, .Config}
	}
	if n < 1 || n > i64(max(u32)) {return 0, .Config}
	return int(n), .None
}

@(private)
time_floor :: proc "contextless" (n, d: i64) -> i64 {
	return n/d - (1 if n%d < 0 else 0)
}

@(private)
time_leap_year :: proc "contextless" (y: int) -> bool {
	return y%4 == 0 && (y%100 != 0 || y%400 == 0)
}

@(private)
time_month_days :: proc "contextless" (year, month: int) -> int {
	lengths := [12]int{31,28,31,30,31,30,31,31,30,31,30,31}
	return lengths[month-1] + (1 if month == 2 && time_leap_year(year) else 0)
}

@(private)
time_year_days :: proc "contextless" (y: int) -> i64 {
	prev := i64(y)-1
	return 365*prev + time_floor(prev, 4) - time_floor(prev, 100) + time_floor(prev, 400) - 719162
}

@(private)
time_days :: proc "contextless" (y, m, d: int) -> i64 {
	days := time_year_days(y) + i64(d-1)
	for month in 1..<m {days += i64(time_month_days(y, month))}
	return days
}

@(private)
time_date :: proc "contextless" (stamp: i64) -> Signal_Date {
	days := time_floor(stamp, 86400)
	second := int(stamp-days*86400)
	// RFC3339 admits four source year digits; offsets can cross one boundary.
	lo, hi := -2, 10002
	for lo+1 < hi {
		mid := lo+(hi-lo)/2
		if time_year_days(mid) <= days {lo = mid} else {hi = mid}
	}
	d := int(days-time_year_days(lo))
	m := 1
	for d >= time_month_days(lo, m) {
		d -= time_month_days(lo, m)
		m += 1
	}
	return {lo, m, d+1, second/3600, second/60%60, second%60}
}

@(private)
time_digits :: proc "contextless" (s: string) -> int {
	n := 0
	for i in 0..<len(s) {
		if s[i] < '0' || s[i] > '9' {return -1}
		n = n*10+int(s[i]-'0')
	}
	return n
}

@(private)
time_parse :: proc "contextless" (s: string) -> (Signal_Instant, Reason) {
	if len(s) < 20 || s[4] != '-' || s[7] != '-' || s[13] != ':' || s[16] != ':' ||
	   (s[10] != 'T' && s[10] != 't' && s[10] != ' ') {return {}, .Input}
	y, m, d := time_digits(s[:4]), time_digits(s[5:7]), time_digits(s[8:10])
	h, minute, sec := time_digits(s[11:13]), time_digits(s[14:16]), time_digits(s[17:19])
	if y < 0 || m < 1 || m > 12 || d < 1 || d > time_month_days(y, m) ||
	   h < 0 || h > 23 || minute < 0 || minute > 59 || sec < 0 || sec > 60 {return {}, .Input}
	at, millis := 19, 0
	if s[at] == '.' {
		at += 1
		start := at
		for at < len(s) && s[at] >= '0' && s[at] <= '9' {at += 1}
		if at == start {return {}, .Input}
		width := min(at-start, 3)
		millis = time_digits(s[start:start+width])
		for _ in width..<3 {millis *= 10}
	}
	if at == len(s) {return {}, .Input}
	offset := 0
	switch s[at] {
	case 'Z', 'z':
		if at+1 != len(s) {return {}, .Input}
	case '+', '-':
		if len(s)-at != 6 || s[at+3] != ':' {return {}, .Input}
		hh, mm := time_digits(s[at+1:at+3]), time_digits(s[at+4:at+6])
		if hh < 0 || hh > 23 || mm < 0 || mm > 59 {return {}, .Input}
		offset = hh*3600 + mm*60
		if s[at] == '-' {offset = -offset}
	case: return {}, .Input
	}
	stamp := time_days(y,m,d)*86400 + i64(h*3600+minute*60+min(59,sec)-offset)
	return {stamp, millis, sec == 60}, .None
}

@(private)
time_zone :: proc(w: ^Work, name: string) -> (zone: Zone_Rule, r: Reason) {
	lo, hi := 0, len(TIME_ZONE_NAMES)
	for lo < hi {
		mid := lo+(hi-lo)/2
		key := TIME_ZONE_NAMES[mid]
		tick_bytes(w, min(len(name), len(key))) or_return
		if key == name {return TIME_RULES[TIME_ZONE_INDEX[mid]], .None}
		if key < name {lo = mid+1} else {hi = mid}
	}
	return {}, .Input
}

@(private)
time_rule_stamp :: proc "contextless" (year: int, date: Zone_Date_Rule, prior: i32) -> i64 {
	first := time_days(year, date.month, 1)
	weekday := int((first+4) - 7*time_floor(first+4, 7))
	day := 1+(date.weekday-weekday+7)%7 + 7*(date.week-1)
	if day > time_month_days(year, date.month) {day -= 7}
	return (first+i64(day-1))*86400 + i64(date.seconds) - i64(prior)
}

@(private)
time_offset :: proc(w: ^Work, zone: Zone_Rule, stamp: i64) -> (offset: i32, r: Reason) {
	end := zone.start+zone.count
	if zone.count == 0 || stamp > TIME_TRANSITION_AT[end-1] {
		tick(w) or_return
		tail := TIME_FUTURE[zone.future]
		if tail.start.month == 0 {return tail.standard, .None}
		year := time_date(stamp+i64(tail.standard)).year
		from := time_rule_stamp(year, tail.start, tail.standard)
		to := time_rule_stamp(year, tail.end, tail.daylight)
		if from < to && stamp >= from && stamp < to || from > to && (stamp >= from || stamp < to) {
			return tail.daylight, .None
		}
		return tail.standard, .None
	}
	lo, hi := zone.start, end
	for lo < hi {
		tick(w) or_return
		mid := lo+(hi-lo)/2
		if TIME_TRANSITION_AT[mid] <= stamp {lo = mid+1} else {hi = mid}
	}
	if lo == zone.start {return zone.initial, .None}
	return TIME_TRANSITION_OFFSET[lo-1], .None
}

@(private)
time_input_text :: proc(w: ^Work, input: ^Value, key: string, limit: int) -> (s: string, r: Reason) {
	v := control_get(input, key)
	if v == nil || v.kind != .String {return "", .Shape}
	tick_bytes(w, len(v.text)) or_return
	s = strings.trim_space(v.text)
	if len(s) == 0 || len(s) > limit {return "", .Input}
	return s, .None
}

@(private)
op_time_signal :: proc(w: ^Work, config, input: ^Value) -> (out: ^Value, r: Reason) {
	interval := time_interval(w, config) or_return
	scheduled := time_input_text(w, input, "scheduledAt", 64) or_return
	name := time_input_text(w, input, "timezone", 128) or_return
	instant := time_parse(scheduled) or_return
	zone := time_zone(w, name) or_return
	offset := time_offset(w, zone, instant.stamp) or_return
	local, utc := time_date(instant.stamp+i64(offset)), time_date(instant.stamp)
	if instant.leap {utc.second += 1; local.second += 1}
	announce := local.second == 0 && local.minute%interval == 0
	utc_buf, local_buf, year_buf, local_year_buf: [48]u8
	utc_year := time_format_year(utc.year, year_buf[:])
	local_year := time_format_year(local.year, local_year_buf[:])
	utc_raw := fmt.bprintf(utc_buf[:], "%s-%02d-%02dT%02d:%02d:%02d.%03dZ", utc_year, utc.month, utc.day, utc.hour, utc.minute, utc.second, instant.millis)
	local_raw := fmt.bprintf(local_buf[:], "%s-%02d-%02d %02d:%02d", local_year, local.month, local.day, local.hour, local.minute)
	utc_text := control_join_text(w, {utc_raw}) or_return
	local_text := control_join_text(w, {local_raw}) or_return
	reply := ""
	if announce {reply = control_join_text(w, {"時報です。", name, " の現在時刻は ", local_text, " です。"}) or_return}
	flag := mk_bool(w, announce) or_return
	payload := object_of(w, {
		{"status", mk_string(w, "ok") or_return},
		{"addon", mk_string(w, "noko/time-signal") or_return},
		{"scheduledAt", mk_string(w, utc_text) or_return},
		{"timezone", mk_string(w, name) or_return},
		{"intervalMinutes", mk_int(w, interval) or_return},
		{"localTime", mk_string(w, local_text) or_return},
		{"shouldAnnounce", flag},
		{"replyText", mk_string(w, reply) or_return},
	}) or_return
	return control_envelope(w, payload, {{"should_announce", flag}})
}

@(private)
time_format_year :: proc(y: int, buf: []u8) -> string {
	if y < 0 {return fmt.bprintf(buf, "-%04d", -y)}
	if y > 9999 {return fmt.bprintf(buf, "+%d", y)}
	return fmt.bprintf(buf, "%04d", y)
}
