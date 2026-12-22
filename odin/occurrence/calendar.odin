package occurrence

// Pure R5 one-shot calendar evaluation. Six field schedule parsing,
// expression_every, strict UTC instants and the bounded previous occurrence
// search over constant offset intervals. Zone offsets come from a supplied
// callback, so nothing here touches files, SQL, a clock, the environment or a
// platform handle. Follows noko-cron at a5e62e1.

SEARCH_YEARS :: 9
MAX_AGE_SECONDS :: 3600
EXPR_MAX :: 1024
ZONE_MAX :: 255
DAY :: 86400

// Explicit work limits. The search never walks seconds. It walks at most one
// probe per day and one local day per day of the window.
SAMPLE_LIMIT :: 12000
DAY_LIMIT :: 6000
INTERVAL_LIMIT :: 400

Error :: enum u8 {
	None,
	Invalid_Field_Count,
	Invalid_Field_Value,
	Invalid_Step,
	Invalid_Range,
	Invalid_Every,
	Invalid_Instant,
	Invalid_Zone,
	Invalid_Policy,
	Invalid_Limit,
	Too_Long,
	Zone_Unavailable,
	Work_Exhausted,
	No_Progress,
}

error_slug :: proc "contextless" (e: Error) -> string {
	switch e {
	case .None:
		return "ok"
	case .Invalid_Field_Count:
		return "invalid_field_count"
	case .Invalid_Field_Value:
		return "invalid_field_value"
	case .Invalid_Step:
		return "invalid_step"
	case .Invalid_Range:
		return "invalid_range"
	case .Invalid_Every:
		return "invalid_every"
	case .Invalid_Instant:
		return "invalid_instant"
	case .Invalid_Zone:
		return "invalid_zone"
	case .Invalid_Policy:
		return "invalid_policy"
	case .Invalid_Limit:
		return "invalid_limit"
	case .Too_Long:
		return "too_long"
	case .Zone_Unavailable:
		return "zone_unavailable"
	case .Work_Exhausted:
		return "work_exhausted"
	case .No_Progress:
		return "no_progress"
	}
	return "invalid_input"
}

Schedule :: struct {
	seconds:        u64,
	minutes:        u64,
	hours:          u32,
	days_of_month:  u32,
	months:         u16,
	days_of_week:   u8,
	dom_restricted: bool,
	dow_restricted: bool,
}

ALL_DAYS_OF_MONTH :: u32(0xFFFF_FFFE)
ALL_DAYS_OF_WEEK :: u8(0x7F)

@(private)
number :: proc "contextless" (s: string) -> (n: u32, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc: u64
	for b in transmute([]u8)s {
		if b < '0' || b > '9' {
			return 0, false
		}
		acc = acc * 10 + u64(b - '0')
		if acc > u64(max(u32)) {
			return 0, false
		}
	}
	return u32(acc), true
}

@(private)
field :: proc "contextless" (raw: string, lo, hi: u32, dow: bool) -> (bits: u64, err: Error) {
	if len(raw) == 0 {
		return 0, .Invalid_Field_Value
	}
	rest := raw
	for {
		comma := index_byte(rest, ',')
		item := rest if comma < 0 else rest[:comma]
		item_bits, ierr := field_item(item, lo, hi, dow)
		if ierr != .None {
			return 0, ierr
		}
		bits |= item_bits
		if comma < 0 {
			break
		}
		rest = rest[comma + 1:]
	}
	return bits, .None
}

@(private)
index_byte :: proc "contextless" (s: string, b: u8) -> int {
	for i in 0 ..< len(s) {
		if s[i] == b {
			return i
		}
	}
	return -1
}

