package modelfetch

import "core:mem"
import mc "../modelconfig"
import pm "../profilemodels"

RATE_BYTES :: 37

// length zero means unknown. A known zero carries its original decimal digits.
Rate :: struct {
	bytes: [RATE_BYTES]u8,
	length: int,
}

// Borrows rate.
rate_amount :: proc "contextless" (rate: ^Rate) -> string {
	return string(rate.bytes[:rate.length])
}

@(private)
Rates :: struct {
	input, output: Rate,
}

@(private)
read_rate :: proc(s: ^Scanner) -> Rate {
	rate: Rate
	n, fits := read_string(s, rate.bytes[:])
	if s.bad || !fits || n == 0 {
		fail(s)
		return {}
	}
	whole, fraction: int
	dot := false
	for b in rate.bytes[:n] {
		switch {
		case b == '.' && !dot: dot = true
		case b >= '0' && b <= '9':
			if dot {fraction += 1} else {whole += 1}
		case:
			fail(s)
			return {}
		}
	}
	if whole < 1 || whole > 18 || (whole > 1 && rate.bytes[0] == '0') ||
		fraction > 18 || (dot && fraction == 0) {
		fail(s)
		return {}
	}
	rate.length = n
	return rate
}

// The source contract assigns USD per token. A supplied unit annotation must
// agree with it. Other pricing dimensions are ignored.
@(private)
price_metadata :: proc(s: ^Scanner, key: string) -> bool {
	want: string
	switch key {
	case "currency", "pricing_currency": want = "USD"
	case "unit", "denominator", "pricing_unit", "pricing_denominator": want = "token"
	case: return false
	}
	buf: [8]u8
	n, fits := read_string(s, buf[:])
	if !fits || string(buf[:n]) != want {fail(s)}
	return true
}

@(private)
read_rates :: proc(s: ^Scanner) -> Rates {
	rates: Rates
	if !enter(s, '{') {return {}}
	first := true
	key: [64]u8
	for {
		k, more := next_member(s, &first, key[:])
		if !more {return rates}
		switch k {
		case "prompt": rates.input = read_rate(s)
		case "completion": rates.output = read_rate(s)
		case:
			if !price_metadata(s, k) {skip_value(s)}
		}
		if s.bad {return {}}
	}
}

@(private)
pricing_id :: proc(s: ^Scanner, id_buf: []u8) -> (id: string, why: Reason) {
	if !enter(s, '{') {return "", .Malformed}
	first := true
	key: [64]u8
	for {
		k, more := next_member(s, &first, key[:])
		if !more {break}
		if k == "id" {
			n, fits := read_string(s, id_buf)
			if s.bad {return "", .Malformed}
			if !fits || !pm.valid(string(id_buf[:n]), .Open) {return "", .Bad_Model}
			id = string(id_buf[:n])
		} else {
			skip_value(s)
		}
		if s.bad {return "", .Malformed}
	}
	if s.bad || id == "" {return "", .Malformed}
	return id, .None
}

@(private)
selected_rates :: proc(row: []u8) -> (Rates, Reason) {
	s := Scanner{data = row}
	if !enter(&s, '{') {return {}, .Malformed}
	rates: Rates
	key: [64]u8
	first := true
	for {
		k, more := next_member(&s, &first, key[:])
		if !more {break}
		if k == "pricing" {
			rates = read_rates(&s)
		} else if k == "id" || !price_metadata(&s, k) {
			skip_value(&s)
		}
		if s.bad {return {}, .Malformed}
	}
	return rates, .None
}

@(private)
pricing_data :: proc(s: ^Scanner, wanted: string, a: mem.Allocator) -> (rates: Rates, why: Reason) {
	if !enter(s, '[') {return {}, .Malformed}
	ids, alloc_error := make([][pm.MAX_BYTES]u8, mc.MAX_MODELS, a)
	if alloc_error != nil {return {}, .Memory}
	defer delete(ids, a)
	seen := make(map[string]bool, a)
	defer delete(seen)
	first, found := true, false
	count := 0
	for next_element(s, &first) {
		if count >= mc.MAX_MODELS {return {}, .Too_Many}
		start := s.pos
		id, reason := pricing_id(s, ids[count][:])
		if reason != .None {return {}, reason}
		if id in seen {return {}, .Malformed}
		if _, err := map_insert(&seen, id, true); err != nil {return {}, .Memory}
		count += 1
		if id == wanted {
			found = true
			rates, why = selected_rates(s.data[start:s.pos])
			if why != .None {return {}, why}
		}
	}
	if s.bad {return {}, .Malformed}
	if !found {return {}, .Unavailable}
	return rates, .None
}

@(private)
pricing_links :: proc(s: ^Scanner) -> (partial: bool) {
	if !enter(s, '{') {return false}
	key: [64]u8
	first := true
	for {
		k, more := next_member(s, &first, key[:])
		if !more {return}
		if k == "next" {partial = peek_kind(s) != .Null}
		skip_value(s)
		if s.bad {return}
	}
}

@(private)
decode_pricing :: proc(body: []u8, model: string, a: mem.Allocator) -> (Rates, Reason) {
	if len(body) == 0 {return {}, .Malformed}
	if len(body) > BODY_CAP {return {}, .Too_Large}
	keys, err := make([]u8, len(body), a)
	if err != nil {return {}, .Memory}
	defer delete(keys, a)
	check := Scanner{data = body}
	// The shortest member is "":0, before separators. Map growth is
	// checked, with at most this many entries across the document.
	scratch := Strict_Scan{keys = keys, members_left = len(body) / 4, allocator = a}
	if why := strict_value(&check, &scratch); why != .None {return {}, why}
	if !at_end(&check) {return {}, .Malformed}

	s := Scanner{data = body}
	if !enter(&s, '{') {return {}, .Malformed}
	key: [64]u8
	first, got_data, partial := true, false, false
	why: Reason
	rates: Rates
	for {
		k, more := next_member(&s, &first, key[:])
		if !more {break}
		switch k {
		case "data":
			got_data = true
			rates, why = pricing_data(&s, model, a)
			if why != .None && why != .Unavailable {return {}, why}
		case "has_more": partial = bool_value(&s) || partial
		case "links": partial = pricing_links(&s) || partial
		case:
			if !price_metadata(&s, k) {skip_value(&s)}
		}
		if s.bad {return {}, .Malformed}
	}
	if !got_data || !at_end(&s) {return {}, .Malformed}
	if partial {return {}, .Partial}
	return rates, why
}
