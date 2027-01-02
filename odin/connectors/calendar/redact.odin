// Finds the access token in text, written literally or with any of its bytes as
// %XX. A '%' can be read both ways, so the states of all readings are kept.
//
// Cost for B bytes and a token of T bytes, with W = ceil(T / 64): at most 2 B
// comparisons up to the first '%' (Knuth-Morris-Pratt), and at most B W word
// steps from there. An occurrence found after a '%' adds at most 5 T W word steps
// for its start and 3 T W + W for its end. Occurrences do not overlap and have at
// least T bytes, so the whole is O(B W) and there is no work budget to run out of.
package connector_calendar

import "core:mem"

// lifetime: token is borrowed and outlives the matcher. The tables are derived
// from the secret, so matcher_destroy overwrites them.
@(private)
Matcher :: struct {
	token:     string,
	words:     int,
	border:    []int, // the longest proper border of token[:i + 1]
	mask:      []u64, // row c, word k / 64: bit k % 64 is set when token[k] == c
	rows:      []u64, // four rows of states, for positions p to p + 3
	steps:     int, // comparisons and word steps done by matcher_find
	allocator: mem.Allocator,
}

// Every allocation is made here, so matcher_find cannot fail. An empty token
// makes a matcher that finds nothing. m is zero before and after a failure.
@(private)
matcher_init :: proc(m: ^Matcher, token: string, allocator: mem.Allocator) -> bool {
	n := len(token)
	if n == 0 {return true}
	words := (n - 1) / 64 + 1
	border, border_error := make([]int, n, allocator)
	if border_error != nil {return false}
	table, table_error := make([]u64, (256 + 4) * words, allocator)
	if table_error != nil {
		delete(border, allocator)
		return false
	}
	m^ = {token = token, words = words, border = border, mask = table[:256 * words], rows = table[256 * words:], allocator = allocator}
	k := 0
	for i in 1 ..< n {
		for k > 0 && token[i] != token[k] {k = border[k - 1]}
		if token[i] == token[k] {k += 1}
		border[i] = k
	}
	for i in 0 ..< n {
		m.mask[int(token[i]) * words + i / 64] |= 1 << uint(i % 64)
	}
	return true
}

@(private)
matcher_destroy :: proc(m: ^Matcher) {
	if len(m.border) > 0 {
		table := raw_data(m.mask)
		size := (len(m.mask) + len(m.rows)) * size_of(u64)
		mem.zero_explicit(table, size)
		mem.zero_explicit(raw_data(m.border), len(m.border) * size_of(int))
		mem.free_with_size(table, size, m.allocator)
		delete(m.border, m.allocator)
	}
	m^ = {}
}

// The byte that %XX at p stands for.
@(private = "file")
percent :: proc "contextless" (s: string, p: int) -> (u8, bool) {
	if p + 2 >= len(s) || s[p] != '%' {return 0, false}
	high, a := hex_digit(s[p + 1])
	low, b := hex_digit(s[p + 2])
	return high << 4 | low, a && b
}

// The occurrence with the earliest start at or after from, up to the furthest end
// that a reading from that start reaches, so that a written %XX is never cut.
@(private)
matcher_find :: proc(m: ^Matcher, s: string, from: int) -> (start, end: int, found: bool) {
	n := len(m.token)
	if n == 0 {return}
	q := 0
	for i := from; i < len(s); i += 1 {
		c := s[i]
		if c == '%' {return find_escaped(m, s, from, i, q)}
		m.steps += 1
		for q > 0 && m.token[q] != c {
			q = m.border[q - 1]
			m.steps += 1
		}
		if m.token[q] == c {q += 1}
		// No '%' up to here, so there is no other reading of these bytes.
		if q == n {return i + 1 - n, i + 1, true}
	}
	return
}

// at is the first '%' at or after from, and q the literal prefix that ends there.
// Bit k of the row of position p: token[:k + 1] can end at p.
@(private = "file")
find_escaped :: proc(m: ^Matcher, s: string, from, at, q: int) -> (start, end: int, found: bool) {
	w := m.words
	mem.zero_slice(m.rows)
	high: [4]int // words of each row that may be set
	for k := q; k > 0; k = m.border[k - 1] {
		bit := k - 1
		m.rows[(at & 3) * w + bit / 64] |= 1 << uint(bit % 64)
		high[at & 3] = max(high[at & 3], bit / 64 + 1)
	}
	for p := at; p <= len(s); p += 1 {
		if is_complete(m, p) {
			start = match_start(m, s, from, p)
			return start, match_end(m, s, start), true
		}
		if p == len(s) {break}
		forward_step(m, s, p, &high, 1) // a new occurrence may start here
	}
	return
}

