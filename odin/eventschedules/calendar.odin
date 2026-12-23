package eventschedules

import "core:unicode"
import "core:unicode/utf8"
import oc "../occurrence"

// Inclusive search bound of ten times 366 days, in seconds.
HORIZON :: i64(316224000)
// 0000-01-01T00:00:00Z and 9999-12-31T23:59:59Z, the representable range.
MIN_SECOND :: i64(-62167219200)
MAX_SECOND :: i64(253402300799)

// Six field expression. The grammar is the verified occurrence parser. Every
// Unicode white space separates fields. Expressions above the parser bound are
// refused.
parse :: proc(expr: string) -> (schedule: oc.Schedule, ok: bool) {
	if len(expr) > oc.EXPR_MAX {
		return {}, false
	}
	buf: [oc.EXPR_MAX]u8
	n := 0
	for r in expr {
		separator := unicode.is_space(r) || r == 0x1680
		bytes, width := utf8.encode_rune(' ' if separator else r)
		if n + width > len(buf) {
			return {}, false
		}
		n += copy(buf[n:], bytes[:width])
	}
	s, err := oc.parse_schedule(string(buf[:n]))
	return s, err == .None
}

// Strict future and inclusive horizon. Safe for every pair of i64 values.
within_horizon :: proc "contextless" (now, candidate: i64) -> bool {
	return candidate > now && u64(candidate) - u64(now) <= u64(HORIZON)
}

// Two restricted day fields combine with OR. A sole restriction decides. No
// restriction accepts every day. The month always has to match.
day_selected :: proc "contextless" (month_ok, dom_restricted, dow_restricted, dom, dow: bool) -> bool {
	if !month_ok {
		return false
	}
	switch {
	case dom_restricted && dow_restricted:
		return dom || dow
	case dom_restricted:
		return dom
	case dow_restricted:
		return dow
	}
	return true
}

// Least second of day at or after lower that the time masks accept.
@(private)
least_time :: proc "contextless" (s: ^oc.Schedule, lower: i64) -> (sod: i64, ok: bool) {
	for h := lower / 3600; h < 24; h += 1 {
		if s.hours & (1 << u64(h)) == 0 {
			continue
		}
		hour := h * 3600
		for m := max(lower - hour, 0) / 60; m < 60; m += 1 {
			if s.minutes & (1 << u64(m)) == 0 {
				continue
			}
			minute := hour + m * 60
			for second := max(lower - minute, 0); second < 60; second += 1 {
				if s.seconds & (1 << u64(second)) != 0 {
					return minute + second, true
				}
			}
		}
	}
	return 0, false
}

// Least matching whole UTC second t with now < t <= now + HORIZON. A paused
// schedule has none. ok is false when the answer is not representable, so no
// fallback date is ever produced.
next_fire :: proc "contextless" (schedule: oc.Schedule, paused: bool, now: i64) -> (second: i64, found: bool, ok: bool) {
	if paused {
		return 0, false, true
	}
	if now < MIN_SECOND || now > MAX_SECOND {
		return 0, false, false
	}
	s := schedule
	first := now + 1
	first_day := oc.floor_div(first, oc.DAY)
	last_day := oc.floor_div(now + HORIZON, oc.DAY)
	for day := first_day; day <= last_day; day += 1 {
		_, month, date := oc.civil_from_days(day)
		if !day_selected(
			s.months & (1 << u64(month)) != 0,
			s.dom_restricted,
			s.dow_restricted,
			s.days_of_month & (1 << u64(date)) != 0,
			s.days_of_week & (1 << u64(oc.weekday(day))) != 0,
		) {
			continue
		}
		lower := first - day * oc.DAY if day == first_day else 0
		sod, hit := least_time(&s, lower)
		if !hit {
			continue
		}
		t := day * oc.DAY + sod
		if !within_horizon(now, t) {
			return 0, false, true
		}
		if t > MAX_SECOND {
			return 0, false, false
		}
		return t, true, true
	}
	return 0, false, now + HORIZON <= MAX_SECOND
}