@(private)
field_item :: proc "contextless" (item: string, lo, hi: u32, dow: bool) -> (bits: u64, err: Error) {
	if len(item) == 0 {
		return 0, .Invalid_Field_Value
	}
	base := item
	step := u32(1)
	stepped := false
	if slash := index_byte(item, '/'); slash >= 0 {
		stepped = true
		base = item[:slash]
		text := item[slash + 1:]
		if index_byte(text, '/') >= 0 {
			return 0, .Invalid_Step
		}
		n, ok := number(text)
		if !ok || n == 0 {
			return 0, .Invalid_Step
		}
		step = n
	}
	start, end: u32
	if base == "*" {
		start, end = lo, hi
	} else if dash := index_byte(base, '-'); dash >= 0 {
		a, aok := number(base[:dash])
		b, bok := number(base[dash + 1:])
		if !aok || !bok {
			return 0, .Invalid_Field_Value
		}
		start, end = a, b
	} else {
		n, ok := number(base)
		if !ok {
			return 0, .Invalid_Field_Value
		}
		start, end = n, hi if stepped else n
	}
	if start < lo || end > hi || start > hi || end < lo {
		return 0, .Invalid_Field_Value
	}
	if start > end {
		return 0, .Invalid_Range
	}
	n := u64(start)
	for n <= u64(end) {
		bits |= u64(1) << (n % 7 if dow else n)
		n += u64(step)
	}
	return bits, .None
}

@(private)
is_space :: proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\v' || b == '\f' || b == '\r'
}

// Parses a six field expression: second, minute, hour, day, month, weekday.
parse_schedule :: proc "contextless" (expr: string) -> (s: Schedule, err: Error) {
	if len(expr) > EXPR_MAX {
		return {}, .Too_Long
	}
	parts: [7]string
	count := 0
	i := 0
	for i < len(expr) {
		for i < len(expr) && is_space(expr[i]) {
			i += 1
		}
		if i >= len(expr) {
			break
		}
		start := i
		for i < len(expr) && !is_space(expr[i]) {
			i += 1
		}
		if count == 6 {
			return {}, .Invalid_Field_Count
		}
		parts[count] = expr[start:i]
		count += 1
	}
	if count != 6 {
		return {}, .Invalid_Field_Count
	}
	e: Error
	if s.seconds, e = field(parts[0], 0, 59, false); e != .None {
		return {}, e
	}
	if s.minutes, e = field(parts[1], 0, 59, false); e != .None {
		return {}, e
	}
	hours: u64
	if hours, e = field(parts[2], 0, 23, false); e != .None {
		return {}, e
	}
	dom: u64
	if dom, e = field(parts[3], 1, 31, false); e != .None {
		return {}, e
	}
	months: u64
	if months, e = field(parts[4], 1, 12, false); e != .None {
		return {}, e
	}
	dow: u64
	if dow, e = field(parts[5], 0, 7, true); e != .None {
		return {}, e
	}
	s.hours = u32(hours)
	s.days_of_month = u32(dom)
	s.months = u16(months)
	s.days_of_week = u8(dow)
	s.dom_restricted = s.days_of_month != ALL_DAYS_OF_MONTH
	s.dow_restricted = s.days_of_week != ALL_DAYS_OF_WEEK
	return s, .None
}

// Converts a divisor shorthand to an expression written into `out`.
expression_every :: proc "contextless" (shorthand: string, out: []u8) -> (expr: string, err: Error) {
	start, end := 0, len(shorthand)
	for start < end && is_space(shorthand[start]) {
		start += 1
	}
	for end > start && is_space(shorthand[end - 1]) {
		end -= 1
	}
	s := shorthand[start:end]
	if len(s) == 0 {
		return "", .Invalid_Every
	}
	unit := u8('m')
	digits := s
	switch s[len(s) - 1] {
	case 's', 'm', 'h':
		unit = s[len(s) - 1]
		digits = s[:len(s) - 1]
	}
	n, ok := number(digits)
	if !ok {
		return "", .Invalid_Every
	}
	modulus := u32(24) if unit == 'h' else 60
	if n == 0 || modulus % n != 0 {
		return "", .Invalid_Every
	}
	pattern: [16]u8
	plen := 0
	if n == 1 {
		pattern[0] = '*'
		plen = 1
	} else {
		pattern[0], pattern[1] = '*', '/'
		plen = 2 + put_u32(pattern[2:], n)
	}
	text := string(pattern[:plen])
	prefix: string
	suffix: string
	switch unit {
	case 's':
		prefix, suffix = "", " * * * * *"
	case 'h':
		prefix, suffix = "0 0 ", " * * *"
	case:
		prefix, suffix = "0 ", " * * * *"
	}
	if len(prefix) + len(text) + len(suffix) > len(out) {
		return "", .Too_Long
	}
	k := copy(out, prefix)
	k += copy(out[k:], text)
	k += copy(out[k:], suffix)
	return string(out[:k]), .None
}

