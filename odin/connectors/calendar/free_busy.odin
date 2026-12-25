// The rules of a freeBusy request, checked before anything is sent.
package connector_calendar

import "core:time/datetime"

MAX_SPAN_SECONDS :: 366 * 86_400
MAX_ITEMS :: 50

@(private)
number_at :: proc "contextless" (s: string, at, n: int) -> (i64, bool) {
	if at + n > len(s) {return 0, false}
	v: i64
	for i in at ..< at + n {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + i64(s[i] - '0')
	}
	return v, true
}

// One RFC 3339 instant: seconds from a fixed day and nanoseconds, in UTC.
parse_time :: proc(s: string) -> (seconds: i64, nanos: i64, ok: bool) {
	if len(s) < 20 || s[4] != '-' || s[7] != '-' || s[13] != ':' || s[16] != ':' {return 0, 0, false}
	if s[10] != 'T' && s[10] != 't' && s[10] != ' ' {return 0, 0, false}
	year, a := number_at(s, 0, 4)
	month, b := number_at(s, 5, 2)
	day, c := number_at(s, 8, 2)
	hour, d := number_at(s, 11, 2)
	minute, e := number_at(s, 14, 2)
	second, f := number_at(s, 17, 2)
	if !a || !b || !c || !d || !e || !f || hour > 23 || minute > 59 || second > 60 {return 0, 0, false}
	ordinal, err := datetime.components_to_ordinal(year, month, day)
	if err != .None {return 0, 0, false}
	i := 19
	fraction: i64
	if s[i] == '.' {
		i += 1
		start := i
		scale: i64 = 100_000_000
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			fraction += i64(s[i] - '0') * scale
			scale /= 10
			i += 1
		}
		if i == start {return 0, 0, false}
	}
	if i >= len(s) {return 0, 0, false}
	offset: i64
	switch s[i] {
	case 'Z', 'z':
		if i + 1 != len(s) {return 0, 0, false}
	case '+', '-':
		if i + 6 != len(s) || s[i + 3] != ':' {return 0, 0, false}
		oh, g := number_at(s, i + 1, 2)
		om, h := number_at(s, i + 4, 2)
		if !g || !h || oh > 23 || om > 59 {return 0, 0, false}
		offset = oh * 3600 + om * 60
		if s[i] == '-' {offset = -offset}
	case:
		return 0, 0, false
	}
	return i64(ordinal) * 86_400 + hour * 3600 + minute * 60 + second - offset, fraction, true
}

// Plain digits from 1 to most, when the member is there at all.
@(private)
count_valid :: proc(v: ^Value, key: string, most: i64) -> bool {
	m, ok := json_get(v, key)
	if !ok {return true}
	if m.kind != .Number || len(m.text) > 3 {return false}
	n, digits_only := number_at(m.text, 0, len(m.text))
	return digits_only && n >= 1 && n <= most
}

free_busy_valid :: proc(v: ^Value) -> bool {
	if v == nil || v.kind != .Object {return false}
	low, a := json_string(v, "timeMin")
	high, b := json_string(v, "timeMax")
	if !a || !b {return false}
	min_s, min_ns, c := parse_time(low)
	max_s, max_ns, d := parse_time(high)
	if !c || !d {return false}
	if max_s < min_s || (max_s == min_s && max_ns <= min_ns) {return false}
	span, span_ns := max_s - min_s, max_ns - min_ns
	if span_ns < 0 {span, span_ns = span - 1, span_ns + 1_000_000_000}
	if span > MAX_SPAN_SECONDS || (span == MAX_SPAN_SECONDS && span_ns > 0) {return false}
	items, e := json_get(v, "items")
	if !e || items.kind != .Array || len(items.members) == 0 || len(items.members) > MAX_ITEMS {return false}
	for &item in items.members {
		id, ok := json_string(&item.value, "id")
		if !ok || id == "" {return false}
	}
	if !count_valid(v, "groupExpansionMax", 100) || !count_valid(v, "calendarExpansionMax", 50) {return false}
	if zone, ok := json_get(v, "timeZone"); ok && (zone.kind != .String || zone.text == "") {return false}
	return true
}
