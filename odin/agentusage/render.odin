package agentusage

// render formats one sealed successful row into dst. No partial writes:
// on Short_Buffer dst is unchanged. Result borrows dst until reused.

@(private)
append_str :: proc(buf: ^[512]u8, n: ^int, s: string) {
	for i in 0 ..< len(s) {
		buf[n^] = s[i]
		n^ += 1
	}
}

@(private)
append_u128 :: proc(buf: ^[512]u8, n: ^int, v: u128) {
	if v == 0 {
		buf[n^] = '0'
		n^ += 1
		return
	}
	digits: [40]u8
	c: int
	x := v
	for x > 0 {
		digits[c] = u8('0' + x % 10)
		c += 1
		x /= 10
	}
	for c > 0 {
		c -= 1
		buf[n^] = digits[c]
		n^ += 1
	}
}

@(private)
append_u64 :: proc(buf: ^[512]u8, n: ^int, v: u64) {
	append_u128(buf, n, u128(v))
}

// Additive field text: decimal sum when complete in every interval, else '?'.
@(private)
append_add_field :: proc(buf: ^[512]u8, n: ^int, row: Row, f: Add_Field) {
	if row_field_complete(row, f) {
		append_u128(buf, n, row.sums[int(f)])
	} else {
		buf[n^] = '?'
		n^ += 1
	}
}

@(private)
append_cost :: proc(buf: ^[512]u8, n: ^int, row: Row) {
	if !row_field_complete(row, .Cost) {
		buf[n^] = '?'
		n^ += 1
		return
	}
	nano := row.sums[int(Add_Field.Cost)]
	append_u128(buf, n, nano / NANO_SCALE)
	buf[n^] = '.'
	n^ += 1
	frac := u64(nano % NANO_SCALE)
	// exactly nine fractional digits
	div: u64 = 100000000
	for div > 0 {
		buf[n^] = u8('0' + (frac / div) % 10)
		n^ += 1
		div /= 10
	}
}

render :: proc(dst: []u8, l: ^Ledger, serial: u32) -> (string, Status) {
	if !ledger_ready(l) || !serial_ok(serial) {
		return "", .Invalid_Argument
	}
	row, st := read(l, serial)
	if st != .Applied {
		return "", st
	}
	if row.disposition != .Success {
		return "", .Unpublished
	}
	buf: [512]u8
	n: int
	append_str(&buf, &n, "noko: ")
	append_str(&buf, &n, "claude" if row.key.provider == .Claude_Code else "codex")
	append_str(&buf, &n, " usage serial=")
	append_u64(&buf, &n, u64(row.key.serial))
	append_str(&buf, &n, " input=")
	append_add_field(&buf, &n, row, .Input)
	append_str(&buf, &n, " output=")
	append_add_field(&buf, &n, row, .Output)
	append_str(&buf, &n, " cached=")
	append_add_field(&buf, &n, row, .Cached_Input)
	append_str(&buf, &n, " total=")
	append_add_field(&buf, &n, row, .Total)
	append_str(&buf, &n, " reasoning=")
	append_add_field(&buf, &n, row, .Reasoning_Output)
	append_str(&buf, &n, " window=")
	if .Context_Window in row.gauge_present {
		append_u64(&buf, &n, row.context_window)
	} else {
		buf[n] = '?'
		n += 1
	}
	append_str(&buf, &n, " cost_usd=")
	append_cost(&buf, &n, row)
	if n > len(dst) {
		return "", .Short_Buffer
	}
	copy(dst, buf[:n])
	return string(dst[:n]), .Applied
}
