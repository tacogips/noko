package agentusage

// Every usage line is staged in one bounded writer and copied only when it
// fits. On Short_Buffer dst is unchanged. Results borrow dst until reused.

MAX_LINE :: 512
WORKFLOW_PREFIX :: "noko: workflow usage attempts="

@(private)
Writer :: struct {
	buf:  [MAX_LINE]u8,
	n:    int,
	full: bool,
}

@(private)
put_str :: proc(w: ^Writer, s: string) {
	if w.full || len(s) > MAX_LINE - w.n {
		w.full = true
		return
	}
	copy(w.buf[w.n:], s)
	w.n += len(s)
}

@(private)
put_u128 :: proc(w: ^Writer, v: u128, min_digits := 1) {
	digits: [40]u8
	at := len(digits)
	x := v
	for x > 0 || len(digits) - at < min_digits {
		at -= 1
		digits[at] = u8('0' + x % 10)
		x /= 10
	}
	put_str(w, string(digits[at:]))
}

// name then the decimal value, or "?" when unknown.
@(private)
put_count :: proc(w: ^Writer, name: string, v: Value) {
	put_str(w, name)
	if v.known {
		put_u128(w, v.sum)
	} else {
		put_str(w, "?")
	}
}

@(private)
put_counts :: proc(w: ^Writer, values: [ADD_COUNT]Value) {
	put_count(w, " input=", values[int(Add_Field.Input)])
	put_count(w, " output=", values[int(Add_Field.Output)])
	put_count(w, " cached=", values[int(Add_Field.Cached_Input)])
	put_count(w, " total=", values[int(Add_Field.Total)])
	put_count(w, " reasoning=", values[int(Add_Field.Reasoning_Output)])
}

// Nanodollars as decimal dollars with exactly nine fractional digits.
@(private)
put_cost :: proc(w: ^Writer, v: Value) {
	put_str(w, " cost_usd=")
	if !v.known {
		put_str(w, "?")
		return
	}
	put_u128(w, v.sum / NANO_SCALE)
	put_str(w, ".")
	put_u128(w, v.sum % NANO_SCALE, 9)
}

@(private)
commit :: proc(w: ^Writer, dst: []u8) -> (string, Status) {
	if w.full || w.n > len(dst) {
		return "", .Short_Buffer
	}
	copy(dst, w.buf[:w.n])
	return string(dst[:w.n]), .Applied
}

@(private)
render_row :: proc(dst: []u8, row: Row) -> (string, Status) {
	d, ok := describe(row.key.provider)
	if !ok {
		return "", .Invalid_Key
	}
	values: [ADD_COUNT]Value
	for f in Add_Field {
		if row_field_complete(row, f) {
			values[int(f)] = {known = true, sum = row.sums[int(f)]}
		}
	}
	w: Writer
	put_str(&w, "noko: ")
	put_str(&w, d.label)
	put_str(&w, " usage")
	if d.style == .Serial {
		put_count(&w, " serial=", {known = true, sum = u128(row.key.serial)})
	}
	put_counts(&w, values)
	if d.style == .Standalone {
		put_count(&w, " context_used=", {known = .Context_Used in row.gauge_present, sum = u128(row.context_used)})
	}
	put_count(&w, " window=", {known = .Context_Window in row.gauge_present, sum = u128(row.context_window)})
	put_cost(&w, values[int(Add_Field.Cost)])
	return commit(&w, dst)
}

// One sealed successful ledger row.
render :: proc(dst: []u8, l: ^Ledger, serial: u32) -> (string, Status) {
	row, st := read(l, serial)
	if st != .Applied {
		return "", st
	}
	if row.disposition != .Success {
		return "", .Unpublished
	}
	return render_row(dst, row)
}

// Formatting of one canonical sample as serial one. It grants no publication
// authority. Consumers publish through `render`.
render_sample :: proc(dst: []u8, provider: Provider, s: Sample) -> (string, Status) {
	row := Row {
		key = {provider = provider, serial = 1},
		epoch = 1,
		gauge_present = s.present & {.Context_Used, .Context_Window},
		context_used = s.context_used,
		context_window = s.context_window,
	}
	for f in Add_Field {
		if v, present := add_value(s, f); present {
			row.sums[int(f)] = u128(v)
			row.known[int(f)] = 1
		}
	}
	return render_row(dst, row)
}

// One LF terminated workflow totals line. Gauges are never aggregated.
render_totals :: proc(dst: []u8, attempts: u32, values: [ADD_COUNT]Value) -> (string, Status) {
	w: Writer
	put_str(&w, WORKFLOW_PREFIX)
	put_u128(&w, u128(attempts))
	put_counts(&w, values)
	put_cost(&w, values[int(Add_Field.Cost)])
	put_str(&w, "\n")
	return commit(&w, dst)
}
