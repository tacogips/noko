package taskcommand

// Exact base-10 numbers for schema comparisons. No value is rounded.

import "core:mem"

// Larger literals are not judged.
@(private)
DECIMAL_LIMIT :: 4096

// digits hold 0..9 without leading or trailing zeros. Zero has no digits.
@(private)
Decimal :: struct {
	negative: bool,
	digits:   []u8,
	exponent: i64,
}

// text must be one JSON number literal.
@(private)
decimal_of :: proc(text: string, allocator: mem.Allocator) -> (out: Decimal, ok: bool) {
	if len(text) == 0 || len(text) > DECIMAL_LIMIT {return}
	digits := make([dynamic]u8, allocator)
	at := 0
	negative := text[0] == '-'
	if negative {at = 1}
	fraction := i64(0)
	point := false
	for ; at < len(text); at += 1 {
		c := text[at]
		if c == '.' {
			point = true
		} else if c >= '0' && c <= '9' {
			if point {fraction += 1}
			if len(digits) > 0 || c != '0' {append(&digits, c - '0')}
		} else {
			break
		}
	}
	exponent := i64(0)
	if at < len(text) {
		at += 1 // e or E
		sign := i64(1)
		if at < len(text) && (text[at] == '+' || text[at] == '-') {
			if text[at] == '-' {sign = -1}
			at += 1
		}
		for ; at < len(text); at += 1 {
			exponent = exponent * 10 + i64(text[at] - '0')
			if exponent > DECIMAL_LIMIT {return}
		}
		exponent *= sign
	}
	exponent -= fraction
	n := len(digits)
	for n > 0 && digits[n - 1] == 0 {
		n -= 1
		exponent += 1
	}
	if n == 0 {return {}, true}
	return {negative = negative, digits = digits[:n], exponent = exponent}, true
}

@(private)
decimal_integral :: proc(d: Decimal) -> bool {
	return d.exponent >= 0
}

@(private)
decimal_compare :: proc(a, b: Decimal) -> int {
	sign :: proc(d: Decimal) -> int {
		return 0 if len(d.digits) == 0 else -1 if d.negative else 1
	}
	left, right := sign(a), sign(b)
	if left != right {return -1 if left < right else 1}
	if left == 0 {return 0}
	wide_a, wide_b := i64(len(a.digits)) + a.exponent, i64(len(b.digits)) + b.exponent
	if wide_a != wide_b {return -left if wide_a < wide_b else left}
	for i in 0 ..< max(len(a.digits), len(b.digits)) {
		x := a.digits[i] if i < len(a.digits) else 0
		y := b.digits[i] if i < len(b.digits) else 0
		if x != y {return -left if x < y else left}
	}
	return 0
}

// Whether a is an integer multiple of the nonzero b, by long division.
@(private)
decimal_multiple :: proc(a, b: Decimal, allocator: mem.Allocator) -> (multiple, ok: bool) {
	if len(a.digits) == 0 {return true, true}
	scale := a.exponent - b.exponent
	if len(b.digits) == 0 || abs(scale) > DECIMAL_LIMIT {return false, false}
	denominator := make([]u8, len(b.digits) + int(max(-scale, 0)), allocator)
	copy(denominator, b.digits)
	remainder := make([dynamic]u8, allocator)
	for i in 0 ..< len(a.digits) + int(max(scale, 0)) {
		digit := a.digits[i] if i < len(a.digits) else 0
		if len(remainder) > 0 || digit != 0 {append(&remainder, digit)}
		for digits_not_below(remainder[:], denominator) {
			borrow := 0
			for offset in 0 ..< len(remainder) {
				at := len(remainder) - 1 - offset
				take := int(denominator[len(denominator) - 1 - offset]) if offset < len(denominator) else 0
				value := int(remainder[at]) - take - borrow
				borrow = 1 if value < 0 else 0
				remainder[at] = u8(value + 10 * borrow)
			}
			for len(remainder) > 0 && remainder[0] == 0 {ordered_remove(&remainder, 0)}
		}
	}
	return len(remainder) == 0, true
}

// Both sides have no leading zero.
@(private = "file")
digits_not_below :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) {return len(a) > len(b)}
	for digit, i in a {
		if digit != b[i] {return digit > b[i]}
	}
	return true
}
