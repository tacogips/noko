package datastep

// Exact decimal reading of a JSON number spelling: value = sign * D * 10^exp,
// where D is the count significant digits after the first leading zeros.
@(private)
Decimal :: struct {
	neg:                     bool,
	mantissa:                string, // digits with at most one '.'
	dot, first, count, exp:  int,    // zero has count == 0
}

@(private)
MAX_EXPONENT :: 400

// The spelling already follows the JSON grammar. ok is false when the exponent
// of the normal form is outside +-400.
@(private)
decimal_of :: proc "contextless" (s: string) -> (d: Decimal, ok: bool) {
	i := 0
	if len(s) > 0 && s[0] == '-' {d.neg, i = true, 1}
	end := i
	d.dot = -1
	for end < len(s) && s[end] != 'e' && s[end] != 'E' {
		if s[end] == '.' {d.dot = end-i}
		end += 1
	}
	d.mantissa = s[i:end]
	if d.dot < 0 {d.dot = len(d.mantissa)}
	written := 0
	if end < len(s) {
		k := end+1
		sign := 1
		if k < len(s) && (s[k] == '+' || s[k] == '-') {
			if s[k] == '-' {sign = -1}
			k += 1
		}
		for ; k < len(s); k += 1 {written = min(written*10 + int(s[k]-'0'), 1_000_000_000)}
		written *= sign
	}
	total := len(d.mantissa) - (1 if d.dot < len(d.mantissa) else 0)
	for d.first < total && digit_at(d, d.first) == '0' {d.first += 1}
	if d.first == total {return {}, true}
	trailing := 0
	for digit_at(d, total-1-trailing) == '0' {trailing += 1}
	d.count = total - d.first - trailing
	fraction := 0 if d.dot == len(d.mantissa) else len(d.mantissa)-d.dot-1
	d.exp = written - fraction + trailing
	if d.exp > MAX_EXPONENT || d.exp < -MAX_EXPONENT {return {}, false}
	return d, true
}

@(private)
digit_at :: proc "contextless" (d: Decimal, i: int) -> u8 {
	return d.mantissa[i if i < d.dot else i+1]
}

// -1, 0 or 1. Exact; -0 equals 0.
@(private)
decimal_cmp :: proc "contextless" (a, b: Decimal) -> int {
	sa := 0 if a.count == 0 else (-1 if a.neg else 1)
	sb := 0 if b.count == 0 else (-1 if b.neg else 1)
	if sa != sb {return -1 if sa < sb else 1}
	if sa == 0 {return 0}
	ma, mb := a.count+a.exp, b.count+b.exp
	if ma != mb {return -sa if ma < mb else sa}
	for i in 0 ..< max(a.count, b.count) {
		x := digit_at(a, a.first+i) if i < a.count else u8('0')
		y := digit_at(b, b.first+i) if i < b.count else u8('0')
		if x != y {return -sa if x < y else sa}
	}
	return 0
}

// An integer value within i64, so 1.0 and 1e2 are integers and 1.5 is not.
@(private)
decimal_int :: proc "contextless" (d: Decimal) -> (i64, bool) {
	if d.count == 0 {return 0, true}
	if d.exp < 0 || d.count+d.exp > 19 {return 0, false}
	// 19 decimal digits fit u64.
	n: u64
	for i in 0 ..< d.count+d.exp {
		n = n*10 + (u64(digit_at(d, d.first+i)-'0') if i < d.count else 0)
	}
	if d.neg {
		if n > u64(max(i64))+1 {return 0, false}
		return i64(-i128(n)), true
	}
	if n > u64(max(i64)) {return 0, false}
	return i64(n), true
}

// The integer value of a number value, or false for any other value.
@(private)
value_int :: proc "contextless" (v: ^Value) -> (i64, bool) {
	if v.kind != .Number {return 0, false}
	d, ok := decimal_of(v.text)
	if !ok {return 0, false}
	return decimal_int(d)
}

// An unsigned integer spelled without sign, fraction or exponent.
@(private)
plain_uint :: proc "contextless" (v: ^Value) -> (int, bool) {
	if v.kind != .Number {return 0, false}
	for i in 0 ..< len(v.text) {
		if v.text[i] < '0' || v.text[i] > '9' {return 0, false}
	}
	n, ok := value_int(v)
	if !ok || n > i64(max(int)) {return 0, false}
	return int(n), true
}
