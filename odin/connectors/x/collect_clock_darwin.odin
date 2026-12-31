package x

import "core:crypto/hash"
import "core:mem"
import "core:strconv"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"
import tr "../../taskreconcile"
import soc "../soceffects"

@(private)
collect_zone :: proc(zone: string) -> cf.TimeZoneRef {
	if len(zone) == 0 || len(zone) > 128 {return nil}
	name := zone
	prefix := strings.has_prefix(name, "GMT") || strings.has_prefix(name, "UTC")
	if prefix && len(name) > 3 && (name[3] == '+' || name[3] == '-') {
		sign := -1 if name[3] == '-' else 1
		offset := name[4:]
		hour, separator, minute := strings.partition(offset, ":")
		if separator == "" && len(offset) == 4 {hour, minute = offset[:2], offset[2:]}
		if len(hour) < 1 || len(hour) > 2 || len(minute) > 2 ||
		   (separator != "" && len(minute) != 2) {return nil}
		h, h_ok := strconv.parse_uint(hour)
		m, m_ok := strconv.parse_uint(minute)
		if !h_ok || h > 18 || (minute != "" && (!m_ok || m >= 60)) || h*60+m > 1080 {return nil}
		for c in transmute([]u8)hour {if c < '0' || c > '9' {return nil}}
		for c in transmute([]u8)minute {if c < '0' || c > '9' {return nil}}
		return cf.TimeZoneCreateWithTimeIntervalFromGMT(nil, f64(sign*int(h*3600+m*60)))
	}
	switch name {
	case "ART": name = "Africa/Cairo"
	case "AST": name = "America/Anchorage"
	case "BST": name = "Asia/Dhaka"
	case "CAT": name = "Africa/Harare"
	case "CST": name = "America/Chicago"
	case "EAT": name = "Africa/Addis_Ababa"
	case "IST": name = "Asia/Kolkata"
	case "JST": name = "Asia/Tokyo"
	case "NST": name = "Pacific/Auckland"
	case "PST": name = "America/Los_Angeles"
	}
	value := cf.StringCreateWithBytes(nil, raw_data(name), cf.Index(len(name)), cf.StringEncoding(cf.StringBuiltInEncodings.UTF8), false)
	if value == nil {return nil}
	defer cf.Release(cf.TypeRef(value))
	return cf.TimeZoneCreateWithName(nil, value, false)
}

@(private)
collect_day :: proc(t: tr.Instant, zone: cf.TimeZoneRef) -> i64 {
	seconds := t.seconds + i64(cf.TimeZoneGetSecondsFromGMT(zone, f64(t.seconds - 978307200)))
	day := seconds / 86400
	return day - 1 if seconds % 86400 < 0 else day
}

@(private)
collect_time_text :: proc(t: tr.Instant, a: mem.Allocator, millis: bool = false) -> (string, bool) {
	if t.seconds < -62167219200 || t.seconds >= 253402300800 {return "", false}
	bytes: [tr.TIMESTAMP_BYTES]u8
	text := tr.format_rfc3339(t, .Millis if millis else .Auto, &bytes)
	cloned, err := strings.clone(text, a)
	return cloned, err == nil
}

@(private)
collect_hash :: proc(raw: string) -> soc.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	hash.update(&h, transmute([]u8)raw)
	return finish(&h)
}

@(private)
collect_hash_text :: proc(raw: string, a: mem.Allocator, length: int = 64) -> (string, bool) {
	encoded: [64]u8
	digest_hex(collect_hash(raw), &encoded)
	cloned, err := strings.clone(string(encoded[:length]), a)
	return cloned, err == nil
}

// The only conversion to f64 happens after the eight-byte integer has been
// assembled. A rounded value of 1 is capped at the preceding f64.
collect_draw :: proc(handle, end: string, a: mem.Allocator) -> (f64, bool) {
	date, date_ok := collect_date(end)
	if !date_ok {return 0, false}
	lower, lower_ok := collect_lower(handle, a)
	if !lower_ok {return 0, false}
	canonical, canonical_ok := collect_time_text({seconds = date.instant.seconds}, a)
	if !canonical_ok {return 0, false}
	message, err := strings.concatenate({lower, "\n", canonical}, a)
	if err != nil {return 0, false}
	digest := collect_hash(message)
	prefix: u64
	for byte in digest[:8] {prefix = (prefix << 8) | u64(byte)}
	return min(f64(prefix) / 18446744073709551616.0, 0.9999999999999999), true
}
