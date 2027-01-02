package routine

// Checked UTC time, the minute-step schedule and simulated overlap. There is no
// clock here and no tick loop. A decision is a value and never an effect.

// 9999-12-31T23:59:59.999Z in Unix milliseconds.
MAX_MS :: i64(253402300799999)
// Canonical text is YYYY-MM-DDTHH:MM:SS.mmmZ.
UTC_BYTES :: 24
MINUTE_MS :: i64(60_000)
DAY_MS :: i64(86_400_000)

time_valid :: proc "contextless" (ms: i64) -> bool {
	return ms >= 0 && ms <= MAX_MS
}

@(private)
leap :: proc "contextless" (y: i64) -> bool {
	return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

@(private)
month_days :: proc "contextless" (y, m: i64) -> i64 {
	switch m {
	case 2:
		return 29 if leap(y) else 28
	case 4, 6, 9, 11:
		return 30
	}
	return 31
}

// Days from 1970-01-01 to January first of year y, for y >= 1970.
@(private)
days_before_year :: proc "contextless" (y: i64) -> i64 {
	leaps :: proc "contextless" (n: i64) -> i64 { return n / 4 - n / 100 + n / 400 }
	return (y - 1970) * 365 + leaps(y - 1) - leaps(1969)
}

@(private)
digits :: proc "contextless" (s: string) -> (i64, bool) {
	n: i64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' { return 0, false }
		n = n * 10 + i64(s[i] - '0')
	}
	return n, true
}

// Exactly the canonical spelling. Invalid calendar days, leap seconds, other
// zones and trailing bytes are refused.
parse_utc :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) != UTC_BYTES || s[4] != '-' || s[7] != '-' || s[10] != 'T' || s[13] != ':' || s[16] != ':' || s[19] != '.' || s[23] != 'Z' {
		return 0, false
	}
	y, a := digits(s[0:4])
	mo, b := digits(s[5:7])
	d, c := digits(s[8:10])
	h, e := digits(s[11:13])
	mi, f := digits(s[14:16])
	sec, g := digits(s[17:19])
	ms, k := digits(s[20:23])
	if !(a && b && c && e && f && g && k) { return 0, false }
	if y < 1970 || mo < 1 || mo > 12 || d < 1 || d > month_days(y, mo) || h > 23 || mi > 59 || sec > 59 { return 0, false }
	days := days_before_year(y) + d - 1
	for m in i64(1) ..< mo { days += month_days(y, m) }
	return days * DAY_MS + ((h * 60 + mi) * 60 + sec) * 1000 + ms, true
}

format_utc :: proc "contextless" (ms: i64, out: ^[UTC_BYTES]u8) -> bool {
	if !time_valid(ms) { return false }
	days := ms / DAY_MS
	rest := ms % DAY_MS
	y := 1970 + days / 366
	for days_before_year(y + 1) <= days { y += 1 }
	d := days - days_before_year(y)
	m := i64(1)
	for d >= month_days(y, m) {
		d -= month_days(y, m)
		m += 1
	}
	put :: proc "contextless" (dst: ^[UTC_BYTES]u8, at, width: int, value: i64) {
		v := value
		for i := at + width - 1; i >= at; i -= 1 {
			dst[i] = u8('0' + v % 10)
			v /= 10
		}
	}
	put(out, 0, 4, y)
	put(out, 5, 2, m)
	put(out, 8, 2, d + 1)
	put(out, 11, 2, rest / 3_600_000)
	put(out, 14, 2, (rest / MINUTE_MS) % 60)
	put(out, 17, 2, (rest / 1000) % 60)
	put(out, 20, 3, rest % 1000)
	out[4], out[7], out[10], out[13], out[16], out[19], out[23] = '-', '-', 'T', ':', ':', '.', 'Z'
	return true
}

// Supported steps divide one hour, so due instants align to UTC.
step_valid :: proc "contextless" (minutes: u32) -> bool {
	return minutes >= 1 && minutes <= 60 && 60 % minutes == 0
}

@(private)
parse_step :: proc "contextless" (s: string) -> (u32, bool) {
	if len(s) < 1 || len(s) > 2 || s[0] == '0' { return 0, false }
	n, ok := digits(s)
	if !ok || !step_valid(u32(n)) { return 0, false }
	return u32(n), true
}

// `--every 30m`
parse_every :: proc "contextless" (s: string) -> (u32, bool) {
	if len(s) < 2 || s[len(s) - 1] != 'm' { return 0, false }
	return parse_step(s[:len(s) - 1])
}

// `--schedule "*/30 * * * *"`. No other cron expression is supported.
parse_schedule :: proc "contextless" (s: string) -> (u32, bool) {
	PREFIX :: "*/"
	SUFFIX :: " * * * *"
	if len(s) <= len(PREFIX) + len(SUFFIX) || s[:len(PREFIX)] != PREFIX || s[len(s) - len(SUFFIX):] != SUFFIX { return 0, false }
	return parse_step(s[len(PREFIX):len(s) - len(SUFFIX)])
}

// The first due instant strictly after the anchor.
next_due :: proc "contextless" (anchor_ms: i64, step_minutes: u32) -> (i64, bool) {
	if !time_valid(anchor_ms) || !step_valid(step_minutes) { return 0, false }
	period := i64(step_minutes) * MINUTE_MS
	due := (anchor_ms / period + 1) * period
	if due > MAX_MS { return 0, false }
	return due, true
}

Verdict :: enum u8 {
	Ineligible,
	Start,
	Skip,
	Replace,
	Enqueue,
	Full,
}

Counts :: struct {
	active, queued: u32,
}

// What one due instant would do under the override. Counts are inputs and the
// next counts are returned. Nothing is started, cancelled or stored.
overlap :: proc "contextless" (policy: Policy, cap: u32, c: Counts) -> (Verdict, Counts) {
	next := c
	idle := c.active == 0
	switch policy {
	case .None, .Skip:
		if !idle { return .Skip, c }
	case .Cancel_Running:
		if !idle {
			next.active = 1
			return .Replace, next
		}
	case .Queue:
		if !idle {
			limit := cap if cap != 0 else 1
			room := c.queued < limit
			when MUTANT == "inclusive" { room = c.queued <= limit }
			if !room { return .Full, c }
			next.queued += 1
			return .Enqueue, next
		}
	case .Concurrent:
		if cap != 0 && c.active >= cap { return .Skip, c }
	}
	if next.active < max(u32) { next.active += 1 }
	return .Start, next
}

// A simulated finish. It never completes the routine.
finish :: proc "contextless" (c: Counts) -> Counts {
	next := c
	if c.active == 0 { return next }
	if c.queued > 0 {
		next.queued -= 1
	} else {
		next.active -= 1
	}
	return next
}

// Read-only eligibility of one record at one instant. approved means the
// catalog still admits the persisted selection.
project :: proc "contextless" (r: Record, now_ms: i64, approved: bool, c: Counts) -> (Verdict, Counts) {
	if r.deleted || r.status != .Active || !approved || !time_valid(now_ms) { return .Ineligible, c }
	due, ok := next_due(r.anchor_ms, r.step_minutes)
	early := !ok || now_ms < due
	when MUTANT == "early" { early = !ok || now_ms < due - 1 }
	if early { return .Ineligible, c }
	return overlap(r.policy, r.cap, c)
}
