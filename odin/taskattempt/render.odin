package taskattempt

RFC3339_BYTES :: 24
// 9999-12-31T23:59:59.999Z
MAX_RENDER_MS :: u64(253402300799999)

// UTC with milliseconds, written into the caller's buffer.
rfc3339 :: proc(ms: u64, out: ^[RFC3339_BYTES]u8) -> (string, bool) {
	if ms > MAX_RENDER_MS {return "", false}
	seconds := ms / 1000
	days := seconds / 86400
	rest := seconds % 86400
	// Civil date from days since 1970-01-01 in the proleptic Gregorian calendar.
	z := days + 719468
	era := z / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	month := mp + 3 if mp < 10 else mp - 9
	year := yoe + era * 400 + (1 if month <= 2 else 0)
	put :: proc(out: ^[RFC3339_BYTES]u8, at, width: int, v: u64) {
		x := v
		for i := width - 1; i >= 0; i -= 1 {
			out[at + i] = u8('0' + x % 10)
			x /= 10
		}
	}
	put(out, 0, 4, year)
	out[4] = '-'
	put(out, 5, 2, month)
	out[7] = '-'
	put(out, 8, 2, day)
	out[10] = 'T'
	put(out, 11, 2, rest / 3600)
	out[13] = ':'
	put(out, 14, 2, rest % 3600 / 60)
	out[16] = ':'
	put(out, 17, 2, rest % 60)
	out[19] = '.'
	put(out, 20, 3, ms % 1000)
	out[23] = 'Z'
	return string(out[:]), true
}
