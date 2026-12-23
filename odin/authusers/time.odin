package authusers

// RFC 3339 UTC text for Unix nanoseconds, in the years an i64 can hold.

import "core:strings"

MIN_YEAR :: 1678
MAX_YEAR :: 2261

@(private)
NS_PER_SECOND :: i64(1_000_000_000)

// Days since 1970-01-01 of a proleptic Gregorian date.
@(private)
days_from_civil :: proc "contextless" (year, month, day: i64) -> i64 {
	y := year - (1 if month <= 2 else 0)
	era := y / 400
	year_of_era := y - era * 400
	month_from_march := month - 3 if month > 2 else month + 9
	day_of_year := (153 * month_from_march + 2) / 5 + day - 1
	day_of_era := year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
	return era * 146097 + day_of_era - 719468
}

@(private)
civil_from_days :: proc "contextless" (days: i64) -> (year, month, day: i64) {
	z := days + 719468
	era := z / 146097
	day_of_era := z - era * 146097
	year_of_era := (day_of_era - day_of_era / 1460 + day_of_era / 36524 - day_of_era / 146096) / 365
	day_of_year := day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100)
	month_from_march := (5 * day_of_year + 2) / 153
	day = day_of_year - (153 * month_from_march + 2) / 5 + 1
	month = month_from_march + 3 if month_from_march < 10 else month_from_march - 9
	year = year_of_era + era * 400 + (1 if month <= 2 else 0)
	return
}

@(private)
write_padded :: proc(b: ^strings.Builder, value: i64, width: int) {
	digits: [20]u8
	rest := value
	for i := width - 1; i >= 0; i -= 1 {
		digits[i] = u8('0' + rest % 10)
		rest /= 10
	}
	strings.write_string(b, string(digits[:width]))
}

// Fractions use 0, 3, 6 or 9 digits. `zone` is "Z" or "+00:00".
write_time :: proc(b: ^strings.Builder, ns: i64, zone: string) {
	seconds := ns / NS_PER_SECOND
	fraction := ns % NS_PER_SECOND
	if fraction < 0 {
		seconds -= 1
		fraction += NS_PER_SECOND
	}
	days := seconds / 86400
	of_day := seconds % 86400
	if of_day < 0 {
		days -= 1
		of_day += 86400
	}
	year, month, day := civil_from_days(days)
	write_padded(b, year, 4)
	strings.write_byte(b, '-')
	write_padded(b, month, 2)
	strings.write_byte(b, '-')
	write_padded(b, day, 2)
	strings.write_byte(b, 'T')
	write_padded(b, of_day / 3600, 2)
	strings.write_byte(b, ':')
	write_padded(b, of_day / 60 % 60, 2)
	strings.write_byte(b, ':')
	write_padded(b, of_day % 60, 2)
	if fraction != 0 {
		strings.write_byte(b, '.')
		if fraction % 1_000_000 == 0 {
			write_padded(b, fraction / 1_000_000, 3)
		} else if fraction % 1_000 == 0 {
			write_padded(b, fraction / 1_000, 6)
		} else {
			write_padded(b, fraction, 9)
		}
	}
	strings.write_string(b, zone)
}

@(private)
read_digits :: proc(text: string, at, width: int) -> (value: i64, ok: bool) {
	for i in at ..< at + width {
		if text[i] < '0' || text[i] > '9' {return 0, false}
		value = value * 10 + i64(text[i] - '0')
	}
	return value, true
}

parse_time :: proc(text: string) -> (ns: i64, ok: bool) {
	if len(text) < 20 || len(text) > 35 {return 0, false}
	if text[4] != '-' || text[7] != '-' || text[10] != 'T' || text[13] != ':' || text[16] != ':' {return 0, false}
	year := read_digits(text, 0, 4) or_return
	month := read_digits(text, 5, 2) or_return
	day := read_digits(text, 8, 2) or_return
	hour := read_digits(text, 11, 2) or_return
	minute := read_digits(text, 14, 2) or_return
	second := read_digits(text, 17, 2) or_return
	if year < MIN_YEAR || year > MAX_YEAR || month < 1 || month > 12 || day < 1 {return 0, false}
	if hour > 23 || minute > 59 || second > 59 {return 0, false}
	days := days_from_civil(year, month, day)
	back_year, back_month, back_day := civil_from_days(days)
	if back_year != year || back_month != month || back_day != day {return 0, false}
	at := 19
	fraction: i64
	if text[at] == '.' {
		at += 1
		count := 0
		for at < len(text) && text[at] >= '0' && text[at] <= '9' && count < 9 {
			fraction = fraction * 10 + i64(text[at] - '0')
			at += 1
			count += 1
		}
		if count == 0 {return 0, false}
		for ; count < 9; count += 1 {fraction *= 10}
	}
	if zone := text[at:]; zone != "Z" && zone != "+00:00" {return 0, false}
	return (days * 86400 + hour * 3600 + minute * 60 + second) * NS_PER_SECOND + fraction, true
}