@(private)
put_u32 :: proc "contextless" (out: []u8, v: u32) -> int {
	tmp: [10]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	return copy(out, tmp[i:])
}

// ---------------------------------------------------------------- dates

floor_div :: proc "contextless" (a, b: i64) -> i64 {
	q := a / b
	if a % b != 0 && ((a < 0) != (b < 0)) {
		q -= 1
	}
	return q
}

is_leap :: proc "contextless" (y: i64) -> bool {
	return y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
}

days_in_month :: proc "contextless" (y: i64, m: int) -> int {
	switch m {
	case 2:
		return 29 if is_leap(y) else 28
	case 4, 6, 9, 11:
		return 30
	}
	return 31
}

days_from_civil :: proc "contextless" (y0: i64, m: int, d: int) -> i64 {
	y := y0 - 1 if m <= 2 else y0
	era := floor_div(y, 400)
	yoe := y - era * 400
	mp := i64(m - 3) if m > 2 else i64(m + 9)
	doy := (153 * mp + 2) / 5 + i64(d) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

civil_from_days :: proc "contextless" (z0: i64) -> (y: i64, m: int, d: int) {
	z := z0 + 719468
	era := floor_div(z, 146097)
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	yy := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d = int(doy - (153 * mp + 2) / 5 + 1)
	m = int(mp + 3) if mp < 10 else int(mp - 9)
	y = yy + 1 if m <= 2 else yy
	return
}

// 0 is Sunday.
weekday :: proc "contextless" (days: i64) -> int {
	w := (days + 4) % 7
	if w < 0 {
		w += 7
	}
	return int(w)
}

// ---------------------------------------------------------------- instants

// One observation. nanos is the fraction in nanoseconds.
Instant :: struct {
	secs:  i64,
	nanos: u32,
}

@(private)
digits_at :: proc "contextless" (s: string, from, n: int) -> (v: int, ok: bool) {
	for i in from ..< from + n {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		v = v * 10 + int(s[i] - '0')
	}
	return v, true
}

// Strict real Gregorian UTC `YYYY-MM-DDTHH:MM:SS[.f{1,9}]Z`. Years 1970
// through 9999. No offsets, normalization, leap seconds or trailing bytes.
parse_instant :: proc "contextless" (text: string) -> (t: Instant, err: Error) {
	n := len(text)
	if n != 20 && (n < 22 || n > 30) {
		return {}, .Invalid_Instant
	}
	if text[4] != '-' || text[7] != '-' || text[10] != 'T' || text[13] != ':' || text[16] != ':' || text[n - 1] != 'Z' {
		return {}, .Invalid_Instant
	}
	ok: bool
	year, month, day, hour, minute, second: int
	if year, ok = digits_at(text, 0, 4); !ok {
		return {}, .Invalid_Instant
	}
	if month, ok = digits_at(text, 5, 2); !ok {
		return {}, .Invalid_Instant
	}
	if day, ok = digits_at(text, 8, 2); !ok {
		return {}, .Invalid_Instant
	}
	if hour, ok = digits_at(text, 11, 2); !ok {
		return {}, .Invalid_Instant
	}
	if minute, ok = digits_at(text, 14, 2); !ok {
		return {}, .Invalid_Instant
	}
	if second, ok = digits_at(text, 17, 2); !ok {
		return {}, .Invalid_Instant
	}
	if year < 1970 || month < 1 || month > 12 || day < 1 || day > days_in_month(i64(year), month) || hour > 23 || minute > 59 || second > 59 {
		return {}, .Invalid_Instant
	}
	nanos := u32(0)
	if n == 20 {
		if text[19] != 'Z' {
			return {}, .Invalid_Instant
		}
	} else {
		if text[19] != '.' {
			return {}, .Invalid_Instant
		}
		count := n - 21
		frac: int
		if frac, ok = digits_at(text, 20, count); !ok {
			return {}, .Invalid_Instant
		}
		scale := 1
		for _ in 0 ..< 9 - count {
			scale *= 10
		}
		nanos = u32(frac * scale)
	}
	days := days_from_civil(i64(year), month, day)
	return Instant{secs = days * DAY + i64(hour * 3600 + minute * 60 + second), nanos = nanos}, .None
}

// `YYYY-MM-DDTHH:MM:SSZ` into out, 20 bytes.
format_second :: proc "contextless" (secs: i64, out: []u8) -> string {
	return format_with(secs, out, true)
}

// `YYYYMMDDTHHMMSSZ`, 16 bytes.
format_compact :: proc "contextless" (secs: i64, out: []u8) -> string {
	return format_with(secs, out, false)
}

@(private)
format_with :: proc "contextless" (secs: i64, out: []u8, dashed: bool) -> string {
	days := floor_div(secs, DAY)
	sod := int(secs - days * DAY)
	y, m, d := civil_from_days(days)
	k := 0
	put :: proc "contextless" (out: []u8, k: ^int, v, width: int) {
		x := v
		for i := width - 1; i >= 0; i -= 1 {
			out[k^ + i] = u8('0' + x % 10)
			x /= 10
		}
		k^ += width
	}
	put(out, &k, int(y), 4)
	if dashed {
		out[k] = '-'
		k += 1
	}
	put(out, &k, m, 2)
	if dashed {
		out[k] = '-'
		k += 1
	}
	put(out, &k, d, 2)
	out[k] = 'T'
	k += 1
	put(out, &k, sod / 3600, 2)
	if dashed {
		out[k] = ':'
		k += 1
	}
	put(out, &k, sod / 60 % 60, 2)
	if dashed {
		out[k] = ':'
		k += 1
	}
	put(out, &k, sod % 60, 2)
	out[k] = 'Z'
	k += 1
	return string(out[:k])
}

// ---------------------------------------------------------------- zones

// Offset in seconds east of UTC at one UTC second. ok is false when the
// platform cannot answer, which fails the evaluation closed.
Offset_Fn :: #type proc(data: rawptr, utc: i64) -> (offset: i32, ok: bool)

Zone :: struct {
	data:   rawptr,
	offset: Offset_Fn, // nil means exact UTC
}

// Counters for the explicit work limits.
Work :: struct {
	samples:   int,
	days:      int,
	intervals: int,
}

@(private)
offset_at :: proc(z: Zone, utc: i64, w: ^Work) -> (i64, Error) {
	if z.offset == nil {
		return 0, .None
	}
	w.samples += 1
	if w.samples > SAMPLE_LIMIT {
		return 0, .Work_Exhausted
	}
	o, ok := z.offset(z.data, utc)
	if !ok {
		return 0, .Zone_Unavailable
	}
	return i64(o), .None
}

// Earliest UTC second at or after `lower` such that every second up to `t`
// has the offset `off`. Daily probes then bisection on the probe that differs.
@(private)
interval_start :: proc(z: Zone, t, off, lower: i64, w: ^Work) -> (start: i64, err: Error) {
	hi := t
	for hi > lower {
		p := max(hi - DAY, lower)
		o, e := offset_at(z, p, w)
		if e != .None {
			return 0, e
		}
		if o == off {
			hi = p
			continue
		}
		lo := p
		for hi - lo > 1 {
			mid := lo + (hi - lo) / 2
			om, em := offset_at(z, mid, w)
			if em != .None {
				return 0, em
			}
			if om == off {
				hi = mid
			} else {
				lo = mid
			}
		}
		return hi, .None
	}
	return hi, .None
}

// UTC second for a local wall second. The earlier instant of a fold wins. A
// gap resolves to the first valid wall second after it.
local_to_utc :: proc(z: Zone, local: i64, w: ^Work) -> (utc: i64, err: Error) {
	if z.offset == nil {
		return local, .None
	}
	o1, e1 := offset_at(z, local - DAY, w)
	if e1 != .None {
		return 0, e1
	}
	o2, e2 := offset_at(z, local + DAY, w)
	if e2 != .None {
		return 0, e2
	}
	best: i64
	found := false
	for pair in ([2]i64{o1, o2}) {
		c := local - pair
		oc, ec := offset_at(z, c, w)
		if ec != .None {
			return 0, ec
		}
		if oc == pair && (!found || c < best) {
			best, found = c, true
		}
	}
	if found {
		return best, .None
	}
	lo, hi := local - DAY, local + DAY
	for hi - lo > 1 {
		mid := lo + (hi - lo) / 2
		om, em := offset_at(z, mid, w)
		if em != .None {
			return 0, em
		}
		if om == o1 {
			lo = mid
		} else {
			hi = mid
		}
	}
	return hi, .None
}

// Lower bound of the nine year window as whole UTC seconds, inclusive.
lower_bound :: proc(z: Zone, obs: Instant, w: ^Work) -> (secs: i64, err: Error) {
	off, e := offset_at(z, obs.secs, w)
	if e != .None {
		return 0, e
	}
	local := obs.secs + off
	day := floor_div(local, DAY)
	sod := local - day * DAY
	y, m, d := civil_from_days(day)
	y -= SEARCH_YEARS
	if m == 2 && d == 29 && !is_leap(y) {
		d = 28
	}
	utc, ce := local_to_utc(z, days_from_civil(y, m, d) * DAY + sod, w)
	if ce != .None {
		return 0, ce
	}
	if obs.nanos > 0 {
		utc += 1
	}
	return utc, .None
}

@(private)
day_matches :: proc "contextless" (s: ^Schedule, day: i64, m, d: int) -> bool {
	if s.months & (1 << u32(m)) == 0 {
		return false
	}
	dom := s.days_of_month & (1 << u32(d)) != 0
	dow := s.days_of_week & (1 << u32(weekday(day))) != 0
	switch {
	case s.dom_restricted && s.dow_restricted:
		return dom || dow
	case s.dom_restricted:
		return dom
	case s.dow_restricted:
		return dow
	}
	return true
}

// Greatest second of day inside [lower, upper] that the time masks accept.
@(private)
greatest_time :: proc "contextless" (s: ^Schedule, upper, lower: i64) -> (sod: i64, ok: bool) {
	for h := upper / 3600; h >= 0; h -= 1 {
		if s.hours & (1 << u32(h)) == 0 {
			continue
		}
		room := min(upper - h * 3600, 3599)
		for m := room / 60; m >= 0; m -= 1 {
			if s.minutes & (1 << u64(m)) == 0 {
				continue
			}
			sec_cap := i64(59)
			if m == room / 60 {
				sec_cap = room - m * 60
			}
			for sec := sec_cap; sec >= 0; sec -= 1 {
				if s.seconds & (1 << u64(sec)) == 0 {
					continue
				}
				v := h * 3600 + m * 60 + sec
				if v < lower {
					return 0, false
				}
				return v, true
			}
		}
	}
	return 0, false
}

@(private)
find_in_interval :: proc(s: ^Schedule, a, b, off: i64, w: ^Work) -> (utc: i64, found: bool, err: Error) {
	hi_local, lo_local := b + off, a + off
	day_hi, day_lo := floor_div(hi_local, DAY), floor_div(lo_local, DAY)
	for day := day_hi; day >= day_lo; day -= 1 {
		w.days += 1
		if w.days > DAY_LIMIT {
			return 0, false, .Work_Exhausted
		}
		_, m, d := civil_from_days(day)
		if s.months & (1 << u32(m)) == 0 {
			// Jump to the day before this month began.
			day -= i64(d - 1)
			continue
		}
		if !day_matches(s, day, m, d) {
			continue
		}
		upper := i64(DAY - 1)
		if day == day_hi {
			upper = hi_local - day * DAY
		}
		lower := i64(0)
		if day == day_lo {
			lower = lo_local - day * DAY
		}
		if sod, ok := greatest_time(s, upper, lower); ok {
			return day * DAY + sod - off, true, .None
		}
	}
	return 0, false, .None
}

// Greatest matching whole UTC second strictly before `obs` inside the window.
previous_occurrence :: proc(s: ^Schedule, z: Zone, obs: Instant, w: ^Work) -> (secs: i64, found: bool, err: Error) {
	end := obs.secs if obs.nanos > 0 else obs.secs - 1
	lower, le := lower_bound(z, obs, w)
	if le != .None {
		return 0, false, le
	}
	t := end
	for t >= lower {
		w.intervals += 1
		if w.intervals > INTERVAL_LIMIT {
			return 0, false, .Work_Exhausted
		}
		off, oe := offset_at(z, t, w)
		if oe != .None {
			return 0, false, oe
		}
		a, ae := interval_start(z, t, off, lower, w)
		if ae != .None {
			return 0, false, ae
		}
		if a > t {
			return 0, false, .No_Progress
		}
		hit, ok, fe := find_in_interval(s, a, t, off, w)
		if fe != .None {
			return 0, false, fe
		}
		if ok {
			return hit, true, .None
		}
		if a <= lower {
			break
		}
		t = a - 1
	}
	return 0, false, .None
}