@(private = "file")
is_complete :: proc "contextless" (m: ^Matcher, p: int) -> bool {
	n := len(m.token)
	return m.rows[(p & 3) * m.words + (n - 1) / 64] & (u64(1) << uint((n - 1) % 64)) != 0
}

// Moves the states of position p past s[p] and clears their row. carry is 1 when
// an occurrence may start at p.
@(private = "file")
forward_step :: proc(m: ^Matcher, s: string, p: int, high: ^[4]int, carry: u64) {
	w := m.words
	r := p & 3
	row := m.rows[r * w:][:w]
	byte_mask := m.mask[int(s[p]) * w:][:w]
	decoded, escaped := percent(s, p)
	decoded_mask := m.mask[int(decoded) * w:][:w]
	next, after := (p + 1) & 3, (p + 3) & 3
	count := min(high[r] + 1, w)
	carry := carry
	for j in 0 ..< count {
		shifted := row[j] << 1 | carry
		carry = row[j] >> 63
		row[j] = 0
		if bits := shifted & byte_mask[j]; bits != 0 {
			m.rows[next * w + j] |= bits
			high[next] = max(high[next], j + 1)
		}
		if !escaped {continue}
		if bits := shifted & decoded_mask[j]; bits != 0 {
			m.rows[after * w + j] |= bits
			high[after] = max(high[after], j + 1)
		}
	}
	high[r] = 0
	m.steps += count
}

// The earliest start at or after from of an occurrence, read backwards. first is
// the first position where one is complete. One that starts earlier than the one
// complete there starts at most at first - T, so it ends in [first, first + 2 T]
// and starts at first - 3 T or later.
// Bit k of the row of position j: token[k:] can be s[j:end] for such an end.
@(private = "file")
match_start :: proc(m: ^Matcher, s: string, from, first: int) -> int {
	n, w := len(m.token), m.words
	mem.zero_slice(m.rows)
	start := first
	limit := first + min(len(s) - first, 2 * n)
	for j := limit - 1; j >= max(from, first - 3 * n); j -= 1 {
		row := m.rows[(j & 3) * w:][:w]
		mem.zero_slice(row)
		back_step(m, row, s[j], j + 1, first)
		if decoded, escaped := percent(s, j); escaped && j + 3 <= limit {
			back_step(m, row, decoded, j + 3, first)
		}
		m.steps += w
		if row[0] & 1 != 0 {start = j}
		// Below first no new end is met, so three empty rows stay empty.
		if j + 2 < first && is_clear(row) && is_clear(m.rows[((j + 1) & 3) * w:][:w]) && is_clear(m.rows[((j + 2) & 3) * w:][:w]) {break}
	}
	return start
}

// Adds to row the states that read the byte c and go on at position next. An
// occurrence may end at next when it is at or after first.
@(private = "file")
back_step :: proc(m: ^Matcher, row: []u64, c: u8, next, first: int) {
	n, w := len(m.token), m.words
	source := m.rows[(next & 3) * w:][:w]
	mask := m.mask[int(c) * w:][:w]
	for k in 0 ..< w {
		shifted := source[k] >> 1
		if k + 1 < w {shifted |= source[k + 1] << 63}
		// At an end only the empty rest of the token is left.
		if next >= first && k == (n - 1) / 64 {shifted |= 1 << uint((n - 1) % 64)}
		row[k] |= shifted & mask[k]
	}
}

// The furthest end of an occurrence that starts at start, where one does. Only
// readings from start are followed.
@(private = "file")
match_end :: proc(m: ^Matcher, s: string, start: int) -> int {
	mem.zero_slice(m.rows)
	high: [4]int
	end := start
	limit := start + min(len(s) - start, 3 * len(m.token))
	for p := start; p <= limit; p += 1 {
		if is_complete(m, p) {end = p}
		if p == limit {break}
		forward_step(m, s, p, &high, p == start ? 1 : 0)
		if high == ([4]int{}) {break}
	}
	return end
}

@(private = "file")
is_clear :: proc "contextless" (row: []u64) -> bool {
	for x in row {
		if x != 0 {return false}
	}
	return true
}

@(private)
matcher_holds :: proc(m: ^Matcher, s: string) -> bool {
	_, _, found := matcher_find(m, s, 0)
	return found
}
