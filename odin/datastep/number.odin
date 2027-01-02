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

// Bytes of a spelling read after one charge.
@(private)
SCAN_CHUNK :: 64

// The bytes of one reading or comparison, charged before they are read.
@(private)
Scan :: struct {
	w:       ^Work, // nil: a pure caller, nothing is charged; lifetime: the caller's evaluation
	residue: int,   // charged bytes that have not filled a tick
}

@(private)
scan_charge :: proc(s: ^Scan, n: int) -> Reason {
	if s.w == nil {return .None}
	s.residue += n
	ticks := s.residue/64
	s.residue %= 64
	return tick(s.w, ticks)
}

// The spelling already follows the JSON grammar. ok is false when the exponent
// of the normal form is outside +-400. r is Limit or Cancelled, and only with a
// Work: every pass over the spelling is charged and polled as it advances.
@(private)
decimal_scan :: proc(w: ^Work, s: string) -> (d: Decimal, ok: bool, r: Reason) {
	meter := Scan{w = w}
	if w != nil {tick(w) or_return}
	i := 0
	if len(s) > 0 && s[0] == '-' {d.neg, i = true, 1}
	end := i
	d.dot = -1
	mantissa: for end < len(s) {
		limit := min(end+SCAN_CHUNK, len(s))
		scan_charge(&meter, limit-end) or_return
		for ; end < limit; end += 1 {
			if s[end] == 'e' || s[end] == 'E' {break mantissa}
			if s[end] == '.' {d.dot = end-i}
		}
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
		for k < len(s) {
			limit := min(k+SCAN_CHUNK, len(s))
			scan_charge(&meter, limit-k) or_return
			for ; k < limit; k += 1 {written = min(written*10 + int(s[k]-'0'), 1_000_000_000)}
		}
		written *= sign
	}
	total := len(d.mantissa) - (1 if d.dot < len(d.mantissa) else 0)
	for d.first < total {
		limit := min(d.first+SCAN_CHUNK, total)
		scan_charge(&meter, limit-d.first) or_return
		for d.first < limit && digit_at(d, d.first) == '0' {d.first += 1}
		if d.first < limit {break}
	}
	if d.first == total {return {}, true, .None}
	// The digit at d.first is not zero, so this ends before it.
	trailing := 0
	for {
		limit := min(trailing+SCAN_CHUNK, total)
		scan_charge(&meter, limit-trailing) or_return
		for trailing < limit && digit_at(d, total-1-trailing) == '0' {trailing += 1}
		if trailing < limit {break}
	}
	d.count = total - d.first - trailing
	fraction := 0 if d.dot == len(d.mantissa) else len(d.mantissa)-d.dot-1
	d.exp = written - fraction + trailing
	if d.exp > MAX_EXPONENT || d.exp < -MAX_EXPONENT {return {}, false, .None}
	return d, true, .None
}

// decimal_scan for a caller without a budget.
@(private)
decimal_of :: proc(s: string) -> (Decimal, bool) {
	d, ok, _ := decimal_scan(nil, s)
	return d, ok
}

@(private)
digit_at :: proc "contextless" (d: Decimal, i: int) -> u8 {
	return d.mantissa[i if i < d.dot else i+1]
}

// -1, 0 or 1. Exact; -0 equals 0. The digits of both sides are charged and
// polled as they are compared.
@(private)
decimal_compare :: proc(w: ^Work, a, b: Decimal) -> (order: int, r: Reason) {
	if w != nil {tick(w) or_return}
	sa := 0 if a.count == 0 else (-1 if a.neg else 1)
	sb := 0 if b.count == 0 else (-1 if b.neg else 1)
	if sa != sb {return -1 if sa < sb else 1, .None}
	if sa == 0 {return 0, .None}
	ma, mb := a.count+a.exp, b.count+b.exp
	if ma != mb {return -sa if ma < mb else sa, .None}
	meter := Scan{w = w}
	digits := max(a.count, b.count)
	for i := 0; i < digits; {
		// Two bytes are read for each position.
		limit := min(i+SCAN_CHUNK/2, digits)
		scan_charge(&meter, 2*(limit-i)) or_return
		for ; i < limit; i += 1 {
			x := digit_at(a, a.first+i) if i < a.count else u8('0')
			y := digit_at(b, b.first+i) if i < b.count else u8('0')
			if x != y {return -sa if x < y else sa, .None}
		}
	}
	return 0, .None
}

// decimal_compare for a caller without a budget.
@(private)
decimal_cmp :: proc(a, b: Decimal) -> int {
	order, _ := decimal_compare(nil, a, b)
	return order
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
value_int :: proc (v: ^Value) -> (i64, bool) {
	if v.kind != .Number {return 0, false}
	d, ok := decimal_of(v.text)
	if !ok {return 0, false}
	return decimal_int(d)
}

// An unsigned integer spelled without sign, fraction or exponent.
@(private)
plain_uint :: proc (v: ^Value) -> (int, bool) {
	if v.kind != .Number {return 0, false}
	for i in 0 ..< len(v.text) {
		if v.text[i] < '0' || v.text[i] > '9' {return 0, false}
	}
	n, ok := value_int(v)
	if !ok || n > i64(max(int)) {return 0, false}
	return int(n), true
}
